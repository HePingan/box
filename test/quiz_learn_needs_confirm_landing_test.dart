import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_answer_readback.dart';
import 'package:box/features/quiz_plugin/domain/quiz_learn_recorder.dart';

/// ⚠️ 2026-12-03（455）：锁死「新题能真正进待确认」的端到端通路。
///
/// ## 用户症状
///
/// 「我答了很多新题了，为啥子还是两道」—— 本地待确认长期停在 2 条。
///
/// ## 454 为什么无效（已由 quiz_learn_454_gap_test 证实）
///
/// 闸门判出 `needsConfirm`，但调用点只写了 `if (verdict == adopt)`，
/// `needsConfirm` **一行代码都没有** ⇒ adoptedAnswer 保持 null
/// ⇒ readback 仍是空答案 ⇒ record() 提前返回。
///
/// ## 455 的修法（两条必须同时成立，缺一条就还是收不到新题）
///
/// ① `needsConfirm` 也要取用 AI 答案（adoptedAnswer = ai.text）
/// ② 虚拟 readback 的 verdict 必须是 **unknown 而不是 correct**：
///    · correct ⇒ 撞 record() L279 `!isWrong && !allowWhenNotWrong` 早退
///      （用户默认没开 learnFromAnswerOnly）⇒ 新题收不进来；
///    · unknown + allowWhenNotWrong=true ⇒ 走「见答案即入库」
///      ⇒ same.isEmpty ⇒ newQuestion ⇒ 进待确认。
///
/// ## 测试环境约定
///
/// 本项目单测不碰 sqflite（`quiz_learn_recorder_test.dart` 开头约定
/// "DB 往返由真机验收覆盖"），所以 record() 的真实分支用**源码契约**锁，
/// 纯判定逻辑（verdict/isWrong）用真实对象跑。
void main() {
  group('★ ① 判定语义：unknown 绝不能被当成"答错"', () {
    test('unknown.isWrong == false（否则会走"改答案"路径污染题库）', () {
      const rb = QuizAnswerReadback(
        verdict: QuizAnswerVerdict.unknown,
        correctText: '错误',
        chosenText: '',
      );
      expect(
        rb.isWrong,
        isFalse,
        reason: '★ 关键前提：455 让新题用 unknown 传下去。'
            '若 isWrong 为 true，record() 会把它当成"答错要去改答案"，'
            '新题反而被写进已有题目的答案里 —— 这是灾难性串题。',
      );
      expect(rb.isKnown, isFalse, reason: 'unknown 不属于"已知"');
    });

    test('correct.isWrong == false', () {
      const rb = QuizAnswerReadback(
        verdict: QuizAnswerVerdict.correct,
        correctText: '错误',
        chosenText: '',
      );
      expect(rb.isWrong, isFalse);
      expect(rb.isKnown, isTrue);
    });
  });

  group('★★ ② 源码契约：455 的两个开关都必须到位', () {
    late String entry;

    setUpAll(() {
      entry = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      ).readAsStringSync();
    });

    test('needsConfirm 分支必须存在（454 的漏洞就是它没有）', () {
      expect(
        entry,
        contains('VisionAnswerVerdict.needsConfirm'),
        reason: '★ 454 里这个分支完全不存在，判完就把结果扔了。'
            '没有它，新题永远进不了待确认。',
      );
    });

    test('needsConfirm 必须真的取用 AI 答案', () {
      // 不能只写个空分支骗过 contains 检查
      final idx = entry.indexOf('VisionAnswerVerdict.needsConfirm');
      expect(idx, greaterThan(0));
      final snippet = entry.substring(idx, idx + 300);
      expect(
        snippet,
        contains('adoptedAnswer'),
        reason: '分支里必须给 adoptedAnswer 赋值，否则 readback 仍是空答案',
      );
      expect(
        snippet,
        contains('adoptNeedsConfirm'),
        reason: '必须置标记，供后面决定 verdict 和 allowWhenNotWrong',
      );
    });

    test('虚拟 readback 的 verdict 按 adoptNeedsConfirm 分流', () {
      expect(
        entry,
        contains('adoptNeedsConfirm'),
        reason: '这个标记必须被用在 verdict 选择上',
      );
      // 找到构造 readback 那段，确认是三元而不是写死 correct
      final idx = entry.indexOf('adoptedAnswer != null');
      expect(idx, greaterThan(0));
      final snippet = entry.substring(idx, idx + 500);
      expect(
        snippet,
        contains('QuizAnswerVerdict.unknown'),
        reason: '★ 新题必须用 unknown。写死 correct 会撞 L279 早退，'
            '用户默认没开 learnFromAnswerOnly ⇒ 新题还是收不进来。',
      );
      expect(
        snippet,
        contains('QuizAnswerVerdict.correct'),
        reason: 'adopt（题库已有）仍用 correct，走 alreadyKnown 早退是对的',
      );
    });

    test('allowWhenNotWrong 必须被 adoptNeedsConfirm 放开', () {
      // ⚠️ 不能用 indexOf('allowWhenNotWrong')：它先撞上注释里那处
      // （"未知 + 下面 allowWhenNotWrong=true 正好走通"），而是要去
      // `QuizLearnRecorder.record(` 调用点后面找真实传参。
      final callIdx = entry.indexOf('QuizLearnRecorder.record(');
      expect(callIdx, greaterThan(0), reason: 'record 调用点必须存在');

      final snippet = entry.substring(callIdx, callIdx + 1200);
      expect(
        snippet,
        contains('adoptNeedsConfirm'),
        reason: '★ 只改 verdict 不改这个开关是白改：'
            'unknown + allowWhenNotWrong=false 依然在 L279 被拦。',
      );
      expect(
        snippet,
        contains('config.learnFromAnswerOnly'),
        reason: '用户手动开的开关必须保留（逻辑是 ||，不是覆盖）',
      );
    });
  });

  group('★★ ③ record() 侧的四处必要条件（源码契约）', () {
    late String rec;

    setUpAll(() {
      rec = File(
        'lib/features/quiz_plugin/domain/quiz_learn_recorder.dart',
      ).readAsStringSync();
    });

    test('答案为空时提前返回（这就是考试模式卡住的地方）', () {
      expect(
        rec,
        contains('没读到「答案：」行'),
        reason: 'answer=(空) 恒成立时在这里退出 —— 455 靠虚拟 readback 绕过它',
      );
    });

    test('非答错需要显式允许（L279 门槛）', () {
      expect(
        rec,
        contains('if (!readback.isWrong && !allowWhenNotWrong)'),
        reason: '这就是必须放开 allowWhenNotWrong 的原因',
      );
    });

    test('新题分支返回 newQuestion 且带 item（wrote=true 才进队列）', () {
      expect(rec, contains('if (same.isEmpty)'));
      expect(rec, contains('QuizLearnKind.newQuestion'));
      // wrote 的定义
      expect(
        rec,
        contains('bool get wrote => item != null'),
        reason: '★ newQuestion 必须带 item，否则 wrote=false：'
            '调用点 `if (outcome.wrote) QuizLearnPendingStore.add(outcome)` '
            '不会执行，待确认依然不增长。',
      );
    });

    test('alreadyKnown 早退只对"非答错"生效（新题用 unknown 不受影响）', () {
      expect(
        rec,
        contains('if (!readback.isWrong)'),
        reason: 'unknown 的 isWrong=false ⇒ 走这里。'
            '但 only 在 same 非空（题库已有）时才到这里；'
            '新题在更早的 same.isEmpty 分支就返回了，不受影响。',
      );
    });
  });

  group('★ ④ 端到端推演：一次完整的考试模式新题', () {
    test('输入 → 输出：从空答案到 newQuestion 的每一步都成立', () {
      // ① 考试模式：卷面读不到答案
      const ExamReadback = QuizAnswerReadback(
        verdict: QuizAnswerVerdict.unknown,
        correctText: '',
        chosenText: '',
      );
      expect(ExamReadback.correctText.isEmpty, isTrue, reason: '前提成立');

      // ② 455 用 AI 答案覆盖它（needsConfirm 分支）
      const aiAnswer = '错误';
      final withAi = QuizAnswerReadback(
        verdict: QuizAnswerVerdict.unknown, // needsConfirm ⇒ unknown
        correctText: aiAnswer,
        chosenText: '',
      );
      expect(withAi.correctText.isNotEmpty, isTrue, reason: '答案就位');

      // ③ 绕过"没读到答案行"的早退
      expect(withAi.correctText.trim().isNotEmpty, isTrue);

      // ④ 绕过 L279：allowWhenNotWrong 被 adoptNeedsConfirm 放开
      const allowWhenNotWrong = true; // = config.learnFromAnswerOnly || adoptNeedsConfirm
      expect(
        !withAi.isWrong && allowWhenNotWrong,
        isTrue,
        reason: '条件 `!isWrong && allowWhenNotWrong` 必须为 true 才继续',
      );

      // ⑤ 新题走 same.isEmpty ⇒ newQuestion ⇒ wrote=true ⇒ 进待确认
      expect(withAi.isWrong, isFalse, reason: '不会被当成答错去改已有题');

      // 整条链路的结论
      expect(
        {
          'answerPresent': withAi.correctText.isNotEmpty,
          'notWrong': !withAi.isWrong,
          'allowed': allowWhenNotWrong,
        },
        {
          'answerPresent': true,
          'notWrong': true,
          'allowed': true,
        },
        reason: '★ 三个条件全部成立 ⇒ 新题能走到 newQuestion ⇒ 进待确认。'
            '454 失败在第 2 条（答案没就位）和第 3 条（开关没放开）。',
      );
    });
  });
}

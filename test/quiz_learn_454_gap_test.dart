import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_answer_readback.dart';
import 'package:box/features/quiz_plugin/domain/quiz_learn_recorder.dart';

/// ⚠️ 2026-12-03：验证 **454 的 AI 兜底是否真的能把新题送进待确认**。
///
/// ## 用户的症状
///
/// 「我答了很多新题了，为啥子还是两道」—— 本地待确认长期停在 2 条。
///
/// ## 454 的设计意图（代码注释里写的）
///
/// ```
/// · 题库答案与 AI 一致  ⇒ adopt，用它入库
/// · 新题（题库没有）⇒ needsConfirm，进待确认让人看一眼（不静默写）
/// ```
///
/// ## 实际代码路径（本文件要锁定的真相）
///
/// 1. `_lookupBankAnswers` 对新题返回**空列表**（题库查不到）；
/// 2. `VisionAnswerAdoption.decide(bankAnswers: [])` ⇒ `needsConfirm`；
/// 3. 调用点只有 `if (verdict == adopt) adoptedAnswer = ai.text;`
///    —— **needsConfirm 分支什么都不做**，`adoptedAnswer` 保持 null；
/// 4. `readback.correctText` 仍是空串 ⇒ `record()` 走
///    「没读到「答案：」行」提前返回；
/// 5. ⇒ **新题一条都不会进待确认**。
///
/// 也就是说：454 对"题库已有的题"能算出答案（但那题会 alreadyKnown 跳过），
/// 对"真正的新题"依然一条不收。用户看不到任何变化。
///
/// 本文件断言的是**当前真实行为**（用来证明漏洞存在），
/// 修好之后这些断言会变成"应该入库"，届时同步改成期望值。
void main() {
  group('★★ 454 漏洞实证：新题在考试模式下进不了待确认', () {
    test('① 卷面读不到答案时，record 必然提前返回（不管 AI 是否知道答案）', () async {
      // 这正是考试模式的形态：correctText 恒为空（卷面不显示答案）
      final outcome = await QuizLearnRecorder.record(
        question: '机动车驶入环岛时应顺时针行驶，必要时减速或停车让行。',
        options: const ['正确', '错误'],
        readback: const QuizAnswerReadback(
          verdict: QuizAnswerVerdict.unknown,
          correctText: '', // ← 考试模式恒为空
          chosenText: '',
        ),
        questionType: 'true_false',
      );

      expect(outcome.kind, QuizLearnKind.skipped);
      expect(outcome.reason, contains('没读到'));
      expect(
        outcome.wrote,
        isFalse,
        reason: '这就是用户「待确认一直 2 条」的直接原因：'
            '考试模式下每道题都在这里被跳掉',
      );
    });

    test('② 就算把 AI 答案塞进 correctText，verdict=unknown 仍然不入库', () async {
      // 这是 454 若"忘了改 verdict"会踩的坑：
      // 只有当调用点把 verdict 置成 correct 且开了 learnFromAnswerOnly，
      // 才可能走到入库；否则第 279 行 `!isWrong && !allowWhenNotWrong` 拦死。
      final outcome = await QuizLearnRecorder.record(
        question: '测试用题干：环岛应顺时针行驶。',
        options: const ['正确', '错误'],
        readback: const QuizAnswerReadback(
          verdict: QuizAnswerVerdict.unknown,
          correctText: '错误',
          chosenText: '',
        ),
        questionType: 'true_false',
        allowWhenNotWrong: false, // 用户默认配置（learnFromAnswerOnly=false）
      );

      expect(
        outcome.wrote,
        isFalse,
        reason: 'verdict=unknown + 未开「见答案即入库」⇒ 跳过。'
            '这就是为什么 454 的虚拟 readback 必须置 correct',
      );
    });

    test('③ 置 correct + 未开开关 ⇒ 也跳过（第 279 行拦截）', () async {
      final outcome = await QuizLearnRecorder.record(
        question: '测试用题干：环岛应顺时针行驶。',
        options: const ['正确', '错误'],
        readback: const QuizAnswerReadback(
          verdict: QuizAnswerVerdict.correct,
          correctText: '错误',
          chosenText: '',
        ),
        questionType: 'true_false',
        allowWhenNotWrong: false,
      );

      expect(outcome.wrote, isFalse);
      expect(outcome.reason, contains('未答错'));
      expect(
        outcome.kind,
        QuizLearnKind.skipped,
        reason: '★ 关键：454 的虚拟 readback 用 correct，'
            '而用户默认没开 learnFromAnswerOnly ⇒ 依然不入库。'
            '所以 454 对普通用户等于没改。',
      );
    });

    test('④ 只有开了 learnFromAnswerOnly + verdict=correct，才可能入库（源码契约）', () {
      // ⚠️ 本项目单测不碰 sqflite（与 quiz_learn_recorder_test.dart 同一约定：
      //    "DB 往返由真机验收覆盖"）。所以这里锁**源码契约**，不跑真实 record()。
      //
      // 关键三行必须同时成立，缺一条就收不到新题：
      //   L279  if (!readback.isWrong && !allowWhenNotWrong) return skipped;
      //   L228  byChoice 只在 verdict==correct 时兜底
      //   L279 之后的 _recordCore 才会走到 same.isEmpty ⇒ newQuestion
      final src = File(
        'lib/features/quiz_plugin/domain/quiz_learn_recorder.dart',
      ).readAsStringSync();

      expect(
        src,
        contains('if (!readback.isWrong && !allowWhenNotWrong)'),
        reason: '未答错且未开开关 ⇒ 必须早退；这是 454 对普通用户失效的根源',
      );
      expect(
        src.contains('allowWhenNotWrong') && src.contains('_recordCore'),
        isTrue,
        reason: '开关必须真的传到 _recordCore，否则形同虚设',
      );
      // 新题分支必须存在于 _recordCore
      expect(
        src,
        contains('if (same.isEmpty)'),
        reason: '题库没有这题时的分支；新题入库靠它',
      );
      expect(
        src,
        contains('QuizLearnKind.newQuestion'),
        reason: '新题必须返回 newQuestion，才可能被 add 进待确认',
      );
    });

    test('⑤ needsConfirm 必须真正落地（455 已修复；此断言防回退）', () {
      // ★ 历史：454 的调用点只写 `if (verdict == adopt)`，
      // `needsConfirm` **一行代码都没有** —— 注释承诺"进待确认"，
      // 判完就把结果扔了 ⇒ 用户"答了很多新题还是两道"。
      //
      // 455 补上落地。这条断言从"证明漏洞存在"改成"防止漏洞回退"：
      // 若哪天有人把 needsConfirm 分支删了，这里立刻红。
      final src = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      ).readAsStringSync();

      expect(
        src,
        contains('VisionAnswerVerdict.adopt'),
        reason: 'adopt 分支必须存在（题库已有，答案经交叉验证一致）',
      );
      expect(
        src,
        contains('VisionAnswerVerdict.needsConfirm'),
        reason: '★ needsConfirm 分支必须存在且在取用 AI 答案。'
            '删掉它就退回 454 的行为，新题永远进不了待确认。',
      );
      // 光有分支不算数，必须真的赋值
      final idx = src.indexOf('VisionAnswerVerdict.needsConfirm');
      expect(
        src.substring(idx, idx + 300),
        contains('adoptedAnswer'),
        reason: '分支里必须给 adoptedAnswer 赋值，否则 readback 仍是空答案',
      );
    });

    test('⑥ 虚拟 readback 必须按场景分流（adopt→correct / 新题→unknown）', () {
      final src = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      ).readAsStringSync();

      // 找到构造虚拟 readback 的那段
      final idx = src.indexOf('adoptedAnswer != null');
      expect(idx, greaterThan(0), reason: '虚拟 readback 分支必须存在');

      final snippet = src.substring(idx, idx + 500);
      expect(
        snippet,
        contains('adoptNeedsConfirm'),
        reason: '★ 必须按场景分流。454 写死 correct，导致新题撞'
            ' record() L279（用户默认没开 learnFromAnswerOnly）而收不进来。',
      );
      expect(
        snippet,
        contains('QuizAnswerVerdict.correct'),
        reason: 'adopt（题库已有）用 correct ⇒ alreadyKnown 早退，是对的',
      );
      expect(
        snippet,
        contains('QuizAnswerVerdict.unknown'),
        reason: '新题用 unknown + allowWhenNotWrong=true ⇒ newQuestion ⇒ 进待确认',
      );

      // recorder 侧的 alreadyKnown 早退仍在（adopt 路径靠它去重）
      final rec = File(
        'lib/features/quiz_plugin/domain/quiz_learn_recorder.dart',
      ).readAsStringSync();
      expect(
        rec,
        contains('答对且题库已有此题，不重复收录'),
        reason: 'adopt 成功的已知题会被它吃掉 —— 这是期望行为（题库已有不重复收）',
      );
    });
  });
}

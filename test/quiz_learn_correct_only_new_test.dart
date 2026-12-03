import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_answer_readback.dart';

/// ⚠️ 2026-12-03：用户问「像这种就算做对了，但是是新题也会自动录入题库吗？」
///
/// 确认后要实现的两条（用户明确要的）：
///
/// ## ① 答对时只在「题库确实没有这题」才入待确认队列
///
/// 理由：
///   · 答对的信号比答错弱 —— 正确答案只能靠"您选的就是对的"反推，
///     一旦手滑点错或页面延迟，就会把错答案当正确答案写进去；
///   · 题库已有同题时这次"学习"没有新增信息，
///     只会让待确认列表堆满已经会的题，用户每次都得清一遍。
///
/// 答错场景**不受影响** —— 那时「答案更新」是真有价值的信号（题库错了要改）。
///
/// ## ② 卷面「答案 B 您选」必须能读出来
///
/// 真机（20:00 截图）底部就是「答案 B 您选」：「答案」与字母间**没有冒号**，
/// 后面还跟着「您选」。原正则要求冒号 ⇒ 整行漏掉 ⇒ 日志 `answer=(空)`
/// ⇒ 学习链路直接跳过，连补图（要求 correctText 非空才截图）都被连带害了。
///
/// ## 测试环境约定
///
/// 本项目单测**不碰 sqflite**（`quiz_learn_recorder_test.dart` 开头的约定：
/// "DB 往返由真机验收覆盖"）。所以这里：答案解析走真解析，
/// `record()` 的行为用**源码契约**锁定。
void main() {
  group('★ 答案行格式：「答案 B 您选」（真机形态，无冒号）', () {
    const opts = [
      '解除80公里/小时限速',
      '最低限速为80公里/小时',
      '平均速度为80公里/小时',
      '最高限速为80公里/小时',
    ];

    test('能读出字母 B，且尾部「您选」被剥掉', () {
      final r = QuizAnswerReadbackParser.parse(
        '红圈内路面标记表示该车道（ ）。\n'
        'A 解除80公里/小时限速\n'
        'B 最低限速为80公里/小时\n'
        'C 平均速度为80公里/小时\n'
        'D 最高限速为80公里/小时\n'
        '答案 B 您选',
        options: opts,
      );
      expect(
        r.correctText.trim(),
        'B',
        reason: '必须剥掉尾部"您选"只留 B；'
            '否则 resolveAnswerText 拿到「B 您选」脏串映射不干净',
      );
    });

    test('带冒号的老格式不受影响', () {
      final r = QuizAnswerReadbackParser.parse(
        '答案：最低限速为80公里/小时',
        options: opts,
      );
      expect(r.correctText.trim(), '最低限速为80公里/小时');
    });

    test('「正确答案：X」仍可读', () {
      expect(QuizAnswerReadbackParser.parse('正确答案：B').correctText.trim(), 'B');
    });

    test('「答案 B」无尾部标记也可读', () {
      expect(QuizAnswerReadbackParser.parse('答案 B').correctText.trim(), 'B');
    });

    test('答案正文里本来就有「您」字时不能被误剥', () {
      // 「请确保您系好安全带」这种正文不该被当成作答标记切掉
      final r = QuizAnswerReadbackParser.parse('答案：请确保您系好安全带');
      expect(r.correctText.trim(), contains('系好安全带'));
    });
  });

  group('★★ 答对 + 题库已有 ⇒ 不收录（源码契约）', () {
    late String src;
    setUpAll(() {
      src = File('lib/features/quiz_plugin/domain/quiz_learn_recorder.dart')
          .readAsStringSync();
    });

    test('存在「答对且已有同题 → alreadyKnown」的早退分支', () {
      // 找到「已有同题」段
      final idx = src.indexOf('// ---------- 已有同题 ----------');
      expect(idx, greaterThan(0), reason: '结构变了，先更新本测试');
      final seg = src.substring(idx, idx + 1400);

      expect(
        seg.contains('if (!readback.isWrong)'),
        isTrue,
        reason: '必须有"非答错"分支：答对/未判定都不能覆盖已有题的答案',
      );
      expect(
        seg.contains('答对且题库已有此题'),
        isTrue,
        reason: '该分支必须是「答对且已有 → 跳过」的语义',
      );
      expect(
        seg.contains('QuizLearnKind.alreadyKnown'),
        isTrue,
        reason: '返回值必须是 alreadyKnown，UI 才不会把它列进待确认',
      );
    });

    test('答错路径仍能改答案（不能被这次改动堵死）', () {
      // 改答案分支必须在早退之后仍然存在
      final idx = src.indexOf('// ---------- 改答案 ----------');
      expect(idx, greaterThan(0), reason: '答错要能更新题库答案，这是核心价值');
      expect(src.contains('QuizLearnKind.answerUpdated'), isTrue);
    });

    test('新题路径仍在（答对要能收新题）', () {
      expect(src.contains('// ---------- 新题 ----------'), isTrue);
      expect(src.contains('QuizLearnKind.newQuestion'), isTrue);
    });
  });

  group('★★ 答对但没读到答案栏时，用「您选的」兜底（仅限答对）', () {
    late String src;
    setUpAll(() {
      src = File('lib/features/quiz_plugin/domain/quiz_learn_recorder.dart')
          .readAsStringSync();
    });

    test('兜底逻辑存在，且只在 correct 时生效', () {
      expect(src.contains('byChoice'), isTrue,
          reason: '真机卷面可能只有「答案 B 您选」，读不到带冒号的答案行');
      expect(
        src.contains('readback.verdict == QuizAnswerVerdict.correct'),
        isTrue,
        reason: '**绝不能**在答错时用"您选的"当答案 —— 那恰恰是错的',
      );
      // 必须显式写清答错时不兜底
      expect(
        src.contains('答错时「您选的」恰恰是错的'),
        isTrue,
        reason: '要把"为什么只限答对"写进代码，防后人放宽',
      );
    });
  });
}

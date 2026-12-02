import 'package:flutter_test/flutter_test.dart';

import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';

/// ⚠️ 2026-12-02 用户反馈：「ai做的题咋也有候选」。
///
/// 他看到的浮层只有：
///   请人工确认
///   候选 1：A
///
/// 无从判断该信多少 —— 是题库自相矛盾，还是 AI 自己没把握？
/// 这两者处置完全不同，必须分开讲。
///
/// ## 实测反例（真机 19:59，来自用户截图 + 日志）
///
///   题：驾车在没有道路中心线的**公路**行驶，最高车速是（ ）
///   选项：A=30  B=20  C=50  D=40
///   AI：answer=A(30)，conf=0.6
///
/// 《道交法实施条例》45 条：
///   没有中心线的**城市道路** 30 / **公路** 40
///   ⇒ 正解 D(40)。AI 把「公路」看成「城市道路」，**答错了**。
///
/// 0.6 < 0.70 阈值 ⇒ 被拦下要人确认 ⇒ 恰好避开了这个错答案。
/// 所以"候选"不是 bug，是兜底在正确工作；但文案必须讲清"AI 不确定"。
void main() {
  QuizResult resultWith(List<String> answers, {double conf = 0.6}) {
    return QuizResult(
      question: '驾车在没有道路中心线的公路行驶，最高车速是（ ）。',
      source: 'AI读屏',
      answers: [
        for (final a in answers)
          QuizAnswer(text: a, correctAnswer: a, confidence: conf),
      ],
    );
  }

  group('待确认抬头必须区分成因', () {
    test('AI 低置信度 → 抬头写明不确定与百分比', () {
      final r = resultWith(['A'], conf: 0.6);
      final text = QuizPluginEntry.ambiguousCandidatesForOverlay(
        r,
        cause: QuizAmbiguousCause.lowConfidence,
        confidence: 0.6,
      );
      expect(text, contains('AI 不确定'));
      expect(text, contains('60%'));
      expect(text, contains('核对题图'));
      expect(text, contains('候选 1：A'));
      // 绝不能出现「答案：」前缀 —— 用户会当成已确认
      expect(text, isNot(contains('答案：')));
    });

    test('题库多答案互斥 → 抬头说明是题库问题', () {
      final text = QuizPluginEntry.ambiguousCandidatesForOverlay(
        resultWith(['停车等待', '减速通行']),
        cause: QuizAmbiguousCause.competingAnswers,
      );
      expect(text, contains('多个互斥答案'));
      expect(text, contains('题库'));
      expect(text, isNot(contains('AI 不确定')),
          reason: '这是题库矛盾，不是 AI 不确定，不能甩锅给 AI');
    });

    test('两者同时成立 → 两个原因都讲', () {
      final text = QuizPluginEntry.ambiguousCandidatesForOverlay(
        resultWith(['A', 'B'], conf: 0.55),
        cause: QuizAmbiguousCause.both,
        confidence: 0.55,
      );
      expect(text, contains('AI 不确定'));
      expect(text, contains('55%'));
      expect(text, contains('题库多答案'));
    });

    test('成因未知（旧调用方默认）→ 仍是原来的中性文案', () {
      final text = QuizPluginEntry.ambiguousCandidatesForOverlay(
        resultWith(['A']),
      );
      // 默认走 competingAnswers，不硬编"AI"
      expect(text, isNot(contains('AI 不确定')));
      expect(text, contains('候选 1：A'));
    });

    test('空候选仍给可操作提示，不崩', () {
      final r = QuizResult(question: 'q', source: 'AI读屏', answers: const []);
      final text = QuizPluginEntry.ambiguousCandidatesForOverlay(
        r,
        cause: QuizAmbiguousCause.lowConfidence,
      );
      expect(text, contains('未提取到可核对候选'));
    });
  });

  group('置信度阈值 0.70（AI 低置信度必须拦）', () {
    test('conf=0.6 → ambiguous + lowConfidence 成因', () {
      final d = QuizPluginEntry.overlayDecisionForResult(
        resultWith(['A'], conf: 0.6),
        ['A'],
      );
      expect(d.status, 'ambiguous');
      expect(d.lowConfidence, isTrue);
      expect(d.ambiguousCause, QuizAmbiguousCause.lowConfidence);
      expect(d.confidence, closeTo(0.6, 0.001));
      expect(d.answerKey, isNull, reason: '待确认时绝不能给出可直接采用的答案键');
    });

    test('conf=0.95 → hit，且成因 none', () {
      final d = QuizPluginEntry.overlayDecisionForResult(
        resultWith(['A'], conf: 0.95),
        ['A'],
      );
      expect(d.status, 'hit');
      expect(d.lowConfidence, isFalse);
      expect(d.ambiguousCause, QuizAmbiguousCause.none);
      expect(d.answerKey, isNotNull);
    });

    test('★ 用户 19:59 真实案例：两候选且低置信 → both', () {
      final d = QuizPluginEntry.overlayDecisionForResult(
        resultWith(['A', 'D'], conf: 0.6),
        ['A', 'D'],
      );
      expect(d.status, 'ambiguous');
      expect(d.ambiguousCause, QuizAmbiguousCause.both,
          reason: '题库两答案 + AI 没把握，必须两个原因都告诉用户');
    });
  });

  group('★ 回归：这套文案不能把 AI 错答当成正确答案展示', () {
    test('AI 答 A 时浮层必须带"不确定"，绝不能是"答案 A"', () {
      // 用户那题正解是 D(40)，AI 错答 A(30)。
      final r = resultWith(['A'], conf: 0.6);
      final text = QuizPluginEntry.ambiguousCandidatesForOverlay(
        r,
        cause: QuizAmbiguousCause.lowConfidence,
        confidence: 0.6,
      );
      expect(text, isNot(contains('答案 A')));
      expect(text, isNot(contains('答案：A')));
      expect(text, contains('不确定'));
    });
  });
}

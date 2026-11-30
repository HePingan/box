// 2026-11-30 真机事故：判断题「题干分只有 38 分」时仍被判成「并列最高分 + 答案互斥」，
// 于是拒绝作答、转读屏，用户等 7 秒后悬浮窗显示「无结果」。
//
// 现场日志（1.21.72+429，12:07:55）：
//   MATCH score=88 q=38 o=100 qid=quiz_00509fdbaa0f
//   MATCH score=87 q=37 o=100 ...  (共 13 条，q 从 38 递减到 35)
//   MATCH 拒绝：并列最高分 + 选项集相同 + 答案互斥 + 无题图证据
//         cand=42 tied=7 topScore=91 tieAnswers=3 probeOpts=2 sameOptSet=true
//
// 卷面：「驾驶机动车在高速公路行驶时，要严格按照车载导航指示的车速行驶。」
// 题库正解（唯一一条，相似度 94%）：「驾驶机动车在高速公路上行驶，应严格
//   按照车载导航指示的车速行驶。」答案「错误」。
//
// 根因：判断题的 oScore 恒为 100（只要卷面解析出 A/B），完全不带区分信息。
// 于是「qScore >= 35 && oScore >= 90」这条候选入围的宽松规则对判断题等于
// 无门槛 —— 题干相似度只有 30~50% 的**不相干题目**也全挤进了候选池，
// 随后被判为「同一题的互斥答案」而拒绝。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

QuizBankItem _tf(String id, String q, String a) => QuizBankItem(
      id: id,
      question: q,
      type: QuizQuestionType.trueFalse,
      options: const ['正确', '错误'],
      correctAnswer: a,
    );

void main() {
  group('题干分本身：卷面与正解相似度很高', () {
    test('只差「上」「要/应」三个字 → 应得高分（不是 38 分）', () {
      final probe = QuizBankTextNormalizer.cleanForMatch(
        '驾驶机动车在高速公路行驶时， 要严格按照车载导航指示的车速行 驶。',
      );
      final bank = QuizBankTextNormalizer.cleanForMatch(
        '驾驶机动车在高速公路上行驶，应严格按照车载导航指示的车速行驶。',
      );
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final score = engine.debugQuestionScore(probe, bank);
      // ignore: avoid_print
      print('[题干分] 卷面=$probe');
      // ignore: avoid_print
      print('[题干分] 正解=$bank → $score');
      expect(score, greaterThanOrEqualTo(85),
          reason: '这两句只差 3 个字，必须有足够高的题干分才能胜过不相干的题');
    });

    test('不相干的判断题题干分应显著低于正解', () {
      final probe = QuizBankTextNormalizer.cleanForMatch(
        '驾驶机动车在高速公路行驶时，要严格按照车载导航指示的车速行驶。',
      );
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final good = engine.debugQuestionScore(
          probe, '驾驶机动车在高速公路上行驶，应严格按照车载导航指示的车速行驶。');
      final bad = engine.debugQuestionScore(
          probe, '驾驶机动车在前方路口，不得右转弯。');
      // ignore: avoid_print
      print('[对照] 正解=$good 不相干=$bad');
      expect(good - bad, greaterThanOrEqualTo(40),
          reason: '正解与不相干题之间必须有明显分差，否则并列判定无法分辨');
    });
  });

  group('并列判定的本质缺陷：判断题 oScore 恒 100 不带信息', () {
    test('两条题干完全不同的判断题不应被视为「同一题的互斥答案」', () {
      // 复刻真机：同在候选池、oScore 都是 100、答案互斥，但题干毫无关系
      final a = _tf('a', '驾驶机动车在高速公路上行驶，应严格按照车载导航指示的车速行驶。', '错误');
      final b = _tf('b', '驾驶机动车在前方路口，不得右转弯。', '正确');
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final qa = engine.debugQuestionScore(
          QuizBankTextNormalizer.cleanForMatch(
              '驾驶机动车在高速公路行驶时，要严格按照车载导航指示的车速行驶。'),
          QuizBankTextNormalizer.cleanForMatch(a.question));
      final qb = engine.debugQuestionScore(
          QuizBankTextNormalizer.cleanForMatch(
              '驾驶机动车在高速公路行驶时，要严格按照车载导航指示的车速行驶。'),
          QuizBankTextNormalizer.cleanForMatch(b.question));
      // ignore: avoid_print
      print('[并列判定] 正解题干分=$qa  不相干=$qb  差=${qa - qb}');
      // 这两条的题干分差远超 stemExplosionMinWinGap(8)，
      // 因此按 qScore 判并列时**不该**把它们算成并列。
      expect((qa - qb).abs(), greaterThan(8),
          reason: '分差 > 8 即不构成并列；真机 cand=42 里绝大多数属于这种情况');
    });
  });
}

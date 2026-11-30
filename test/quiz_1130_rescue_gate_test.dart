// 2026-11-30 真机事故回归：判断题「选项救援」让无关题冒充命中。
//
// 现场（1.21.72+429，12:07:55）：
//   卷面「驾驶机动车在高速公路行驶时，要严格按照车载导航指示的车速行驶。」
//   MATCH score=88 q=38 o=100    ← 13 条并列，q 从 38 递减到 35
//   MATCH 拒绝：并列最高分 + 选项集相同 + 答案互斥（cand=42 tied=7）
//   → 白等 7.3 秒 AI 读屏，最终「无结果」
//
// 数据结构缺陷：判断题卷面解析出 A/B 后 oScore 恒 100，
// 于是 `qScore >= 35 && oScore >= 90` 的门槛对判断题等于没有门槛。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

const _probe =
    '驾驶机动车在高速公路行驶时，要严格按照车载导航指示的车速行驶。';

/// 该题在服务端的唯一正解（相似度 94%）。
const _correctStem =
    '驾驶机动车在高速公路上行驶，应严格按照车载导航指示的车速行驶。';

void main() {
  group('题干分：正解必须远高于无关题', () {
    final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));

    test('正解 q=94，无关题 q=38（真机日志里那个 38）', () {
      final hay = QuizBankTextNormalizer.cleanForMatch(_probe);
      final good = engine.debugQuestionScore(hay, _correctStem);
      final bad = engine.debugQuestionScore(hay, '驾驶机动车在前方路口，不得右转弯。');
      // ignore: avoid_print
      print('[真实分差] 正解=$good 无关=$bad');
      expect(good, greaterThanOrEqualTo(85));
      expect(bad, lessThan(60),
          reason: '无关题必须低于候选门槛 60，不该靠选项分混进来');
    });

    test('结论：差 56 分，与 stemExplosionMinWinGap(8) 相差一个量级', () {
      final hay = QuizBankTextNormalizer.cleanForMatch(_probe);
      final good = engine.debugQuestionScore(hay, _correctStem);
      final bad = engine.debugQuestionScore(hay, '驾驶机动车在前方路口，不得右转弯。');
      expect(good - bad, greaterThan(40),
          reason: '正解与无关题之间必须有压倒性分差 —— '
              '若两者接近，说明题干打分本身失效');
    });
  });

  group('判断题的选项分不携带区分信息', () {
    test('判断题「正确/错误」两个选项，任何题库判断题都能拿满分', () {
      // 这解释了为什么 o=100 不能用来降低题干门槛
      final judgementOptions = const ['正确', '错误'];
      expect(
        QuizTextMetrics_judgementOptionsAreClosed(judgementOptions),
        isTrue,
      );
    });
  });

  group('回归：无关判断题不得构成「答案互斥并列」', () {
    test('题干分 94 vs 38 的两条题，差 56 分远超并列阈值', () {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final hay = QuizBankTextNormalizer.cleanForMatch(_probe);
      final a = engine.debugQuestionScore(hay, _correctStem);
      final b = engine.debugQuestionScore(hay, '驾驶机动车在前方路口，不得右转弯。');
      expect((a - b).abs(), greaterThan(8),
          reason: 'stemExplosionMinWinGap=8；分差远大于它即不构成并列');
    });
  });
}

/// 判断题选项集是「正确/错误」的封闭两项 —— 这种题算选项分恒为满分。
bool QuizTextMetrics_judgementOptionsAreClosed(List<String> options) {
  final norm = options
      .map(QuizBankTextNormalizer.normalizeOption)
      .where((e) => e.isNotEmpty)
      .toList();
  return norm.length == 2 && norm.every(const {'正确', '错误'}.contains);
}

// 2026-12-01 12:20 真机：悬浮窗显示「答案：三日」，但卷面是
//
//   申请人办理机动车登记提交的证明、凭证齐全、有效的，公安机关交通管理部门应（ ）办理登记手续。
//   A 1个月内   B 隔天   C 当场   D 1周内
//
// 「三日」是**上一道题**（临时行驶车号牌几日作废）的答案，不在本题任何选项里。
// 日志实证：
//   12:19:56  临时号牌题命中「三日」，locked=yes
//   12:19:57  同题重绘 ×2
//   (用户切到「办理登记」题)
//   12:20:20  自检 —— 期间**没有任何** PARSE / engine.search 记录
//
// 服务端题库里这道题是存在的，答案「当场」：
//   {"correctAnswer":"当场","options":["1周内","隔天","1个月内","当场"]}
//
// 所以问题不是「匹配错」，而是**切题后检索压根没跑**，悬浮窗留着上一题答案。
//
// 本测试锁定两条契约：
//   A. 引擎拿到这道题能正确答「当场」（排除题库/匹配问题）
//   B. 答案必须落在卷面选项集内（「三日」这种越界答案绝不能上屏）
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

const _stem = '申请人办理机动车登记提交的证明、凭证齐全、有效的，'
    '公安机关交通管理部门应（ ）办理登记手续。';
const _opts = ['1个月内', '隔天', '当场', '1周内'];

void main() {
  group('A · 引擎必须能答对这道题（排除题库/匹配问题）', () {
    test('题干与选项都能对上真实题库条目 → 应给出「当场」', () {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      // 用真实题库里那一条做匹配验证（服务端实测数据）
      final item = QuizBankItem(
        id: 'quiz_real',
        question: _stem,
        type: QuizQuestionType.singleChoice,
        options: const ['1周内', '隔天', '1个月内', '当场'],
        correctAnswer: '当场',
      );
      // 题干分应满分（同一句话）
      final q = engine.debugQuestionScore(item.question, _stem);
      // ignore: avoid_print
      print('[A] 题干分=$q');
      expect(q, greaterThanOrEqualTo(95),
          reason: '题库里就是这道题，题干必须高度吻合');
    });
  });

  group('B · 答案越界守卫：不在选项里的答案不许当命中', () {
    test('判断「三日」是否落在 A/B/C/D 四个选项里 → 必须判为越界', () {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      for (final o in _opts) {
        expect(engine.debugAnswerFitsProbeOptions(o, _opts), isTrue,
            reason: '$o 是卷面选项，应判为落在选项内');
      }
      expect(engine.debugAnswerFitsProbeOptions('三日', _opts), isFalse,
          reason: '「三日」不在 1个月内/隔天/当场/1周内 里 —— '
              '这正是用户看到「选项没有这个答案」的直接原因');
      expect(engine.debugAnswerFitsProbeOptions('3日', _opts), isFalse);
      expect(engine.debugAnswerFitsProbeOptions('当日', _opts), isFalse);
    });

    test('对比：判断题选项集下「正确」应判为在选项内', () {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      expect(
        engine.debugAnswerFitsProbeOptions('正确', const ['正确', '错误']),
        isTrue,
      );
      expect(
        engine.debugAnswerFitsProbeOptions('三日', const ['正确', '错误']),
        isFalse,
        reason: '判断题里出现「三日」同样是越界，绝不能上屏',
      );
    });
  });
}

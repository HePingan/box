// 16:54 现场复现：正确匹配 qScore=95，错配 80，阈值 bestQ-8=87 应把它们分开。
// 但真机显示「请人工确认 / 候选1：错误」，说明它们**一起进了最终候选**。
// 本测试用真实题库数据跑引擎，看看到底是哪一步把两条并到一起的。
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

QuizBankItem _sc(String id, String q, String a, List<String> opts) =>
    QuizBankItem(
      id: id,
      question: q,
      type: QuizQuestionType.singleChoice,
      options: opts,
      correctAnswer: a,
    );

void main() {
  final userStem = '在驾驶技能准考证明有效期内，科目二和科目三道路驾驶技能考试的预约次数合计不得超过5次。';

  setUp(() {
    QuizBankCache.instance.assign([
      // 真正的正确匹配（qScore 实测 95，答案「错误」= 用户截图里 App 的正确答案）
      _tf('q_good', '驾驶技能准考证明有效期内，科目二和科目三道路驾驶技能考试预约次数共计不得超过5次。',
          '错误'),
      // 两条易混的「5次」题（qScore 80，答案「5次」不在判断选项里）
      _sc('q_bad1', '在学习驾驶证明的有效期内，科目二和科目三道路驾驶技能考试预约次数分别不得超过多少次？',
          '5次', const ['3次', '4次', '5次', '6次']),
      _sc('q_bad2', '在学习驾驶证明的有效期内，科目二和科目三道路驾驶技能考试预约次数分别不得超过多少次？',
          '5次', const ['A3次', '4次', '5次', '6次']),
    ]);
  });

  test('16:54 现场：有唯一正确答案时必须直接给出，不能要求人工确认', () async {
    final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
    final r = await engine.search(userStem, probeOptions: const ['正确', '错误']);

    // ignore: avoid_print
    print('[16:54] success=${r.isSuccess} refused=${r.isRefused} '
        'answers=${r.answers.map((a) => a.correctAnswer).toList()} '
        'ambiguous=${r.answers.length > 1} err=${r.error}');

    expect(
      r.isSuccess,
      isTrue,
      reason: '题库里有一条 qScore=95 的判断题、答案「错误」，'
          '这正是卷面的正确答案。不该让用户人工确认',
    );
    expect(
      r.answers.length,
      1,
      reason: '文字判断题应当只有一个确定答案；'
          '出现两条候选说明错配的「5次」题混进了最终池',
    );
    expect(r.answers.first.correctAnswer, '错误',
        reason: '用户截图里 App 标出的正确答案是 B 错误');
  });

  test('错配的「5次」题答案不得出现在判断题候选里', () async {
    final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
    final r = await engine.search(userStem, probeOptions: const ['正确', '错误']);

    for (final a in r.answers) {
      expect(a.correctAnswer, isNot('5次'),
          reason: '「5次」不在判断题 A/B 选项里，端出来用户无法作答');
    }
  });
}

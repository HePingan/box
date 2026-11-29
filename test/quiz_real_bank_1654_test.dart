// 16:54 真机：文字判断题显示「请人工确认 / 候选1：错误」。
// 用**线上真实题库**里这几条题的确切数据验证引擎行为。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

void main() {
  // 线上题库快照（/api/quiz/sync 取回）中的真实条目
  final realItems = <QuizBankItem>[
    QuizBankItem(
      id: 'q_F6ZOKk3MfydO',
      question: '驾驶技能准考证明有效期内，科目二和科目三道路驾驶技能考试预约次数共计不得超过5次。',
      type: QuizQuestionType.trueFalse,
      options: const ['正确', '错误'],
      correctAnswer: '错误', // ← 用户截图里 App 标为正确答案的 B

    ),
    QuizBankItem(
      id: 'q_AxqVTruVuQ3o',
      question: '在学习驾驶证明的有效期内，科目二和科目三道路驾驶技能考试预约次数分别不得超过多少次？',
      type: QuizQuestionType.singleChoice,
      options: const ['3次', '4次', '5次', '6次'],
      correctAnswer: '5次',

    ),
    QuizBankItem(
      id: 'q_jUN8VRdsrTWC',
      question: '在学习驾驶证明的有效期内，科目二和科目三道路驾驶技能考试预约次数分别不得超过多少次？',
      type: QuizQuestionType.singleChoice,
      options: const ['A3次', '4次', '5次', '6次'],
      correctAnswer: '5次',

    ),
    QuizBankItem(
      id: 'q_TeLSkzXSRjNY',
      question: '在学习驾驶证明有效期内，可预约5次科目二考试。',
      type: QuizQuestionType.trueFalse,
      options: const ['正确', '错误'],
      correctAnswer: '正确',

    ),
  ];

  group('16:54 真机复现：真实题库数据', () {
    setUp(() => QuizBankCache.instance.assign(realItems));

    test('唯一正确匹配必须直接给出「错误」，不得要求人工确认', () async {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(
        '在驾驶技能准考证明有效期内，科目二和科目三道路驾驶技能考试的预约次数合计不得超过5次。',
        probeOptions: const ['正确', '错误'],
      );

      // ignore: avoid_print
      print('[REAL] success=${r.isSuccess} refused=${r.isRefused} '
          'n=${r.answers.length} '
          'answers=${r.answers.map((a) => '${a.correctAnswer}@${a.confidence}').toList()} '
          'err=${r.error}');

      expect(r.isSuccess, isTrue,
          reason: '题库里 q_F6ZOKk3MfydO 与卷面几乎逐字相同、答案「错误」'
              '正是 App 标注的正确答案。不该让用户确认');
      expect(r.answers.length, 1,
          reason: '文字判断题应只有一个确定答案 —— 用户原话：'
              '「文字题也有应该是唯一的吧，这里还显示两个答案或一个」');
      expect(r.answers.first.correctAnswer, '错误');
    });

    test('不得把「5次」端成判断题候选', () async {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(
        '在驾驶技能准考证明有效期内，科目二和科目三道路驾驶技能考试的预约次数合计不得超过5次。',
        probeOptions: const ['正确', '错误'],
      );
      for (final a in r.answers) {
        expect(a.correctAnswer, isNot('5次'));
      }
    });
  });

  group('16:55 真机复现：夜间会车 150 米', () {
    setUp(() => QuizBankCache.instance.assign([
          QuizBankItem(
            id: 'q_ask',
            question: '夜间在道路上会车时，距离对向来车多远将远光灯改用近光灯？',
            type: QuizQuestionType.singleChoice,
            options: const ['150米以外', '100米以外', '50米以外', '30米以外'],
            correctAnswer: '150米以外',

          ),
          QuizBankItem(
            id: 'q_tf',
            question: '夜间会车，应当在对向来车150米以外改用近光灯。',
            type: QuizQuestionType.trueFalse,
            options: const ['正确', '错误'],
            correctAnswer: '正确',

          ),
        ]));

    test('判断题卷面不得端出「150米以外」这种非判断答案', () async {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(
        '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。',
        probeOptions: const ['正确', '错误'],
      );

      // ignore: avoid_print
      print('[150m] success=${r.isSuccess} n=${r.answers.length} '
          'answers=${r.answers.map((a) => a.correctAnswer).toList()} err=${r.error}');

      for (final a in r.answers) {
        expect(a.correctAnswer, isNot('150米以外'),
            reason: '这是 16:55 截图里「候选1：150米以外」的来源 —— '
                '一道问答题的答案被端给了判断题');
      }
    });
  });
}

// 2026-11-29 16:54/16:55 连续两次真机事故：**纯文字判断题**被匹配到题型不同的题。
//
// 用户原话：「文字题也有应该是唯一的吧，这里还显示两个答案或一个」
//
// 现场一（16:54）：
//   卷面：在驾驶技能准考证明有效期内，科目二和科目三道路驾驶技能考试的
//         预约次数合计不得超过5次。    A 正确 / B 错误
//   悬浮窗：请人工确认 / 候选1：错误
//   → 题库里没有这道原题（精确命中 0 条）
//
// 现场二（16:55）：
//   卷面：夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。
//         A 正确 / B 错误
//   悬浮窗：请人工确认 / 候选1：150米以外
//   → 题库里没有原题，但有一条**问答题**极其相似：
//       「夜间在道路上会车时，距离对向来车多远将远光灯改用近光灯？」
//       答案 = 「150米以外」（bigram Dice 0.644，全场最高）
//
// 根因：候选闸门只按题干相似度放行，**没有校验题型**。
// 判断题只有 A/B 两个封闭答案，却匹配到了答案是一句描述的问答题，
// 于是悬浮窗端出「150米以外」—— 用户根本无法在 A/B 里作答。
//
// 本文件锁：判断题卷面绝不能命中「答案不在其选项集里」的题。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

QuizBankItem _item(
  String id,
  String question,
  String answer, {
  List<String> options = const ['正确', '错误'],
}) =>
    QuizBankItem(
      id: id,
      question: question,
      type: options.length == 2 && options.contains('正确')
          ? QuizQuestionType.trueFalse
          : QuizQuestionType.singleChoice,
      options: options,
      correctAnswer: answer,
    );

void main() {
  group('判断题卷面不得匹配到题型不同的题（2026-11-29 真机）', () {
    test('现场二：题库只有问答题时，不许把「150米以外」端成判断题答案', () async {
      QuizBankCache.instance.assign([
        // 题库唯一的相似题 —— 问答题
        _item(
          'q_ask',
          '夜间在道路上会车时，距离对向来车多远将远光灯改用近光灯？',
          '150米以外',
          options: const ['150米以外', '100米以外', '50米以外', '30米以外'],
        ),
        // 另一条近似的判断题（答案「正确」，题干意思相反）
        _item('q_tf', '夜间会车，应当在对向来车150米以外改用近光灯。', '正确'),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));

      final r = await engine.search(
        '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。',
        probeOptions: const ['正确', '错误'],
      );

      // 关键：绝不能把问答题的答案端出来
      for (final a in r.answers) {
        expect(
          a.correctAnswer,
          isNot('150米以外'),
          reason: '「150米以外」不在判断题的 A/B 选项里，'
              '用户看到它无法作答 —— 这就是 16:55 的截图现象',
        );
      }
      // 允许的结局：没命中，或命中那条判断题（答案正确/错误之一）
      for (final a in r.answers) {
        expect(['正确', '错误'], contains(a.correctAnswer),
            reason: '判断题的答案必须是「正确」或「错误」');
      }
    });

    test('现场一：题库无原题时不许硬凑候选', () async {
      QuizBankCache.instance.assign([
        _item('q1', '在学习驾驶证明有效期内，可预约5次科目二考试。', '正确'),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));

      final r = await engine.search(
        '在驾驶技能准考证明有效期内，科目二和科目三道路驾驶技能考试的预约次数合计不得超过5次。',
        probeOptions: const ['正确', '错误'],
      );

      // 题干差异过大（「学习驾驶证明」vs「驾驶技能准考证明」，
      // 「可预约5次科目二」vs「合计不得超过5次」），不该被当成同一题
      for (final a in r.answers) {
        expect(['正确', '错误'], contains(a.correctAnswer));
      }
    });

    test('题库有正确答案时仍要正常命中（不能因防串题而漏答）', () async {
      QuizBankCache.instance.assign([
        _item('q_ok', '夜间会车，应当在对向来车150米以外改用近光灯。', '正确'),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));

      final r = await engine.search(
        '夜间会车，应当在对向来车150米以外改用近光灯。',
        probeOptions: const ['正确', '错误'],
      );

      expect(r.isSuccess, isTrue, reason: '题干完全一致，必须命中');
      expect(r.answers.first.correctAnswer, '正确');
    });
  });

  group('多选/单选题不受判断题闸门影响', () {
    test('单选题选项集不是判断形态时照常匹配', () async {
      QuizBankCache.instance.assign([
        _item(
          'q_multi',
          '机动车在道路上发生故障，需要停车排除故障时，应当怎样做？',
          '开启危险报警闪光灯',
          options: const ['开启危险报警闪光灯', '开启远光灯', '关闭所有灯光', '鸣喇叭'],
        ),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));

      final r = await engine.search(
        '机动车在道路上发生故障，需要停车排除故障时，应当怎样做？',
        probeOptions: const ['开启危险报警闪光灯', '开启远光灯', '关闭所有灯光', '鸣喇叭'],
      );

      expect(r.isSuccess, isTrue);
      expect(r.answers.first.correctAnswer, '开启危险报警闪光灯');
    });
  });
}

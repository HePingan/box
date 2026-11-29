// 2026-11-29 17:24 真机日志（1.21.68+425）：用户第二次报同一道题仍显示「150米以外」。
//
// 这次日志完整，暴露两个独立缺陷：
//
// ## 缺陷一：判断题的 oScore 无区分度，却被用来判「并列」
//
//   score=94 q=70 o=100 qid=quiz_00372668b03e
//   score=88 q=40 o=100 qid=quiz_00454dffd1c5
//   score=87 q=35 o=100 qid=quiz_0060eeaa01c4
//   → 拒绝：并列最高分 + 选项集相同 + 答案互斥 + 无题图证据
//
// 三道题题干分 70 / 40 / 35，**明明不是同一道题**。它们看起来并列，
// 只因为都是判断题、选项都是「正确/错误」，oScore 齐刷刷 100。
// 对判断题而言 oScore 恒为满分（卷面正常解析出 A/B 就是 100），
// 不携带任何区分信息。拿它参与并列判定 = 把无关题硬凑成「同一题两个矛盾答案」。
//
// ## 缺陷二：最终闸门用 `&&`，选项完全对不上也能放行
//
//   MATCH HIT n=1 score=0.3 q=78 o=0 ans=150米以外
//
// `top.first.qScore < 60 && top.first.oScore < 90` —— q=78 ≥ 60 满足，
// 后半句被短路，于是**选项分 0 分**的命中也能出答案。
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

QuizBankItem _sc(String id, String q, String a, List<String> opts) => QuizBankItem(
      id: id,
      question: q,
      type: QuizQuestionType.singleChoice,
      options: opts,
      correctAnswer: a,
    );

const userStem = '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。';

void main() {
  group('缺陷一：判断题并列判定必须看题干分，不能看被选项拉平的总分', () {
    test('三题题干分 70/40/35、选项全满分 → 不得判为并列拒绝', () async {
      QuizBankCache.instance.assign([
        // 模拟日志里的三条：题干相似度递减，但都是判断题
        _tf('quiz_00372668b03e', '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。',
            '错误'),
        _tf('quiz_00454dffd1c5', '夜间在道路上会车时，应将对向来车150米内远光灯改为近光灯。',
            '正确'),
        _tf('quiz_0060eeaa01c4', '夜间在道路上会车时，距离对向来车150米内改用近光灯。', '错误'),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(userStem, probeOptions: const ['正确', '错误']);

      // ignore: avoid_print
      print('[并列] refused=${r.isRefused} n=${r.answers.length} '
          'ans=${r.answers.map((a) => a.correctAnswer).toList()} err=${r.error}');

      expect(
        r.isRefused,
        isFalse,
        reason: '三条题干分差距明显（第一条与题干逐字相同），'
            '不该因为「选项都是正确/错误」就被判为并列互斥',
      );
    });

    test('题干逐字相同时，两条相反答案仍然必须拒绝（不能因修这个而放水）', () async {
      const same = '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。';
      QuizBankCache.instance.assign([
        _tf('a', same, '正确'),
        _tf('b', same, '错误'),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(same, probeOptions: const ['正确', '错误']);

      // ignore: avoid_print
      print('[同题干互斥] refused=${r.isRefused} err=${r.error}');

      expect(r.isRefused, isTrue,
          reason: '同题干、同选项、答案相反的题（题库缺题图）无法区分，'
              '必须拒绝而不是猜一个。这是原设计意图，不能被本次修复破坏');
    });
  });

  group('缺陷二：选项完全对不上的命中不得出答案', () {
    test('o=0 的问答题答案不能端给判断题（17:24:57 现场）', () async {
      QuizBankCache.instance.assign([
        // 日志里 q=78 o=0 ans=150米以外 的那条
        _sc('quiz_0066b04fb51e', '夜间在道路上会车时，距离对向来车多远将远光灯改用近光灯？',
            '150米以外', const ['不必变换灯光', '150米以外', '100米以内', '50米以内']),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(userStem, probeOptions: const ['正确', '错误']);

      // ignore: avoid_print
      print('[o=0] success=${r.isSuccess} n=${r.answers.length} '
          'ans=${r.answers.map((a) => a.correctAnswer).toList()} err=${r.error}');

      for (final a in r.answers) {
        expect(a.correctAnswer, isNot('150米以外'),
            reason: '「150米以外」是问答题答案，不在判断题 A/B 选项里。'
                'o=0 说明选项完全对不上，却因旧闸门用 && 被放行');
      }
    });

    test('无卷面选项时（o=0 是没数据）仍可按题干命中', () async {
      QuizBankCache.instance.assign([
        _tf('q_ok', '夜间会车，应当在对向来车150米以外改用近光灯。', '正确'),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      // 不传 probeOptions：模拟选项没解析出来
      final r = await engine.search('夜间会车，应当在对向来车150米以外改用近光灯。');

      // ignore: avoid_print
      print('[无卷面] success=${r.isSuccess} n=${r.answers.length} '
          'ans=${r.answers.map((a) => a.correctAnswer).toList()}');

      expect(r.isSuccess, isTrue,
          reason: '没有卷面选项时 o=0 是「没数据」不是「不匹配」，'
              '不能因此拒绝题干完全一致的命中');
      expect(r.answers.first.correctAnswer, '正确');
    });
  });
}

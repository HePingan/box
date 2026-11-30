// RED 回归：并列最高分且答案互斥时必须拒绝作答（不只是「候选爆炸」才拒绝）。
//
// ## 真库实证（2026-11-29，服务端 state 全量扫描）
//
// published 3525 题里，**题干与选项集完全逐字相同、但正确答案互斥**的共
// **40 组 / 86 条**。最典型：
//
//   题干: 这个标志是什么含义？
//   选项: ['前方是十字路口','前方路口不能右转','前方路口不能左转','前方路口不能直行']
//     答案 前方路口不能左转  (q_TFO-si_tuIqI)
//     答案 前方路口不能直行  (q_r9jMzm4HDPXo)
//
// 判断题也大量如此：
//
//   题干: 机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。
//   选项: ['正确','错误']
//     一条「错误」、一条「正确」
//
// 根因：图形题共 931 条（26.4%），但库里实际带题图仅 6 条（0.17%）。
// 图片不同的题（左右转标志 vs 直行标志）被剥掉题图后，只剩同一句
// 「这个标志是何含义？」和同一组选项 —— 题干、选项两个维度同时失效。
//
// ## 为什么现有护栏没拦住
//
// `stemExplosion` 护栏要求 `scored.length >= 8`。上面这些组只有 2~3 条，
// 远远够不到阈值，于是直接跳过护栏 → 取排序第一名 → 由排序的偶然
// 先后决定答案 → **必然有一半概率给出错误答案**。
//
// 护栏漏掉的真正判据不是「候选条数多」，而是「**分不出唯一赢家**」——
// 代码注释里其实已经写了这句话（`noUniqueWinner`），但把它和
// `scored.length >= 8` 用 `&&` 连在一起，导致候选少时永远不生效。
//
// ## 本测试要锁死的契约
//
//   A. 并列最高分（gap < 8）且答案互斥 → 必须拒绝作答，不得端出任一条；
//   B. 有题图指纹参与消歧时不误伤（等价于「能区分」，应放行）；
//   C. 唯一赢家领先明显（gap 大）→ 必须正常作答（护栏不能变成「啥都不答」）。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

void main() {
  // 真库那条「这个标志是什么含义？」的原始数据：两条，选项逐字相同，答案互斥。
  const twinOptions = <String>[
    '前方是十字路口',
    '前方路口不能右转',
    '前方路口不能左转',
    '前方路口不能直行',
  ];

  List<QuizBankItem> twinBank() => const <QuizBankItem>[
        QuizBankItem(
          id: 'q_TFO-si_tuIqI',
          question: '这个标志是什么含义？',
          type: QuizQuestionType.singleChoice,
          options: twinOptions,
          correctAnswer: '前方路口不能左转',
        ),
        QuizBankItem(
          id: 'q_r9jMzm4HDPXo',
          question: '这个标志是什么含义？',
          type: QuizQuestionType.singleChoice,
          options: twinOptions,
          correctAnswer: '前方路口不能直行',
        ),
      ];

  group('并列最高分 + 答案互斥', () {
    test('A: 两条完全并列的孪生题，必须拒绝作答而不是二选一', () async {
      QuizBankCache.instance.assign(twinBank());
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));

      // 卷面完整拿到 4 个选项 —— 与题库逐字一致，因此两条 oScore 都是 100，
      // 题干 qScore 也都是 100，**总分完全相同**。引擎没有任何信号可区分。
      final r = await engine.search(
        '这个标志是什么含义？',
        probeOptions: twinOptions,
      );

      // ignore: avoid_print
      print('[A] success=${r.isSuccess} n=${r.answers.length} '
          'answers=${r.answers.map((a) => a.correctAnswer).toList()} '
          'stemExplosion=${r.stemExplosion} err=${r.error}');

      expect(
        r.answers,
        isEmpty,
        reason: '两条候选总分并列、选项逐字相同、答案互斥，'
            '端出任一条都等于 50% 概率给错答案。'
            '实际端出了：${r.answers.map((a) => a.correctAnswer).toList()}',
      );
      expect(r.isSuccess, isFalse);
      // 提示必须让用户知道该看图，否则他会以为题库坏了。
      // 2026-11-30：文案改成分行短句（长句在窄窗里折成 4~5 行糊成色块），
      // 判据从「题图」二字改为语义片段「图」+「分不出/定」。
      expect(
        r.error,
        anyOf(contains('题图'), contains('图才能定')),
        reason: '拒绝作答时必须引导用户看图，实际提示：${r.error}',
      );
      // 2026-11-29 口径：这是「拒绝」，不是「未命中」。
      expect(r.isRefused, isTrue,
          reason: '题库里有这道题（两条），只是答案互斥，不能说成未命中');
    });

    test('A1: 已知看图题在无 AI 兜底时也必须拒绝，且标记为 refused', () async {
      // 关键安全用例：1.21.65 起「已知必看图」的题会跳过本地匹配直接
      // 交 AI 读屏。但**AI 关掉时不能因此变成静默未命中** ——
      // 那会让用户以为题库缺题，而实际是库里有矛盾答案。
      QuizBankCache.instance.assign(twinBank());
      final engine = QuizEngine(
        config: const QuizConfig(bankEnabled: true, allowExternalApi: false),
      );

      final r = await engine.search(
        '这个标志是什么含义？',
        probeOptions: twinOptions,
      );

      expect(r.isSuccess, isFalse);
      expect(r.answers, isEmpty);
      expect(
        r.isRefused,
        isTrue,
        reason: '跳过本地匹配不等于"题库没有"：仍须报告"有这题但拒绝作答"',
      );
      expect(r.error, anyOf(contains('题图'), contains('图才能定')));
    });

    test('A2: 判断题孪生（正确/错误互斥）同样必须拒绝', () async {
      const opt = <String>['正确', '错误'];
      QuizBankCache.instance.assign(const <QuizBankItem>[
        QuizBankItem(
          id: 'q_6dgIDVr9EQD1',
          question: '机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。',
          type: QuizQuestionType.trueFalse,
          options: opt,
          correctAnswer: '错误',
        ),
        QuizBankItem(
          id: 'q_yS8Gtmsj7w9i',
          question: '机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。',
          type: QuizQuestionType.trueFalse,
          options: opt,
          correctAnswer: '正确',
        ),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(
        '机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。',
        probeOptions: opt,
      );
      // ignore: avoid_print
      print('[A2] n=${r.answers.length} err=${r.error}');
      expect(r.answers, isEmpty,
          reason: '判断题只有正确/错误两种答案，并列时给了任一个都是猜');
    });
  });

  group('护栏不得误伤', () {
    test('C: 唯一赢家领先明显时照常作答', () async {
      // 同题干两条，但**选项集不同**（真实库里「限速」类变体就是这样）：
      // 卷面给出的是第一条的选项集，第二条对不上 → oScore 拉开 → 唯一赢家。
      const bank = <QuizBankItem>[
        QuizBankItem(
          id: 'q_win',
          question: '在图中高速公路行驶，车速不得超过（ ）。',
          type: QuizQuestionType.singleChoice,
          options: ['120公里/小时', '100公里/小时', '90公里/小时', '60公里/小时'],
          correctAnswer: '120公里/小时',
        ),
        QuizBankItem(
          id: 'q_other',
          question: '在图中高速公路行驶，车速不得超过（ ）。',
          type: QuizQuestionType.singleChoice,
          options: ['警示牌', '指路牌', '禁令牌', '旅游区标志'],
          correctAnswer: '警示牌',
        ),
      ];
      QuizBankCache.instance.assign(bank);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(
        '在图中高速公路行驶，车速不得超过（ ）。',
        probeOptions: const ['120公里/小时', '100公里/小时', '90公里/小时', '60公里/小时'],
      );
      // ignore: avoid_print
      print('[C] success=${r.isSuccess} answers=${r.answers.map((a) => a.correctAnswer).toList()}');
      expect(r.isSuccess, isTrue, reason: '选项能对齐时护栏不该拦，否则本地库彻底废掉');
      expect(r.answers.first.correctAnswer, '120公里/小时');
    });
  });
}

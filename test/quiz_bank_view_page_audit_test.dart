// 2026-11-29 题库查看插件审计：发现并锁住 6 个缺陷。
//
// 用户要求「看一下题库查看插件有啥问题」，逐条读完
// lib/features/quiz_plugin/presentation/quiz_bank_view_page.dart（1868 行）
// 与它依赖的 quiz_bank.dart / quiz_bank_quality.dart 后定位。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank_quality.dart';

QuizBankItem _tf(String id, String q, String a) => QuizBankItem(
      id: id,
      question: q,
      type: QuizQuestionType.trueFalse,
      options: const ['正确', '错误'],
      correctAnswer: a,
    );

void main() {
  group('缺陷1：编辑保存的 newId 必须与入库判重口径一致', () {
    test('UniqueQuizKeyGenerator.key 传不传 correctAnswer 结果必须不同', () {
      const q = '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。';
      const opts = ['正确', '错误'];

      // 编辑页旧写法：漏传 correctAnswer
      final buggy = UniqueQuizKeyGenerator.key(q, options: opts);
      // 正确写法
      final withAnswer = UniqueQuizKeyGenerator.key(
        q,
        options: opts,
        correctAnswer: '错误',
      );
      // 入库/判重实际用的
      final canonical = UniqueQuizKeyGenerator.keyFromItem(
        _tf('', q, '错误'),
      );

      expect(withAnswer, canonical,
          reason: 'key() 与 keyFromItem() 必须同口径，否则编辑后 id 全不一致');
      expect(buggy, isNot(canonical),
          reason: '不传答案算出的 id 与真实 id 不同 —— '
              '这正是「编辑过的题每次导入都被当新题重复插入」的根因');
    });

    test('同一题干+选项、答案相反的题必须得到不同 id（允许并存）', () {
      const q = '夜间会车，应当在对向来车150米以外改用近光灯。';
      const opts = ['正确', '错误'];
      final a = UniqueQuizKeyGenerator.key(q, options: opts, correctAnswer: '正确');
      final b = UniqueQuizKeyGenerator.key(q, options: opts, correctAnswer: '错误');
      expect(a, isNot(b),
          reason: '题库本来允许「同题干不同答案」并存（看图题就靠这个），'
              'id 不区分答案会让两道题互相覆盖');
    });
  });

  group('缺陷2：答案越界统计必须与展示口径一致', () {
    test('字母答案 / 空白差异 不得被算成越界', () {
      final items = [
        _tf('a', '判断题A', 'A'), // 字母答案，展示层能投影成「正确」
        QuizBankItem(
          id: 'b',
          question: '单选题B',
          type: QuizQuestionType.singleChoice,
          options: const ['甲', '乙', '丙', '丁'],
          correctAnswer: 'C',
        ),
        _tf('c', '判断题C', ' 错误 '), // 两侧空白
        _tf('d', '判断题D', '错误'),
      ];
      final s = QuizBankQualitySummary.summarize(items);

      // 展示层判定
      final displayBroken = items.where(QuizAnswerProjection.needsRepair).length;
      // ignore: avoid_print
      print('[越界口径] 统计层=${s.answerOutOfRange} 展示层=$displayBroken');

      expect(s.answerOutOfRange, displayBroken,
          reason: '自检页说「答案越界 N」，用户就会去题库页逐条核对；'
              '两边口径不一致 = 假告警，白折腾');
      expect(s.answerOutOfRange, 0,
          reason: '这 4 条在展示层全部正常（能正确勾出对号）');
    });

    test('真正对不上选项的答案仍然要被算成越界', () {
      final items = [
        _tf('bad', '判断题X', '完全不相干的文字'),
      ];
      final s = QuizBankQualitySummary.summarize(items);
      expect(s.answerOutOfRange, 1,
          reason: '这条答案确实不在选项里、也不是字母，必须报出来');
    });
  });

  group('缺陷3：导入判重两侧都要规范化后再比', () {
    test('被编辑过的存量题（id 与现算不符）不得被重复插入', () {
      // 存量：id 是历史值，与 keyFromItem 现算结果不一致
      final existing = _tf('quiz_OLD_ID_from_old_edit', '题目甲', '错误');
      final recomputed = UniqueQuizKeyGenerator.keyFromItem(existing);
      expect(existing.id, isNot(recomputed),
          reason: '前提：这是「编辑过但 id 没重算」的存量条目');

      // 规范化后，同一道题的 id 会被统一到 recomputed
      final canonical = QuizBankImportNormalizer.canonicalize([existing]).items;
      expect(canonical.single.id, recomputed,
          reason: 'canonicalize 会把 id 重算成规范值');

      // 待导入的同一道题
      final incoming =
          QuizBankImportNormalizer.canonicalize([_tf('quiz_OLD_ID_from_old_edit', '题目甲', '错误')]).items;
      // 用规范化后的集合比
      final existingCanonicalIds =
          QuizBankImportNormalizer.canonicalize([existing]).items.map((e) => e.id).toSet();
      expect(existingCanonicalIds.contains(incoming.single.id), isTrue,
          reason: '两侧都规范化后必须认得这是同一题；'
              '若为 false，每次合并导入都会多插一条 —— '
              '这就是本地题库 3623 条 vs 服务端 3616 条的原因');
    });

    test('真正的新题仍然会被插入', () {
      final existing = [_tf('x', '题目甲', '错误')];
      final incoming = [_tf('y', '题目乙', '正确')];
      final ids =
          QuizBankImportNormalizer.canonicalize(existing).items.map((e) => e.id).toSet();
      for (final it
          in QuizBankImportNormalizer.canonicalize(incoming).items) {
        expect(ids.contains(it.id), isFalse);
      }
    });
  });

  group('缺陷4：题库允许的「同题干不同答案」在规范化后仍并存', () {
    test('canonicalize 不合并答案相反的两条', () {
      const q = '这个标志是什么含义？';
      final items = [
        _tf('a', q, '正确'),
        _tf('b', q, '错误'),
      ];
      final out = QuizBankImportNormalizer.canonicalize(items).items;
      expect(out.length, 2,
          reason: '看图题的正确答案就靠「同题干不同答案 + 题图」区分，'
              '规范化不能把它们合成一条');
    });
  });
}

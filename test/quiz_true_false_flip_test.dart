// 2026-11-29 真实事故复现（用户澄清：不是解析页残留，是助手主动给的答案）。
//
// 现场：
//   题目：已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月为实习期。
//   题库答案：错误（线上快照 q__5fElFfv4TQP，revision=2，从未改过）
//   题目 App 的正确答案：错误（选项 B）
//   悬浮窗显示：答案：正确   ← 助手自己给的，用户照它选 A，答错
//
// 所以不是"上一题残留"，而是**这道题被算反了**。
// 本文件用真实的题库数据 + 各种卷面形态，找出答案翻转的确切条件。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_answer_aligner.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';

void main() {
  const stem = '已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月为实习期。';
  const bankOptions = ['正确', '错误'];
  const bankAnswer = '错误'; // 线上题库真实答案

  QuizAnswerAlignment align({
    required List<String> probeOptions,
    String answer = bankAnswer,
  }) =>
      QuizAnswerAligner.align(
        bankAnswer: answer,
        bankOptions: bankOptions,
        probeOptions: probeOptions,
      );

  group('判断题答案绝不能翻面（这是害用户答错题的底线）', () {
    test('卷面顺序与题库一致（正确/错误）→ 必须对齐到「错误」', () {
      final a = align(probeOptions: const ['正确', '错误']);
      expect(a.probeOption, '错误',
          reason: '题库答案是错误，卷面第二个也是错误，对齐必须落到「错误」');
      expect(a.displayAnswer, contains('错误'));
      expect(a.displayAnswer, isNot(contains('正确')));
    });

    test('卷面顺序颠倒（错误/正确）→ 仍必须对齐到「错误」', () {
      final a = align(probeOptions: const ['错误', '正确']);
      expect(a.probeOption, '错误',
          reason: '卷面顺序变了，但「错误」这一项还在，'
              '必须按内容对齐而不是按位置硬贴');
      expect(a.displayAnswer, contains('错误'));
    });

    test('卷面只有字母、无选项正文 → 不许按位置硬贴翻转答案', () {
      final a = align(probeOptions: const []);
      // 无卷面时退回题库原文，必须还是「错误」
      expect(a.probeOption.isEmpty || a.probeOption == '错误', isTrue,
          reason: '没有卷面证据时只能念题库答案，不能猜');
      expect(a.displayAnswer, isNot(contains('正确')));
    });

    test('题库答案是字母 B、卷面是 正确/错误 → 必须落到「错误」', () {
      // 另一种真实形态：题库只存了字母
      final a = align(
        probeOptions: const ['正确', '错误'],
        answer: 'B',
      );
      expect(a.probeOption, '错误',
          reason: 'B 是第二个选项，卷面第二个就是「错误」');
    });

    test('题库答案是字母 B、卷面顺序颠倒 → 不能按位置贴成「正确」', () {
      // 这里就该拒绝按位映射：题库 B 指的内容已经无法与卷面确认
      final a = align(
        probeOptions: const ['错误', '正确'],
        answer: 'B',
      );
      expect(
        a.probeOption,
        isNot('正确'),
        reason: '卷面被 OCR 读成「错误/正确」时，题库的 B 若按位置贴会变成'
            '「正确」——与真实答案相反。宁可不对齐也不能翻面',
      );
    });
  });

  group('同义/近似算法不能把 正确 和 错误 判为同一项', () {
    test('直接问：正确 vs 错误 的对齐结果', () {
      final a = align(
        probeOptions: const ['正确', '错误'],
        answer: '错误',
      );
      expect(a.probeOption, '错误');
    });

    test('答案「错误」不会因包含/相似度被贴到「正确」', () {
      // 反向确认：如果算法把「错误」贴到「正确」，probeOption 会是「正确」
      for (final opts in [
        const ['正确', '错误'],
        const ['错误', '正确'],
        const ['正确'],
        const ['错误'],
      ]) {
        final a = align(probeOptions: opts, answer: '错误');
        expect(
          a.probeOption,
          isNot('正确'),
          reason: '卷面=$opts 时答案被贴成了「正确」——这就是 15:55 的事故',
        );
      }
    });
  });

  group('口语化判断题答案形态', () {
    test('题库答案写成「错误。」带句号也能对上', () {
      final a = align(
        probeOptions: const ['正确', '错误'],
        answer: '错误。',
      );
      expect(a.probeOption, isNot('正确'));
    });

    test('题库答案是大写字母带前缀「答案：B」', () {
      final a = align(
        probeOptions: const ['正确', '错误'],
        answer: '答案：B',
      );
      expect(a.probeOption, '错误');
    });
  });
}

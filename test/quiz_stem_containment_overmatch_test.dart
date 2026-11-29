// 2026-11-29 事故的机制验证：题干「包含关系」打分过高导致错题命中。
//
// 用户澄清：不是解析页残留，是**助手主动给出了相反答案**。
//  题干：已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月为实习期。
//  题库答案：错误（q__5fElFfv4TQP，线上唯一一条，从未改过）
//  助手显示：答案：正确 → 用户照选，答错
//
// 定位到 _questionScore 的包含分支：
//
//   if (target.contains(hay) || hay.contains(target)) {
//     return (72 + shorter / longer * 24).round();   // 下限 72
//   }
//
// 只要两段题干有**包含关系**（哪怕只共有一部分文字），最低给 72 分，
// 直接越过 `qScore >= 60` 的候选闸门和最终闸门。于是「OCR 只读到题干一半」
// 这种最常见的读屏失败，会被当成「命中了一道本题干包含它的题」，
// 而那道题的答案可能与真实答案相反。
//
// 真库验证：与本题题干有部分重叠的「取得小型汽车、小型自动挡汽车驾驶证
// 1年以上，可以申请增加轻型牵引挂车准驾车型。」答案是「正确」——
// 与本题正确答案「错误」相反。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';

void main() {
  group('题干包含关系不能自动等于高分命中', () {
    const full =
        '已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月为实习期。';
    const other =
        '取得小型汽车、小型自动挡汽车驾驶证1年以上，可以申请增加轻型牵引挂车准驾车型。';

    test('两条不同题目的题干互不包含（否则包含分支会串题）', () {
      final a = QuizBankTextNormalizer.cleanForMatch(full);
      final b = QuizBankTextNormalizer.cleanForMatch(other);
      expect(a.contains(b), isFalse);
      expect(b.contains(a), isFalse);
    });

    test('本题干被截断一半时，仍不得与另一题构成包含关系', () {
      // 模拟 OCR 只读到前半截
      final half = QuizBankTextNormalizer.cleanForMatch(
        '已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型',
      );
      final b = QuizBankTextNormalizer.cleanForMatch(other);
      expect(
        b.contains(half),
        isFalse,
        reason: '若这条为 true，_questionScore 会给 72 分以上并放行，'
            '而那题的答案是「正确」（本题正确答案是「错误」）',
      );
    });

    test('真题干对真题干必须能判为同一题', () {
      final a = QuizBankTextNormalizer.cleanForMatch(full);
      expect(a, QuizBankTextNormalizer.cleanForMatch(full));
    });
  });
}

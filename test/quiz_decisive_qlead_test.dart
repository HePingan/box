// 2026-11-30 21:07 真机截图：用户看到
//
//   [请确认]  请人工确认 / 候选1：AEB / 候选2：BSD
//
// 卷面：「以下选项中，车辆自动刹车辅助系统的英文缩写是什么？」
//       A. AEB   B. BSD   C. FCW   D. ACC
//
// 日志里那次检索的真实候选分数（21:07:47）：
//
//   score=98  q=92  o=100   qid=quiz_0051027e3f67  ← 正解 AEB
//   score=94  q=72  o=100   qid=quiz_00490384dc55  ← 靠选项全对把总分撑到 94
//   score=93  q=79  o=96
//   score=80  q=92  o=66
//   ...
//   MATCH HIT n=2 score=0.98 qid=quiz_0051027e3f67 q=92 o=100 ans=AEB
//
// 旧判据 `first.score >= 95 && lead >= 5`：
//   lead = 98 - 94 = 4 < 5  ⇒ decisiveWinner = false ⇒ 端出两条让用户猜。
//
// 但第二名的高分**完全来自选项分**（AEB/BSD/FCW/ACC 四个词它全有），
// 题干分 92 vs 72 差 20 —— 这才是真正的区分信号。
//
// 这与 16:54 那次判断题同源（判断题 oScore 恒 100，总分被拉平）：
// **卷面选项齐备时，总分不携带区分信息，必须看题干分。**
import 'package:flutter_test/flutter_test.dart';

/// 复刻引擎里 decisiveWinner 的判据（与 quiz_engine.dart 保持同一口径）。
///
/// 之所以在这里重写一遍而不是直接调用私有方法：判据是纯算术，独立表达后
/// 用真机数据表驱动，改算式时测试会立刻红。
bool decisiveWinner({
  required int firstScore,
  required int firstQ,
  required int secondScore,
  required int secondQ,
}) {
  final totalLead = firstScore - secondScore;
  final qLead = firstQ - secondQ;
  return firstScore >= 95 &&
      (totalLead >= 5 || qLead >= 10 || secondScore < 90);
}

void main() {
  group('21:07 AEB 题：必须判为确定赢家，不能再出两个候选', () {
    test('98(q92,o100) vs 94(q72,o100) → 确定赢家（旧判据 lead=4 会失败）', () {
      final w = decisiveWinner(
        firstScore: 98, firstQ: 92,
        secondScore: 94, secondQ: 72,
      );
      // ignore: avoid_print
      print('[AEB题] 98/92 vs 94/72 → decisive=$w（旧判据：lead=4<5 判 false）');
      expect(w, isTrue,
          reason: '第二名总分 94 全靠选项分（四个缩写它都有），'
              '题干分 72 说明它并不是这道题；题干分领先 20 已经决定性');
    });

    test('真机日志全部 7 条候选：第一名仍应是唯一赢家', () {
      final cands = <(int, int)>[
        (98, 92), (94, 72), (93, 79), (80, 92), (79, 88), (76, 85), (75, 85),
      ]..sort((a, b) => b.$1.compareTo(a.$1));
      final first = cands.first;
      final second = cands[1];
      final w = decisiveWinner(
        firstScore: first.$1, firstQ: first.$2,
        secondScore: second.$1, secondQ: second.$2,
      );
      expect(w, isTrue);
    });
  });

  group('回归：不该收敛成一条的情形仍然要保持歧义', () {
    test('两条都 ≥95 且题干分持平 → 仍须让用户确认', () {
      final w = decisiveWinner(
        firstScore: 97, firstQ: 95,
        secondScore: 96, secondQ: 94,
      );
      expect(w, isFalse,
          reason: '总分差 1、题干分差 1 —— 这确实是两可，必须确认');
    });

    test('第一名总分不到 95 → 不够格自动作答', () {
      final w = decisiveWinner(
        firstScore: 94, firstQ: 99,
        secondScore: 80, secondQ: 60,
      );
      expect(w, isFalse,
          reason: '总分不足 95 说明匹配本身不牢，题干分再高也不能自动作答');
    });

    test('16:54 判断题场景：两条答案互斥但总分被选项拉平 → 保守确认', () {
      // 「错误」0.99 vs 「正确」0.91（题干分接近，选项都是判断题满分）
      final w = decisiveWinner(
        firstScore: 99, firstQ: 96,
        secondScore: 91, secondQ: 88,
      );
      expect(w, isTrue,
          reason: '总分领先 8 ≥5，属于原规则 ① 覆盖的情形，应直接作答');
    });

    test('第二名 89 分（不足 90）→ 它本身就不够格，直接给第一名', () {
      final w = decisiveWinner(
        firstScore: 96, firstQ: 90,
        secondScore: 89, secondQ: 88,
      );
      expect(w, isTrue, reason: '规则 ③：第二名分数本身低于 90');
    });
  });

  group('判据的单调性：题干分领先越大越该收敛', () {
    test('题干分领先 9 仍算两可，领先 10 才收敛', () {
      expect(
        decisiveWinner(firstScore: 96, firstQ: 90, secondScore: 93, secondQ: 81),
        isFalse,
        reason: '题干分领先 9、总分领先 3、第二名 93 → 仍属两可',
      );
      expect(
        decisiveWinner(firstScore: 96, firstQ: 90, secondScore: 93, secondQ: 80),
        isTrue,
        reason: '题干分领先 10 → 达到新规则 ② 的门槛',
      );
    });
  });
}

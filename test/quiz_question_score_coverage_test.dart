// 2026-11-29 事故：题干包含关系给 72 分下限 → OCR 半截题干可串到别题。
//
// _questionScore 的包含分支：
//
//   if (target.contains(hay) || hay.contains(target)) {
//     return (72 + shorter / longer * 24).round();   // 下限 72
//   }
//
// 「target.contains(hay)」= 题库题干包含**读屏到的题干**。
// 也就是说：读屏只读到一小段（最典型的读屏/OCR 失败形态），
// 只要这一小段正好出现在某条题库题干里，就拿到 ≥72 分，直接越过
// `qScore >= 60` 的候选闸门。
//
// 本例实证：本题（答案=错误）的题干若被截成
// 「已持有小型自动挡汽车驾驶证的」，它不会被别的题包含；
// 但题库里存在大量共享前缀的题型，一旦截取位置落在共享段上就会串题。
//
// 这条测试锁：**短题干被长题干包含时，分数必须随长度比例显著下降**，
// 不能一律给 72 分以上把「可能命中」说成「确定命中」。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

void main() {
  final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
  int score(String a, String b) => engine.debugQuestionScore(a, b);

  group('包含关系打分：短串被长串包含时不能拿到高分', () {
    test('完全相同 → 100', () {
      expect(score('机动车不得随意掉头', '机动车不得随意掉头'), 100);
    });

    test('极短片段被完整题干包含 → 必须是低分（不能让半截题干冒充命中）', () {
      const fragment = '已持有小型自动挡汽车驾驶证的';
      const full = '已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月为实习期。';
      final s = score(fragment, full);
      expect(
        s,
        lessThan(60),
        reason: '片段只占完整题干的一小部分（${fragment.length}/${full.length}），'
            '给它 ≥60 分就会越过候选闸门，把「可能」当「确定」——'
            '这正是 11-29 给出相反答案的路径。实际得分：$s',
      );
    });

    test('片段占题干 80% 以上时仍可判为命中', () {
      const long = '已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月为实习期。';
      const most = '已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月';
      final s = score(most, long);
      expect(s, greaterThanOrEqualTo(60),
          reason: 'OCR 只丢了尾巴时应该还能认出来，不能因为防串题而漏掉正解');
    });

    test('分数随覆盖比例单调变化（片段越短分越低）', () {
      const full = '已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月为实习期。';
      final s1 = score('已持有小型自动挡汽车驾驶证的', full);
      final s2 = score('已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型', full);
      final s3 = score('已持有小型自动挡汽车驾驶证的，增加小型汽车准驾车型后的12个月为实习期', full);
      expect(s1, lessThan(s2));
      expect(s2, lessThan(s3));
    });
  });
}

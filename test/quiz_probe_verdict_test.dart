// 试搜结论分类的契约：「拒绝作答」绝不能判成「题库没有」。
//
// 这两者给用户的行动方向完全相反：
//   refused → 「这题我库里有，但题干+选项+答案自相矛盾，不敢乱答」
//             用户该做的是对照题图，或去补题图/去重
//   miss    → 「库里压根没这题」
//             用户该做的是加题或换搜题方式
//
// 2026-11-29 的 417 版本新增了「并列互斥答案时拒绝作答」，如果试搜把它
// 报成「未命中」，用户会以为题库缺题，跑去补一批本来就存在的题。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_probe.dart';

void main() {
  QuizResult make({
    List<QuizAnswer> answers = const [],
    String? error,
    String source = '本地题库',
    int elapsedMs = 12,
    bool stemExplosion = false,
    int stemExplosionCount = 0,
    bool refused = false,
    List<QuizAnswer> refusedAnswers = const [],
  }) =>
      QuizResult(
        question: 'q',
        answers: answers,
        error: error,
        source: source,
        elapsedMs: elapsedMs,
        stemExplosion: stemExplosion,
        stemExplosionCount: stemExplosionCount,
        refused: refused,
        refusedAnswers: refusedAnswers,
      );

  group('结论分类', () {
    test('有答案 → ok', () {
      final o = QuizProbeOutcome.from(make(
        answers: const [
          QuizAnswer(correctAnswer: '违法行为', text: 'A. 违法行为'),
        ],
      ));
      expect(o.verdict, QuizProbeVerdict.ok);
      expect(o.isOk, isTrue);
      expect(o.answerCount, 1);
      expect(o.headline, contains('命中'));
    });

    test('被护栏拒绝（refused）→ refused，不是 miss', () {
      final o = QuizProbeOutcome.from(make(
        error: '该题在题库中有 2 种互斥答案（题干与选项完全相同，题库未存题图，无法区分），请对照题图作答',
        stemExplosion: true,
        stemExplosionCount: 2,
        // 2026-11-29：引擎现在会显式置 refused。只设 stemExplosion 不再
        // 被当作「拒绝」—— 那是推断，这里是事实声明。
        refused: true,
        refusedAnswers: const [
          QuizAnswer(correctAnswer: '前方路口不能左转', text: '前方路口不能左转'),
          QuizAnswer(correctAnswer: '前方路口不能直行', text: '前方路口不能直行'),
        ],
      ));
      expect(o.verdict, QuizProbeVerdict.refused,
          reason: '判成 miss 会让用户以为题库缺题，实际是库里有两组矛盾答案');
      expect(o.verdict, isNot(QuizProbeVerdict.miss));
      expect(o.headline, contains('拒绝'));
      expect(o.stemExplosion, isTrue);
      // 拒绝原因必须原样带到详情里：这是用户判断"该看图还是该补题"的依据
      expect(o.detail, contains('互斥答案'));
    });

    test('无答案且无错误 → miss', () {
      final o = QuizProbeOutcome.from(make());
      expect(o.verdict, QuizProbeVerdict.miss);
      expect(o.headline, contains('没有命中'));
    });

    test('空输入 → invalid', () {
      final o = QuizProbeOutcome.from(make(error: '题目为空'));
      expect(o.verdict, QuizProbeVerdict.invalid);
      expect(o.headline, contains('没有输入'));
    });
  });

  group('详情必须带上排查所需的三要素', () {
    test('来源 / 耗时 / 答案', () {
      final o = QuizProbeOutcome.from(make(
        answers: const [
          QuizAnswer(correctAnswer: '120公里/小时', text: 'A. 120公里/小时'),
        ],
        source: 'AI 读屏',
        elapsedMs: 3450,
      ));
      expect(o.detail, contains('来源：AI 读屏'));
      expect(o.detail, contains('耗时：3450ms'));
      expect(o.detail, contains('120公里/小时'));
      // 来源要能被单独取到，供 UI 判断「这次走的是本地库还是 AI」
      expect(o.engineSource, 'AI 读屏');
    });

    test('题干爆炸条数要显示（区分 2 条并列 vs 几十条爆炸）', () {
      final o = QuizProbeOutcome.from(make(
        error: '该题为图标题，请对照题图作答（同题干 17 条，无法区分）',
        stemExplosion: true,
        stemExplosionCount: 17,
      ));
      expect(o.detail, contains('17'));
    });
  });

  group('报告行可 grep', () {
    test('reportLine 含固定键名', () {
      final o = QuizProbeOutcome.from(make(
        answers: const [QuizAnswer(correctAnswer: 'A', text: 'A')],
      ));
      expect(o.reportLine, contains('试搜：'));
      expect(o.reportLine, contains('来源='));
      expect(o.reportLine, contains('耗时='));
      expect(o.reportLine, contains('答案数='));
      // 单行，不能带换行（否则「复制结论」里格式会乱）
      expect(o.reportLine.contains('\n'), isFalse);
    });
  });
}

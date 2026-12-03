import 'package:flutter_test/flutter_test.dart';

import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank_quality.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_self_check_page.dart';

QuizBankItem _item(
  String id,
  String question,
  String answer, {
  List<String> options = const ['甲', '乙'],
  String? image,
  String? regionHash,
  bool isNewRule = false,
}) {
  return QuizBankItem(
    id: id,
    question: question,
    type: QuizQuestionType.singleChoice,
    options: options,
    correctAnswer: answer,
    imageUrl: image,
    imageRegionHash: regionHash,
    isNewRule: isNewRule,
  );
}

void main() {
  test('题库质量摘要：带图/新规/答案越界计数', () {
    final summary = QuizBankQualitySummary.summarize([
      _item('1', '标志题', '甲', image: 'http://x/1.jpg', regionHash: 'abc'),
      _item('2', '标志题', '乙', image: 'http://x/2.jpg'),
      _item('3', '普通题', '甲', isNewRule: true),
      _item('4', '坏数据', 'D'),
    ]);
    expect(summary.total, 4);
    expect(summary.withImage, 2);
    expect(summary.withRegionHash, 1);
    expect(summary.newRule, 1);
    expect(summary.answerOutOfRange, 1);
    // 这两条同题干、选项集相同、答案互斥，但**都带题图** → 能凭图区分
    expect(summary.riskGroups, 0,
        reason: '有题图证据的组不该计为"会拒绝"');
    // 有题图时不进 visualOnly
    expect(QuizVisualOnlyStems.fromItems([
      _item('1', '标志题', '甲', image: 'http://x/1.jpg'),
      _item('2', '标志题', '乙', image: 'http://x/2.jpg'),
    ]).length, 0);
  });

  group('2026-11-29 口径修正：会拒绝 vs 能区分', () {
    test('题干+选项相同、答案互斥、无题图 → 计为会拒绝', () {
      final summary = QuizBankQualitySummary.summarize([
        _item('1', '这个标志是什么含义？', '不能左转',
            options: const ['不能左转', '不能直行', '十字路口', '不能右转']),
        _item('2', '这个标志是什么含义？', '不能直行',
            options: const ['不能左转', '不能直行', '十字路口', '不能右转']),
      ]);
      expect(summary.riskGroups, 1);
      expect(summary.riskItems, 2);
      expect(summary.riskGroupsWithoutImage, 1);
    });

    test('题干相同但选项集不同 → 不计为会拒绝（能凭选项区分）', () {
      final summary = QuizBankQualitySummary.summarize([
        _item('1', '驾驶这种机动车上路行驶属于什么行为?', '违法行为',
            options: const ['违规行为', '违章行为', '违法行为', '犯罪行为']),
        _item('2', '驾驶这种机动车上路行驶属于什么行为?', '正确',
            options: const ['正确', '错误']),
      ]);
      expect(
        summary.riskGroups,
        0,
        reason: '选项集不同就能区分：拿到 4 个选项只可能对应单选那条',
      );
      expect(summary.stemOnlyGroups, 1);
      expect(summary.stemOnlyItems, 2);
    });

    test('describe 措辞要区分两者，不能混成"同题干异答案 N 组"', () {
      final summary = QuizBankQualitySummary.summarize([
        _item('1', '这个标志是什么含义？', '不能左转', options: const ['同', '乙']),
        _item('2', '这个标志是什么含义？', '不能直行', options: const ['同', '乙']),
        _item('3', '另一道题', '甲', options: const ['甲', '乙', '丙']),
        _item('4', '另一道题', '乙', options: const ['正确', '错误']),
      ]);
      final d = summary.describe();
      expect(d, contains('会拒绝'));
      expect(d, contains('选项可区分'));
      // 两个数字必须分开报，用户才知道该修哪一批
      expect(d, contains('会拒绝 1 组/2 条'));
    });

    test('选项顺序不同不算不同集合（排序后比较）', () {
      final summary = QuizBankQualitySummary.summarize([
        _item('1', '同一题', '甲', options: const ['甲', '乙', '丙']),
        _item('2', '同一题', '乙', options: const ['丙', '乙', '甲']),
      ]);
      expect(summary.riskGroups, 1,
          reason: '选项顺序不同但集合相同，用户看到的仍是同一组选项');
    });
  });

  group('看图题集合（供跳过本地匹配用）', () {
    List<QuizBankItem> twoAnswerNoImage() => [
          _item('1', '图中路段不允许掉头。', '允许',
              options: const ['允许', '不允许']),
          _item('2', '图中路段不允许掉头。', '不允许',
              options: const ['允许', '不允许']),
        ];

    test('答案互斥且无题图 → 收录为看图题', () {
      final v = QuizVisualOnlyStems.fromItems(twoAnswerNoImage());
      expect(v.length, 1);
      expect(v.contains('图中路段不允许掉头。'), isTrue);
    });

    test('有区域指纹 → 不算看图题（匹配器能凭图区分）', () {
      final v = QuizVisualOnlyStems.fromItems([
        _item('1', '图中路段不允许掉头。', '允许',
            options: const ['允许', '不允许'], regionHash: 'abcdef0123456789'),
        _item('2', '图中路段不允许掉头。', '不允许',
            options: const ['允许', '不允许'], regionHash: 'abcdef0123456789'),
      ]);
      expect(v.length, 0);
    });

    test('答案相同的重复录入 → 不算看图题', () {
      final v = QuizVisualOnlyStems.fromItems([
        _item('1', '同一题', '甲'),
        _item('2', '同一题', '甲'),
      ]);
      expect(v.length, 0);
    });

    test('选项集不同 → 不算看图题（能区分，不该推给 AI）', () {
      // ⚠️ 2026-12-03 修正：本条结论**只对"有实义的题干"成立**。
      //
      // 原断言是「选项集不同 → 一律不算看图题」。全库实测推翻了它：
      // 「这个标志是何含义？」下挂 234 条题、215 种答案、221 种选项组合，
      // 按"题干+选项"分组每组仅 1 条 ⇒ 护栏永不触发 ⇒ 从 215 种答案里乱蒙。
      //
      // 现在的分界线不是"选项集是否相同"，而是**题干本身有无实义**：
      //   · 「图中路段不允许掉头。」→ 有实义（说了"路段不允许掉头"），
      //     选项不同确实能区分 ⇒ 不该推 AI ✅（本条继续守住）
      //   · 「这个标志是何含义？」→ 纯指代、零实义 ⇒ 必须看图
      //     （见 quiz_visual_only_stems_gap_test.dart）
      final v = QuizVisualOnlyStems.fromItems([
        _item('1', '图中路段不允许掉头。', '允许',
            options: const ['允许', '不允许']),
        _item('2', '图中路段不允许掉头。', '不允许',
            options: const ['正确', '错误']),
      ]);
      expect(v.length, 0,
          reason: '该题干有实义（"路段不允许掉头"即题目内容），'
              '选项集不同就能区分；误推给 AI 会既慢又费额度');
    });

    test('空题库安全', () {
      expect(QuizVisualOnlyStems.fromItems(const []).length, 0);
      expect(QuizVisualOnlyStems.fromItems(const []).contains('任意题'), isFalse);
    });

    test('含空白差异的题干仍能匹配上', () {
      final v = QuizVisualOnlyStems.fromItems(twoAnswerNoImage());
      expect(v.contains('图中路段 不允许掉头。'), isTrue,
          reason: '归一化要能吃掉空白差异');
    });
  });

  test('报告带上题库质量摘要，且不泄漏令牌', () {
    final report = QuizPluginSelfCheckPage.buildReport(
      status: const {'凭证模式': '匿名'},
      probe: '未自测',
      recent: const [],
      important: const [],
      bankQuality: '题库 9 题｜会拒绝 0 组/0 条',
    );
    expect(report, contains('题库 9 题'));
    expect(report, contains('凭证模式'));
    expect(report, isNot(contains('Bearer ')));
  });

  test('空题库不抛异常', () {
    final summary = QuizBankQualitySummary.summarize(const []);
    expect(summary.total, 0);
    expect(summary.describe(), contains('题库 0 题'));
  });
}

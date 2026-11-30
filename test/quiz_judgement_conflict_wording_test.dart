// 2026-11-30 真机 19:01 截图：悬浮窗对一道**判断题**说
//
//   「该题在题库中有 2 种互斥答案（题干与选项完全相同，题库未存题图，
//     无法区分），请对照题图作答」
//
// 问题是：判断题（A 正确 / B 错误）**根本没有题图**。让用户去对照一张
// 不存在的图，只会让他以为 App 坏了或题目缺图。
//
// 判断题的答案空间是封闭的（正确/错误），歧义只可能来自题库把同一题录了
// 两条相反答案 —— 那是数据问题，措辞必须指向「题库数据」而不是「缺图」。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

const _judgeStem = '驾驶小型载客汽车载人超过核定人数百分之五十以上未达到百分之百的，一次记3分。';

QuizBankItem _item(String id, String q, String a, List<String> opts) =>
    QuizBankItem(
      id: id,
      question: q,
      type: opts.length == 2 ? QuizQuestionType.trueFalse : QuizQuestionType.singleChoice,
      options: opts,
      correctAnswer: a,
    );

void main() {
  group('判断题答案互斥：措辞不能提「题图」', () {
    test('判断题冲突文案指向题库数据，不提题图', () {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      // 直接观察 _isJudgementAnswer 的口径（通过公开结果文案间接锁定）
      // 这里用 debug 版本的 findConflictingAnswers 构造真实场景
      final a = _item('j1', _judgeStem, '正确', const ['正确', '错误']);
      final b = _item('j2', _judgeStem, '错误', const ['正确', '错误']);
      final r = engine.debugConflictingAnswersText(
        stem: _judgeStem,
        items: [a, b],
        probeOptions: const ['正确', '错误'],
      );
      // ignore: avoid_print
      print('[判断题冲突文案] $r');
      expect(r, isNot(contains('题图')),
          reason: '判断题没有题图，让用户去对照不存在的图只会更困惑');
      expect(r, contains('AI'),
          reason: '应告知已改用 AI 读屏查证');
    });

    test('单选题冲突仍保留「对照题图」措辞（那里真有图）', () {
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      const singleStem = '这个标志是何含义？';
      final a = _item('s1', singleStem, '禁止超车', const ['禁止超车', '允许超车', '注意危险']);
      final b = _item('s2', singleStem, '允许超车', const ['禁止超车', '允许超车', '注意危险']);
      final r = engine.debugConflictingAnswersText(
        stem: singleStem,
        items: [a, b],
        probeOptions: const ['禁止超车', '允许超车', '注意危险'],
      );
      // ignore: avoid_print
      print('[单选题冲突文案] $r');
      expect(r, anyOf(contains('题图'), contains('图才能定')),
          reason: '看图题确实需要看原题的图，这条语义要保留');
    });
  });

  group('判断题答案空间识别', () {
    final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));

    test('「正确」「错误」「对」「错」都算判断题答案', () {
      for (final a in ['正确', '错误', '对', '错']) {
        expect(engine.debugIsJudgementAnswer(a), isTrue, reason: a);
      }
    });

    test('「12分」「吊销驾驶证」不算判断题答案', () {
      for (final a in ['12分', '6分', '吊销机动车驾驶证', '150米以外']) {
        expect(engine.debugIsJudgementAnswer(a), isFalse, reason: a);
      }
    });

    test('带字母前缀的仍能识别', () {
      expect(engine.debugIsJudgementAnswer('A. 正确'), isTrue);
      expect(engine.debugIsJudgementAnswer('B．错误'), isTrue);
    });
  });
}

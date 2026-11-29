// 题库问题筛查（P1）测试。2026-11-29。
//
// 重点不是「能跑」，而是**判定要和真实数据对得上**：
// 服务端题库 3616 条里，需要题图 1027 条、真有图 6 条、
// 答案冲突 42 组。这里的断言用的都是线上真实形态的样本。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_item_issues.dart';

QuizBankItem _item(
  String id, {
  required String q,
  List<String> options = const ['正确', '错误'],
  String answer = '错误',
  String? image,
}) =>
    QuizBankItem(
      id: id,
      question: q,
      type: options.length == 2 && options.contains('正确')
          ? QuizQuestionType.trueFalse
          : QuizQuestionType.singleChoice,
      options: options,
      correctAnswer: answer,
      imageUrl: image,
    );

void main() {
  group('题干是否「必须有图才能答」', () {
    test('线上真实需要图的题干形态全部命中', () {
      const need = [
        '这个标志是何含义？',
        '如图所示，图中箭头所指的仪表是什么？',
        '如图所示，红圈内指示灯亮，提示右侧车门未关闭。',
        '这一组交通警察手势是什么信号？',
        '驾驶电动汽车，图中指示灯亮起表示（ ）。',
        '这是什么交通标志？',
        '这个标志的含义是指示此处设有室内停车场。',
        '如下图所示的标志表示什么？',
      ];
      for (final q in need) {
        expect(quizStemNeedsImage(q), isTrue, reason: '应判为需要图：$q');
      }
    });

    test('纯文字题不得被误判（误判会让用户以为题目坏了）', () {
      const plain = [
        '机动车驾驶人因服兵役、出国（境）等原因无法在规定时间内办理驾驶证审验时，可以向发证机关申请延期办理。',
        '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。',
        '驾驶机动车不得在交叉路口、铁路道口、急弯路停车。',
        '在驾驶技能准考证明有效期内，科目二和科目三预约次数不得超过5次。',
        '发生无人员伤亡的、财产轻微损失的交通事故后，以下做法正确的是什么？',
      ];
      for (final q in plain) {
        expect(quizStemNeedsImage(q), isFalse, reason: '不该判为需要图：$q');
      }
    });

    test('空题干不崩', () {
      expect(quizStemNeedsImage(''), isFalse);
      expect(quizStemNeedsImage('   '), isFalse);
    });
  });

  group('缺题图判定', () {
    test('需要图但没图 → 标记 missingImage', () {
      final items = [_item('a', q: '这个标志是何含义？')];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'], contains(QuizItemIssue.missingImage));
    });

    test('需要图且有图 → 不标记', () {
      final items = [
        _item('a', q: '这个标志是何含义？', image: '/api/quiz/images/x.jpg'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'] ?? const <QuizItemIssue>{},
          isNot(contains(QuizItemIssue.missingImage)));
    });

    test('纯文字题没图 → 不标记（没图是正常的）', () {
      final items = [
        _item('a', q: '夜间会车应在150米内改近光灯。'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'] ?? const <QuizItemIssue>{}, isEmpty);
    });
  });

  group('答案冲突判定（线上 42 组的真实形态）', () {
    test('同题干同选项、答案相反、无图 → 两条都标 answerConflict', () {
      final items = [
        _item('a', q: '这个标志是何含义？',
            options: const ['前方路口不能右转', '前方路口不能直行', '前方是十字路口', '前方路口不能左转'],
            answer: '前方路口不能左转'),
        _item('b', q: '这个标志是何含义？',
            options: const ['前方路口不能右转', '前方路口不能直行', '前方是十字路口', '前方路口不能左转'],
            answer: '前方路口不能直行'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'], contains(QuizItemIssue.answerConflict));
      expect(issues['b'], contains(QuizItemIssue.answerConflict));
    });

    test('有题图证据 → 不算冲突（靠图能区分，是正常数据）', () {
      final items = [
        _item('a', q: '这个标志是何含义？',
            options: const ['左侧通行', '右侧通行'], answer: '左侧通行',
            image: '/api/quiz/images/1.jpg'),
        _item('b', q: '这个标志是何含义？',
            options: const ['左侧通行', '右侧通行'], answer: '右侧通行',
            image: '/api/quiz/images/2.jpg'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'] ?? const <QuizItemIssue>{},
          isNot(contains(QuizItemIssue.answerConflict)));
      expect(issues['b'] ?? const <QuizItemIssue>{},
          isNot(contains(QuizItemIssue.answerConflict)));
    });

    test('答案相同的重复题不算冲突（只是重复，去重能处理）', () {
      final items = [
        _item('a', q: '这个标志是何含义？', answer: '错误'),
        _item('b', q: '这个标志是何含义？', answer: '错误'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'] ?? const <QuizItemIssue>{},
          isNot(contains(QuizItemIssue.answerConflict)));
    });

    test('题干不同、答案相反 → 不冲突', () {
      final items = [
        _item('a', q: '这个标志是何含义？', answer: '正确'),
        _item('b', q: '那个标志是何含义？', answer: '错误'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'] ?? const <QuizItemIssue>{},
          isNot(contains(QuizItemIssue.answerConflict)));
    });
  });

  group('答案问题判定', () {
    test('答案越界 → outOfRange', () {
      final items = [
        _item('a', q: '纯文字题不变', answer: '选项里没有这句话'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'], contains(QuizItemIssue.outOfRange));
    });

    test('字母答案不算越界（能投影成选项）', () {
      final items = [
        _item('a', q: '纯文字题不变', answer: 'A'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'] ?? const <QuizItemIssue>{},
          isNot(contains(QuizItemIssue.outOfRange)),
          reason: '字母 A 能投影成「正确」，与展示层口径一致');
    });

    test('空答案 → emptyAnswer', () {
      final items = [_item('a', q: '纯文字题不变', answer: '')];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'], contains(QuizItemIssue.emptyAnswer));
    });
  });

  group('一条题可同时命中多个问题', () {
    test('需要图 + 没图 + 答案越界 → 同时标两个', () {
      final items = [
        _item('a', q: '这个标志是何含义？', answer: '不在选项里'),
      ];
      final issues = analyzeQuizIssues(items);
      expect(issues['a'], contains(QuizItemIssue.missingImage));
      expect(issues['a'], contains(QuizItemIssue.outOfRange));
    });
  });

  group('线上真实分布的规模校验', () {
    test('1000 条需图题里没图的应全部被标出来', () {
      final items = <QuizBankItem>[
        for (var i = 0; i < 1000; i++)
          _item('n$i', q: '这个标志是何含义？'),
        for (var i = 0; i < 6; i++)
          _item('y$i', q: '这个标志是何含义？',
              image: '/api/quiz/images/$i.jpg'),
      ];
      final issues = analyzeQuizIssues(items);
      final missing = issues.entries
          .where((e) => e.value.contains(QuizItemIssue.missingImage))
          .length;
      expect(missing, 1000, reason: '1000 条无图全部标出，6 条有图不标');
    });
  });
}

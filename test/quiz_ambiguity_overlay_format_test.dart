import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';

void main() {
  test('歧义题图候选绝不以答案前缀展示首项', () {
    const result = QuizResult(
      question: '这个标志是何含义？',
      answers: [
        QuizAnswer(
          text: '答案：十字交叉路口',
          correctAnswer: '十字交叉路口',
          confidence: 0.70,
          imageMatchHint: '题图匹配不足：请确认框选的是完整题图\n候选答案：十字交叉路口 / T形交叉路口',
        ),
        QuizAnswer(
          text: '答案：T形交叉路口',
          correctAnswer: 'T形交叉路口',
          confidence: 0.65,
        ),
      ],
    );

    final text = QuizPluginEntry.ambiguousCandidatesForOverlay(result);

    // ⚠️ 2026-12-02 抬头文案改为区分成因（用户反馈「ai做的题咋也有候选」）。
    // 这个用例的核心意图不变：**候选绝不带「答案：」前缀**、不泄露引擎诊断文案。
    // 低置信度与题库多答案必须分开讲，所以默认（题库多答案）抬头写"题库"。
    expect(
      text,
      '题库中该题有多个互斥答案，请核对题图\n候选 1：十字交叉路口\n候选 2：T形交叉路口',
    );
    expect(text, isNot(contains('答案：')));
    expect(text, isNot(contains('题图匹配不足')));
  });
}

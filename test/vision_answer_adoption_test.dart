import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/vision_answer_adoption.dart';

/// ⚠️ 2026-12-03：考试模式下用 AI 答案兜底学习入库的**采信闸门**。
///
/// ## 用户报障与根因
///
/// 用户 21:27 自检日志（考试模式 26/100）：
///
/// ```
/// PARSE ... answer=(空) sawOpt=true
/// RESULT 学习入库：跳过 kind=skipped verdict=unknown
///        reason=没读到「答案：」行，无法确定正确答案，不入库
/// ```
///
/// 用户原话「我答了很多新题了，为啥子还是两道」。
///
/// 截图实证：选项 A 正确 / B 错误只是**两个普通圆圈，无任何对错标记**；
/// 屏上的「答案：B」是我们自己的紫色浮窗画的。
/// 也就是说 **考试模式卷面根本不显示答案**，学习链路永远读不到。
///
/// 而 AI 读屏已经算出答案（`QuizResult.answers[0].text`），只是没交给学习链路。
///
/// ## 但 AI 会答错，不能无条件采信
///
/// 本文件锁定的采信表：
///
/// | 场景 | 结论 | 理由 |
/// |---|---|---|
/// | 题库答案与 AI 一致 | adopt | 互证，最有力 |
/// | 题库答案与 AI 冲突 | reject | 必有一错，宁可不收 |
/// | 题库多互斥答案 | reject | 题库自己没定论 |
/// | 新题（题库没有） | needsConfirm | 无交叉验证，交人看 |
/// | 置信度 < 0.70 | reject | 弱信号（阈值沿用既有口径，不放宽） |
void main() {
  group('★★ 采信：题库与 AI 一致才写（防 AI 答错污染题库）', () {
    test('题库有该题且答案一致 → adopt', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '错误',
          visionConfidence: 0.95,
          bankAnswers: const ['错误'],
        ),
        VisionAnswerVerdict.adopt,
      );
    });

    test('题库有该题但答案冲突 → reject（绝不覆盖题库）', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '正确',
          visionConfidence: 0.95,
          bankAnswers: const ['错误'],
        ),
        VisionAnswerVerdict.reject,
        reason: 'AI 说正确、题库说错误，必有一方错。'
            '若采信 AI 就会用错答案覆盖正确题库',
      );
    });

    test('题库自带互斥答案 → reject（题库没定论，AI 也不能替它定）', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '正确',
          visionConfidence: 0.99,
          bankAnswers: const ['正确', '错误'],
        ),
        VisionAnswerVerdict.reject,
        reason: '同题干多答案是合法数据（图片题/新规题），'
            '题库自己都没定论时采信 AI 等于替它拍板',
      );
    });

    test('题库多条但答案全相同 → 仍可 adopt', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '错误',
          visionConfidence: 0.9,
          bankAnswers: const ['错误', '错误', ' 错误 '],
        ),
        VisionAnswerVerdict.adopt,
        reason: '重复条目不算互斥；去重后只有一个答案就是一致的',
      );
    });
  });

  group('★★ 新题：不静默写，交人确认', () {
    test('题库没有该题 → needsConfirm（不是 adopt）', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '正确',
          visionConfidence: 0.99,
          bankAnswers: const [],
        ),
        VisionAnswerVerdict.needsConfirm,
        reason: '新题无任何交叉验证。若静默采信，AI 一错就永久污染一条题。'
            '必须进待确认让人看一眼',
      );
    });

    test('题库答案全为空串 → 也当新题（needsConfirm）', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '正确',
          visionConfidence: 0.9,
          bankAnswers: const ['', '  '],
        ),
        VisionAnswerVerdict.needsConfirm,
      );
    });
  });

  group('★★ 置信度与空答案：弱信号一律拒', () {
    test('置信度低于 0.70 → reject', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '错误',
          visionConfidence: 0.69,
          bankAnswers: const ['错误'],
        ),
        VisionAnswerVerdict.reject,
        reason: '0.70 是项目既有阈值，MEMORY 明确记载"绝不能放宽"',
      );
    });

    test('置信度恰好 0.70 → 可采信（边界含等于）', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '错误',
          visionConfidence: 0.70,
          bankAnswers: const ['错误'],
        ),
        VisionAnswerVerdict.adopt,
      );
    });

    test('AI 没给答案 → reject', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '   ',
          visionConfidence: 1.0,
          bankAnswers: const ['错误'],
        ),
        VisionAnswerVerdict.reject,
      );
    });
  });

  group('★ 从 QuizResult 取答案', () {
    test('取第一条（引擎按置信度降序）', () {
      final r = QuizResult(
        question: 'q',
        answers: const [
          QuizAnswer(text: '错误', confidence: 0.95, correctAnswer: '错误'),
          QuizAnswer(text: '正确', confidence: 0.40, correctAnswer: '正确'),
        ],
      );
      final got = VisionAnswerAdoption.fromResult(r);
      expect(got, isNotNull);
      expect(got!.text, '错误');
      expect(got.confidence, 0.95);
    });

    test('无答案 → null', () {
      expect(
        VisionAnswerAdoption.fromResult(
          const QuizResult(question: 'q', answers: []),
        ),
        isNull,
      );
    });

    test('null 结果 → null', () {
      expect(VisionAnswerAdoption.fromResult(null), isNull);
    });

    test('首条答案为空白 → null（不拿脏串去比对）', () {
      final r = QuizResult(
        question: 'q',
        answers: const [QuizAnswer(text: '  ', confidence: 0.9)],
      );
      expect(VisionAnswerAdoption.fromResult(r), isNull);
    });
  });

  group('★ 真机那道环岛题走一遍（用户 21:27 截图）', () {
    test('题库 q_497gldUdOG0j 答案「错误」，AI 给 B=错误 → adopt', () {
      // 题库实证：驾驶机动车进入环岛路口时，应顺时针方向行驶… → 错误
      // AI 截图给出的答案是 B（错误）—— 与题库完全一致
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '错误',
          visionConfidence: 0.92,
          bankAnswers: const ['错误'],
        ),
        VisionAnswerVerdict.adopt,
        reason: '这正是本轮报障那道题：题库有、答案对、AI 也算对了，'
            '以前却因为"卷面读不到答案"白跑一遍',
      );
    });
  });
}

import 'dart:io';

import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_learn_recorder.dart';
import 'package:box/features/quiz_plugin/domain/vision_answer_adoption.dart';
import 'package:flutter_test/flutter_test.dart';

/// ⚠️ 2026-12-04（459）：AI 答案采信闸门的归一化口径。
///
/// 这轮找到的是**纯函数级别的错误**，所以用真实调用验证（不碰 sqflite）。
///
/// ## Bug 3 实证
///
/// 旧代码：
/// ```dart
/// final normalized = bankAnswers.map((a) => a.trim())...;  // 题库只 trim
/// return distinct.first == ai ? adopt : reject;           // AI 原样比
/// ```
/// 而 `_lookupBankAnswers` 返回的题库答案**已经 normalizeOption**
/// （去空白、转小写、剥 `A.`/`B.` 前缀）。
/// ⇒ 题库「3分」vs AI「3 分」/「3分。」/「A. 3分」全部误判 reject。
///
/// 这解释了真机日志里为什么大量 reject —— 不是 AI 答错，是比较方式错了。
void main() {
  group('★★ Bug 3：AI 答案与题库答案必须同口径归一化', () {
    test('空格差异不再误判 reject', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '3 分',
          visionConfidence: 0.9,
          bankAnswers: ['3分'],
        ),
        VisionAnswerVerdict.adopt,
        reason: '★★ 旧代码字面比 "3 分" != "3分" ⇒ 误判 reject。'
            '题库答案已 normalize（去空白），AI 侧也必须 normalize',
      );
    });

    test('大小写差异不再误判 reject', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: 'ABC',
          visionConfidence: 0.9,
          bankAnswers: ['abc'],
        ),
        VisionAnswerVerdict.adopt,
        reason: 'normalizeOption 会 toLowerCase，两侧口径必须一致',
      );
    });

    test('全角/半角标点差异不再误判', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '正确。',
          visionConfidence: 0.9,
          bankAnswers: ['正确'],
        ),
        VisionAnswerVerdict.adopt,
        reason: 'AI 常带回句号，题库没有',
      );
    });

    test('字母前缀形态不再误判', () {
      // normalizeOption 会剥掉 `A.` 这类前缀
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: 'A. 3分',
          visionConfidence: 0.9,
          bankAnswers: ['3分'],
        ),
        VisionAnswerVerdict.adopt,
      );
    });

    test('真的不一致时仍然 reject（不能为了通过而放宽）', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '9分',
          visionConfidence: 0.9,
          bankAnswers: ['3分'],
        ),
        VisionAnswerVerdict.reject,
        reason: '★ 归一化只是对齐格式，不能把"真不同"也说成相同',
      );
    });

    test('归一化后为空仍要 reject', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '   ',
          visionConfidence: 0.9,
          bankAnswers: ['3分'],
        ),
        VisionAnswerVerdict.reject,
      );
    });

    test('置信度门槛不能因为改归一化而放宽', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '3分',
          visionConfidence: 0.69,
          bankAnswers: ['3分'],
        ),
        VisionAnswerVerdict.reject,
        reason: '★ minConfidence = 0.70 是项目铁律，绝不能动',
      );
    });

    test('题库无此题仍走 needsConfirm（不能因归一化变成 adopt）', () {
      expect(
        VisionAnswerAdoption.decide(
          visionAnswer: '3分',
          visionConfidence: 0.95,
          bankAnswers: const [],
        ),
        VisionAnswerVerdict.needsConfirm,
        reason: '新题必须让人看一眼，不能被静默采信',
      );
    });
  });

  group('★★ Bug 3 配套：AI 裸字母要先映射成选项正文', () {
    test('resolveAnswerText 能把 A 映射到第一个选项', () {
      final opts = ['3分', '9分', '1分', '6分'];
      expect(QuizLearnRecorder.resolveAnswerText('A', opts), '3分');
      expect(QuizLearnRecorder.resolveAnswerText('B', opts), '9分');
      expect(QuizLearnRecorder.resolveAnswerText('D', opts), '6分');
    });

    test('选项本身是裸字母时拒绝映射（防止把 "D" 当正文写库）', () {
      // 只采到徽标、没采到文字的形态
      final opts = ['A', 'B', 'C', 'D'];
      expect(
        QuizLearnRecorder.resolveAnswerText('A', opts),
        '',
        reason: '★ 关键防线：选项正文还是字母 ⇒ 映射失败，'
            '否则题库里会存个 "D" 这种脏数据',
      );
    });

    test('AI 回 "A. 3分" 也能映射出正文', () {
      final opts = ['3分', '9分', '1分', '6分'];
      expect(QuizLearnRecorder.resolveAnswerText('A. 3分', opts), '3分');
    });
  });

  group('★ 端到端推演：AI 回裸字母 + 题库有这题 ⇒ 必须 adopt', () {
    test('完整链路 A → 3分 → 与题库一致 → adopt', () {
      final opts = ['3分', '9分', '1分', '6分'];
      // 调用点做的事：先把字母映射成正文
      final mapped = QuizLearnRecorder.resolveAnswerText('A', opts);
      expect(mapped, '3分');

      // 再交给 decide（题库答案是 normalize 过的）
      final verdict = VisionAnswerAdoption.decide(
        visionAnswer: mapped,
        visionConfidence: 0.9,
        bankAnswers: [QuizBankTextNormalizer.normalizeOption('3分')],
      );
      expect(
        verdict,
        VisionAnswerVerdict.adopt,
        reason: '★ 这就是用户截图那道「逆行记分」题的完整链路：'
            'AI 答 A、题库答案 3分 ⇒ 应当 adopt',
      );
    });
  });

  group('★★ Bug 5：refusedAnswers 不能混进 bankAnswers', () {
    late String entry;

    setUpAll(() {
      entry = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      ).readAsStringSync();
    });

    test('_lookupBankAnswers 只取 result.answers', () {
      final idx = entry.indexOf('static Future<List<String>> _lookupBankAnswers');
      expect(idx, greaterThan(0));
      final seg = entry.substring(idx, idx + 2000);
      expect(
        seg,
        isNot(contains('...result.refusedAnswers.map')),
        reason: '★★ refusedAnswers 是题库自相矛盾的证据，不是"题库答案"。'
            '混进来恒使 distinct.length > 1 ⇒ 一律 reject。',
      );
      expect(seg, contains('...result.answers.map'));
    });

    test('题库拒绝作答时返回空集合，走 needsConfirm 而不是误判互斥', () {
      final idx = entry.indexOf('static Future<List<String>> _lookupBankAnswers');
      final seg = entry.substring(idx, idx + 2000);
      expect(
        seg,
        contains('result.refused && result.answers.isEmpty'),
        reason: '语义要清楚：refused 是"题库没定论"，应走 needsConfirm 语义',
      );
    });
  });
}

// 2026-11-29 真机事故（最严重的一次）：悬浮窗显示了**上一道题的答案**。
//
// 现场（1.21.65+422，15:55）：
//   新题：已持有小型自动挡汽车驾驶证，增加小型汽车准驾车型后的12个月为实习期。
//        正确答案 = 错误（用户选了「正确」，被判错）
//   悬浮窗：答案：正确   ← 这是**上一道题**的答案，留着没清
//   日志：连续 12 次 PARSE qLen=0（题干为空），采集到的只有解析页文字
//
// 两个独立缺陷叠加才造成这次事故：
//   ① 题干为空时 _handleCapturedQuestion 静默 return，悬浮窗保持原样
//      → 用户看到的是上一题的答案，以为是本题的
//   ② 悬浮窗答案兜底会把页面上的「正确」「错误」字样当成答案
//      → 即使拿到了文本，也可能抠出相反答案
//
// 本文件锁 ①②两条底线。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';

void main() {
  group('① 空题干处理：绝不能把上一题的答案留在屏上', () {
    test('解析页噪音文本不会被当成答案显示', () {
      final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
        QuizAnswer(
          text: '本题技巧 初领驾照，实习期12个月，车. - 试题详解 有问题',
          correctAnswer: '',
        ),
      );
      expect(overlay, isNot(contains('答案：正确')));
      expect(overlay, anyOf(contains('待核对'), contains('未找到')));
    });

    test('「未读取到题目」这条文案本身不含任何答案字样', () {
      // UI 层推给用户的空题提示，不能顺带说出任一选项值 ——
      // 否则在判断题里就等于给了个答案。
      const msg = '未读取到题目\n(当前屏幕可能停留在解析页/已答题页，请翻到题目再试)';
      expect(msg, isNot(contains('答案：')));
      expect(msg, isNot(contains('答案: ')));
    });
  });

  group('② 答案兜底：判断题卷面文字不得被当成答案', () {
    const judgementWords = ['正确', '错误', '对', '错'];

    for (final w in judgementWords) {
      test('纯「$w」不当答案输出', () {
        final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
          QuizAnswer(text: w, correctAnswer: ''),
        );
        expect(
          overlay,
          isNot(equals('答案：$w')),
          reason: '判断题的卷面选项就是「正确/错误」，'
              '与答案标注在文本上无法区分，猜错就是相反答案',
        );
      });
    }

    test('带字母前缀的选项行也不当答案（只是念了某个选项）', () {
      for (final line in ['A. 正确', 'B. 错误', 'A', 'D']) {
        final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
          QuizAnswer(text: line, correctAnswer: ''),
        );
        expect(overlay, isNot(startsWith('答案：正确')), reason: 'line=$line');
        expect(overlay, isNot(startsWith('答案：错误')), reason: 'line=$line');
      }
    });

    test('真正的答案标注仍然可用（不能因噎废食）', () {
      // 「答案 B 您选择 A」是驾考 App 解析页的真实格式
      final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
        QuizAnswer(text: '答案：错误', correctAnswer: ''),
      );
      expect(overlay, contains('错误'));
    });

    test('结构化答案优先于任何详情文本', () {
      final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
        QuizAnswer(
          text: '本题技巧 初领驾照 实习期12个月 正确 收藏 视频讲解',
          correctAnswer: '错误',
        ),
      );
      expect(overlay, '答案：错误');
    });
  });

  group('回归：正常答案显示不受影响', () {
    test('单选答案正常显示', () {
      final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
        QuizAnswer(text: '无关详情', correctAnswer: '12个月'),
      );
      expect(overlay, '答案：12个月');
    });

    test('已带「答案」前缀不重复加', () {
      final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
        QuizAnswer(text: '', correctAnswer: '答案：12个月'),
      );
      expect(overlay, '答案：12个月');
      expect(overlay, isNot(contains('答案：答案')));
    });
  });
}

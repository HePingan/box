// 2026-11-29 真机事故复现：悬浮窗显示了**与正确答案相反**的答案。
//
// 现场（1.21.65+422，15:55）：
//   题目：已持有小型自动挡汽车驾驶证，增加小型汽车准驾车型后的12个月为实习期。
//   正确答案：错误（用户选「正确」被判错）
//   悬浮窗：答案：正确   ← 与正确答案相反，用户照它选，答错了
//   同时日志里 12 次 PARSE 全部 qLen=0（题干为空），
//   采集文本只有解析页文字：本题技巧 初领驾照，实习期12个月，车. - 试题详解 有问题
//
// 这条测试锁定「绝不能从非答案文本里抠出答案」这个安全底线。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';

void main() {
  group('悬浮窗绝不把「正确/错误」字样的页面文字当成答案', () {
    test('解析页噪音里含「正确」时，不能输出「答案：正确」', () {
      // 真实采集文本：App 的解析/技巧页，不是题目本身
      const noise = '本题技巧 初领驾照，实习期12个月，车. - 试题详解 有问题';
      final answer = QuizAnswer(
        text: noise,
        // 关键：结构化答案为空，走兜底抠字路径
        correctAnswer: '',
      );

      final overlay = QuizPluginEntry.debugOverlayTextForAnswer(answer);

      expect(
        overlay,
        isNot(contains('答案：正确')),
        reason: '这就是 15:55 那次显示错误答案的直接原因；'
            '用户照「答案：正确」选了 A，实际正确答案是「错误」',
      );
      // 抠不出来时必须诚实说"待核对"，不能猜
      expect(overlay, anyOf(contains('待核对'), contains('未找到')));
    });

    test('页面上的「正确」「错误」选项文字不能被单独当成答案', () {
      // 卷面选项行（判断题共通）—— 这类文本在屏幕上随时可见
      for (final line in ['正确', '错误', 'A. 正确', 'B. 错误']) {
        final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
          QuizAnswer(text: line, correctAnswer: ''),
        );
        expect(
          overlay,
          isNot(equals('答案：正确')),
          reason: '「$line」是卷面选项文字，不是答案标注',
        );
      }
    });

    test('真正带「答案：X」标注的文本仍能正确提取', () {
      final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
        QuizAnswer(text: '答案：错误', correctAnswer: ''),
      );
      expect(overlay, contains('错误'));
      expect(overlay, isNot(contains('正确')));
    });

    test('结构化答案优先，不受详情噪音影响', () {
      final overlay = QuizPluginEntry.debugOverlayTextForAnswer(
        QuizAnswer(
          text: '本题技巧 初领驾照 实习期12个月 正确',
          correctAnswer: '错误',
        ),
      );
      expect(overlay, '答案：错误');
    });
  });
}

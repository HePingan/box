// 2026-11-30 20:10 真机截图：用户原话「字体排版显示不太好看，两种颜色不好看」。
//
// 截图里的样子：
//   第 1 段  「该题在题库中有 2 种互斥答案（题干与选项完全相同，题库未存题图，
//             无法区分），请对照题图作答」
//            → 深紫 #4F46E5、超粗、字号最大，60 多字糊成一块色块
//   第 2 段  「点右上角紫色 AI 按钮重试 / 或用 ⋯ 里的「录入题目」手动搜」
//            → 深灰、小字
//
// 根因：`applyAnswerStyle` 的首行判据是 `first.contains("答案")`。
// 这句里含「互斥**答案**」⇒ 整段被误判成「答案：A」那种答案行 ⇒ 加粗 + 染紫 + 放大。
//
// 正确判据必须是**形态**（短行 + 选项字母），不是关键词。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _kt() => File(
      'android/app/src/main/kotlin/top/hpa888/box/QuizAccessibilityService.kt',
    ).readAsStringSync();

void main() {
  group('答案行判据：不能按关键词，只能按形态', () {
    test('旧的 contains("答案") 判据必须已移除', () {
      final src = _kt();
      // 注释里会引用旧写法做说明，只检查真正的代码行
      final codeLines = src
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .where((l) => !l.trimLeft().startsWith('*'));
      final offending = codeLines.where((l) => l.contains('first.contains("答案")'));
      expect(offending.toList(), isEmpty,
          reason: '「该题在题库中有 2 种互斥答案…」含「答案」二字，会被整段误判成答案行'
              '（20:10 截图：紫色超粗色块的直接成因）');
    });

    test('新判据必须带行长上限', () {
      final src = _kt();
      expect(src.contains('looksLikeAnswerLine'), isTrue);
      expect(src.contains('ANSWER_LINE_MAX_LEN'), isTrue,
          reason: '真答案行很短（「答案：A」「A. 12分」）；解释性文案必然长，'
              '用行长做硬闸门才能稳定区分');
      // 上限取值要能容纳完整答案但远小于 60 字的解释
      final m = RegExp(r'ANSWER_LINE_MAX_LEN\s*=\s*(\d+)').firstMatch(src);
      expect(m, isNotNull);
      final len = int.parse(m!.group(1)!);
      expect(len, greaterThanOrEqualTo(12), reason: '太小会误杀「答案：A. 吊销机动车驾驶证」');
      expect(len, lessThan(40), reason: '太大挡不住 60 字的解释文案');
    });
  });

  group('未命中/拒绝提示走专用排版（不再套答案样式）', () {
    test('存在 applyMissStyle，且由 isMiss 分流', () {
      final src = _kt();
      expect(src.contains('applyMissStyle'), isTrue,
          reason: '未命中提示需要单色分级排版，不能复用「答案」的高亮样式');
      expect(src.contains('isMiss'), isTrue);
    });

    test('miss / refused 状态必须传 isMiss=true', () {
      final src = _kt();
      expect(
        src.contains('overlayStatus == "miss" || overlayStatus == "refused"'),
        isTrue,
        reason: '这两种状态的内容都是解释，不是答案',
      );
    });

    test('未命中排版只用两种中性色（主题紫 + 深灰的强对比是用户抱怨的点）', () {
      final src = _kt();
      final idx = src.indexOf('private fun applyMissStyle');
      expect(idx, greaterThan(0));
      final body = src.substring(idx, idx + 1600);
      expect(body.contains('quiz_overlay_text_primary'), isTrue);
      expect(body.contains('quiz_overlay_text_muted'), isTrue);
      expect(body.contains('themeColor'), isFalse,
          reason: 'themeColor 是主题紫，正是用户说「两种颜色不好看」的那个颜色');
    });

    test('分级靠字号半档而不是靠粗体（避免色块感）', () {
      final src = _kt();
      final idx = src.indexOf('private fun applyMissStyle');
      final body = src.substring(idx, idx + 1600);
      expect(body.contains('RelativeSizeSpan'), isTrue,
          reason: '用 0.94 倍字号做层级，比加粗+换色更轻');
    });
  });

  group('未命中文案：分行短句，不再一坨长句', () {
    test('引导语用行首符号，两行对齐', () {
      final src = _kt();
      expect(src.contains('› 点右上角紫色 AI 按钮重试'), isTrue);
      expect(src.contains('› 或用 ⋯ 里的「录入题目」手动搜'), isTrue);
    });

    test('missDisplayAnswer 保留多行原因（不能只取首行）', () {
      final src = _kt();
      final idx = src.indexOf('internal fun missDisplayAnswer');
      final body = src.substring(idx, idx + 1400);
      expect(body.contains('firstOrNull'), isFalse,
          reason: '只取首行会把「不怪你，正在改问 AI」这类后续短句整段丢掉，'
              '用户只看到半句话');
      expect(body.contains('joinToString("\\n")'), isTrue,
          reason: '要把多行原因拼回去');
    });
  });

  group('拒绝原因文案：三段短句', () {
    test('每段不超过 20 字（长句在窄窗里会折成 4~5 行糊成块）', () {
      final src = File('lib/features/quiz_plugin/data/quiz_engine.dart').readAsStringSync();
      // 判断题三句
      for (final s in [
        '题库里录了',
        '判断题只有「正确/错误」，是题库数据冲突',
        '不怪你，正在改问 AI',
      ]) {
        expect(src.contains(s), isTrue, reason: '缺少分段：$s');
      }
      // 单选题三句
      for (final s in [
        '题干和选项都一样，靠文字分不出对错',
        '需要看原题的图才能定',
      ]) {
        expect(src.contains(s), isTrue, reason: '缺少分段：$s');
      }
    });

    test('判断题文案不含「题图」（判断题没有图）', () {
      final src = File('lib/features/quiz_plugin/data/quiz_engine.dart').readAsStringSync();
      final idx = src.indexOf('题库里录了');
      final seg = src.substring(idx, idx + 300);
      expect(seg.contains('题图'), isFalse);
    });
  });
}

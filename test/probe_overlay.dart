import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';

void main() {
  test('搜题过程中的文案推送', () {
    // 12:07:55 真机：本地拒绝 → 推送解释文案，status=searching
    final text = '本地题库有这题，但存了 3 种互相矛盾的答案（题干与选项完全相同、题库没有题图，无法区分）。正在改问 AI 读屏，请稍候…';
    print('推送的正文: ${text.length} 字');
    print('status: searching');
    print('');
    // 原生 isSearchingNow -> aTv.text = ""  ⇒ 上面这段一个字都不会显示
    print('→ 原生 searching 分支无条件清空，实际显示: (空)');
    print('→ 用户这 7.3 秒看到的是: 题干 + 空白 + 空白');
  });

  test('阶段文案是否覆盖题库检索', () {
    for (final s in [0, 2, 5, 20, 50]) {
      print('${s}s → ${QuizPluginEntry.visionProgressText(Duration(seconds: s))}');
    }
  });
}

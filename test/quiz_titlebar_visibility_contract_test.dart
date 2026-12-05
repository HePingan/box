import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// ⚠️ 2026-12-02 真机 bug（用户截图，1.21.89+446）：
/// 「悬浮窗上面有一排按钮，只显示了两个，其他没有显示」
///
/// 实际只剩「未命中」胶囊 + AI，⋯ / 眼睛 / 录入 / 框选**全部消失**。
///
/// ## 根因是两个机制打架
///
/// ① `applyExamChrome` 把 `btn_more` 放进 `hideIds` → `suppressed`；
/// ② 窗宽只有 62% 屏宽（用户明确要求「别挡题」），5 个按钮需要 233dp，
///    而所有常见机型的 62% 窗宽只有 165~231dp → 放不下 →
///    `applyTitleBarCollapseIfNeeded` 走「收拢」分支：
///    region/entry → GONE，功能**全塞进 ⋯ 菜单**。
///
/// ①+② 合起来 = 低频功能既不在标题栏、也没有 ⋯ 入口 ⇒ 彻底失联。
///
/// ## 为什么用源码契约测试而不是 UI 测试
///
/// 这是 Android 原生布局行为，`flutter test` 跑不到 Kotlin 运行时。
/// 但这类"两个机制各自合理、合起来致命"的 bug 最适合用源码契约守住 ——
/// 一旦有人再把 btn_more 塞回 hideIds，这里立刻红。
void main() {
  late String service;

  setUpAll(() {
    final f = File(
      'android/app/src/main/kotlin/top/hpa888/box/QuizAccessibilityService.kt',
    );
    expect(f.existsSync(), isTrue, reason: '找不到 Kotlin 服务源文件');
    service = f.readAsStringSync();
  });

  group('★ ⋯ 菜单绝不能随考试模式一起隐藏', () {
    /// 提取 `applyExamChrome` 里 `val hideIds = intArrayOf(...)` 的**元素列表**。
    ///
    /// ⚠️ 不能简单 `indexOf(')')` 找结尾 —— hideIds 块里插了大量行注释，
    /// 注释文本里也含括号（如「（否则白带回归）」），会提前截断导致误判。
    /// 这里改用括号配平。
    List<String> hideIdsOf(String src) {
      final start = src.indexOf('private fun applyExamChrome');
      expect(start, greaterThan(0), reason: '找不到 applyExamChrome');
      final arrStart = src.indexOf('intArrayOf(', start);
      expect(arrStart, greaterThan(0), reason: '找不到 hideIds 的 intArrayOf(');
      var depth = 0;
      var i = arrStart + 'intArrayOf'.length;
      final begin = i + 1;
      var end = -1;
      for (; i < src.length; i++) {
        final c = src[i];
        if (c == '(') depth++;
        if (c == ')') {
          depth--;
          if (depth == 0) {
            end = i;
            break;
          }
        }
      }
      expect(end, greaterThan(begin), reason: 'intArrayOf( 括号未配平');
      final block = src.substring(begin, end);
      // 去掉行注释，只留代码
      final codeOnly = block
          .split('\n')
          .map((l) => l.replaceAll(RegExp(r'//.*$'), ''))
          .join('\n');
      return RegExp(r'R\.id\.([A-Za-z_][A-Za-z0-9_]*)')
          .allMatches(codeOnly)
          .map((m) => m.group(1)!)
          .toList();
    }

    test('btn_more 不在 examChrome 的 hideIds 里', () {
      final ids = hideIdsOf(service);
      expect(
        ids.contains('btn_more'),
        isFalse,
        reason: '⋯ 是窄窗下唯一的功能总入口，隐藏它 = 删掉所有低频功能入口。'
            '这与「收拢进 ⋯ 菜单」的策略直接冲突（实测用户看不到任何按钮）。',
      );
    });

    test('examChrome 仍保留真正的低频/教学辅助项隐藏', () {
      final ids = hideIdsOf(service);
      for (final id in ['btn_probe', 'btn_search', 'btn_collapse', 'btn_font']) {
        expect(ids.contains(id), isTrue,
            reason: '$id 仍应属于考试模式该收的噪音项');
      }
    });
  });

  group('收拢策略必须真的把功能放进 ⋯ 菜单', () {
    test('收拢分支隐藏 region/entry 且显式显示 more', () {
      final start = service.indexOf('private fun applyTitleBarCollapseIfNeeded');
      expect(start, greaterThan(0));
      final body = service.substring(start, start + 4000);

      // 收拢态：低频两键 GONE
      expect(body.contains('region?.visibility = View.GONE'), isTrue);
      expect(body.contains('entry?.visibility = View.GONE'), isTrue);
      // 但 ⋯ 必须显示（show() 会尊重 suppressed，故只有 hideIds 里没它才真显示）
      expect(body.contains('more?.visibility = show(R.id.btn_more)'), isTrue,
          reason: '收拢后功能入口只剩 ⋯，它必须被显式显示');
    });

    test('⋯ 菜单里确实有「识别区域」「录入题目」两项', () {
      // 否则收拢就是"把功能藏进一个空菜单"
      expect(service.contains('showMoreMenu'), isTrue);
      final idx = service.indexOf('private fun showMoreMenu');
      expect(idx, greaterThan(0), reason: '找不到 showMoreMenu');
      final body = service.substring(idx, idx + 3000);
      expect(
        body.contains('识别区域') || body.contains('框选'),
        isTrue,
        reason: '⋯ 菜单必须含「识别区域」，否则收拢后用户无法框选',
      );
      expect(
        body.contains('录入') || body.contains('一键'),
        isTrue,
        reason: '⋯ 菜单必须含「录入题目」，否则收拢后用户无法手动录入',
      );
    });
  });

  group('★ 标题栏宽度物理矛盾（记录事实，防有人"调宽窗口"了事）', () {
    test('5 键需求 233dp > 62% 窗宽的可用宽度 ⇒ 横滑是必经路径（方案 A 不收拢）', () {
      // 常见机型屏宽 dp：360 / 411 / 305
      // 62% 窗宽后减内边距（24dp）：
      const required = 233; // TITLE_BAR_REQUIRED_DP
      const padding = 24;
      for (final screenDp in [360.0, 411.0, 305.0]) {
        final usable = screenDp * 0.62 - padding;
        expect(usable, lessThan(required.toDouble()),
            reason: '屏宽 ${screenDp}dp 时可用 ${usable.toStringAsFixed(0)}dp '
                '仍不足 $required dp —— 所以 5 键常驻后必须靠横滑取用，'
                '放不下不是偶发，而是所有机型的常态。'
                '（注：实现已改为方案 A 绝不收拢，不再有收拢分支；'
                '此处仅锁宽度矛盾这个物理事实。）');
      }
    });

    test('三键 94dp 在任何机型都放得下（横滑兜底的前提）', () {
      const highFreq = 94; // TITLE_BAR_HIGH_FREQ_DP
      const padding = 24;
      for (final screenDp in [360.0, 411.0, 305.0]) {
        final usable = screenDp * 0.62 - padding;
        expect(usable, greaterThan(highFreq.toDouble()),
            reason: '屏宽 ${screenDp}dp 时可用 ${usable.toStringAsFixed(0)}dp '
                '必须能放下⋯+AI+眼睛 三键；方案 A 下这条用于证明'
                '「至少前三个核心键无需滑动即可点到」');
      }
    });
  });

  group('分段常量与实现保持一致', () {
    test('policy 里的 233 / 94 仍是当前口径', () {
      final policy = File(
        'android/app/src/main/kotlin/top/hpa888/box/OverlayGeometryPolicy.kt',
      ).readAsStringSync();
      expect(policy.contains('TITLE_BAR_REQUIRED_DP = 233'), isTrue);
      expect(policy.contains('TITLE_BAR_HIGH_FREQ_DP = 94'), isTrue);
    });
  });

  group('AI 过程长串文本不能溢出（布局契约）', () {
    test('tv_ai_process 必须允许任意位置断行', () {
      final xml = File('android/app/src/main/res/layout/quiz_overlay.xml')
          .readAsStringSync();
      final idx = xml.indexOf('@+id/tv_ai_process"');
      expect(idx, greaterThan(0));
      // 取该 TextView 标签到闭合
      final close = xml.indexOf('/>', idx);
      final tag = xml.substring(idx, close);

      expect(
        tag.contains('android:breakStrategy="simple"'),
        isTrue,
        reason: '默认 high_quality 会拒绝在「777KB -> 压缩至371KB」这类'
            '无空格数字/英文串中间断行，导致整行右伸被裁（用户看到的"溢出边框"）',
      );
      expect(tag.contains('android:hyphenationFrequency="none"'), isTrue);
    });

    test('XML 整体可解析（注释不能写在属性中间）', () {
      final xml = File('android/app/src/main/res/layout/quiz_overlay.xml')
          .readAsStringSync();
      // 属性中间夹 <!-- --> 会导致 aapt 编译失败
      final bad = RegExp(
        r'android:[a-zA-Z]+="[^"]*"\s*<!--',
      );
      expect(bad.hasMatch(xml), isFalse,
          reason: 'XML 注释不能出现在属性之间，否则资源编译直接失败');
    });
  });
}

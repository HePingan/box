// 2026-12-01 用户反馈（第二张设置页截图）：
//   「还是答题插件页面这里可以如何精简优化，UI和功能方面」
//
// 截图是「捕获与考试模式」区块。逐项数下来 6 项里 4 项是**技术参数**，
// 而且其中 3 项调错就直接坏掉搜题：
//
//   · 过滤无关文本  —— Kotlin `!filterNoise` 会跳过 QUIZ_KEYWORDS 闸门
//                     （QuizAccessibilityService:5315），关掉后「上一题/下一题/
//                      设置」等界面文字会被当题干送进检索
//   · 最大捕获行数  —— `take(config.maxCaptureLines)` 截断题干，
//                     调小必然丢题干尾部
//   · 调试捕获文本  —— 开了把原始文本塞进悬浮窗，正常答题时看着像出 bug
//   · 包名白名单    —— 普通用户不知道自己的驾考 App 包名
//
// 精简原则：**不是删功能，是把「技术参数」从首屏移到高级折叠**。
// 用户本人是技术型管理员，出问题时仍要能调，所以一项都不能丢。
//
// 另外两处 UI 问题：
//   ① 底部三个**等宽**按钮 框选识别/框选题图/保存 —— 两个一次性配置项
//      占掉 2/3 宽度，而「保存」每次都要点
//   ② 「外观与显示」里 宽滑块+高滑块+3预设+恢复 = 6 个控件做同一件事，
//      而悬浮窗右下角本来就有拖拽手柄
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _configPart =
    'lib/features/quiz_plugin/presentation/quiz_plugin_config_widgets.part.dart';

String _src() => File(_configPart).readAsStringSync();

/// 去掉注释行，只在真实代码里断言（注释里会引用旧实现做说明）。
String _code() => _src()
    .split('\n')
    .where((l) => !l.trimLeft().startsWith('//'))
    .join('\n');

void main() {
  group('① 技术参数必须收进「高级」折叠，但一项都不能丢', () {
    test('四个技术项全部仍然存在（可调，只是默认看不到）', () {
      final src = _src();
      for (final label in [
        '考试模式包名白名单',
        '过滤无关文本',
        '最大捕获行数',
        '调试：在悬浮窗显示捕获原文',
      ]) {
        expect(src.contains(label), isTrue,
            reason: '$label 被删掉了 —— 精简是折叠，不是移除；'
                '出问题时用户还得能调');
      }
    });

    test('存在「高级（一般不用改）」折叠区', () {
      final src = _src();
      expect(src.contains('高级（一般不用改）'), isTrue,
          reason: '技术参数需要有个明确的归属，否则又会散回首屏');
    });

    test('「过滤无关文本」的说明必须点出关闭的后果', () {
      final src = _src();
      final idx = src.indexOf("title: const Text('过滤无关文本')");
      expect(idx, greaterThan(0));
      final block = src.substring(idx, idx + 500);
      expect(
        block.contains('噪声') || block.contains('当题目') || block.contains('别关'),
        isTrue,
        reason: '关掉它会把界面文字当题干 —— 原文案只说"调试时可临时关闭"，'
            '没说关掉会坏。这是"调错了不知道为什么"的典型',
      );
    });

    test('「最大捕获行数」的说明必须点出会截断题干', () {
      final src = _src();
      final idx = src.indexOf("title: const Text('最大捕获行数')");
      expect(idx, greaterThan(0));
      final block = src.substring(idx, (idx + 600).clamp(0, src.length));
      expect(block.contains('截断') || block.contains('题干'), isTrue,
          reason: 'Kotlin 侧 take(n) 直接截断，调小丢题干尾部');
    });

    test('「调试」项的标题要明说它会污染正常显示', () {
      final src = _src();
      expect(
        src.contains('调试：在悬浮窗显示捕获原文') ||
            src.contains('看着像出错'),
        isTrue,
        reason: '原来叫「调试捕获文本」，用户不知道开了会怎样',
      );
    });
  });

  group('② 首屏只留普通用户真正会碰的项', () {
    test('「离开 App 自动进考试模式」与「考试窗大小」仍在首屏', () {
      final src = _src();
      expect(src.contains('离开 App 自动进考试模式'), isTrue);
      expect(src.contains('考试窗大小'), isTrue);
      expect(src.contains('SegmentedButton<String>'), isTrue,
          reason: '小/标准/大 是用户能理解的选项，保留在首屏');
    });

    test('包名白名单必须在高级区（不在自动考试模式开关下面）', () {
      final src = _src();
      final advIdx = src.indexOf('高级（一般不用改）');
      final wlIdx = src.indexOf('考试模式包名白名单');
      final autoIdx = src.indexOf('离开 App 自动进考试模式');
      expect(advIdx, greaterThan(0));
      expect(wlIdx, greaterThan(advIdx),
          reason: '白名单应出现在高级折叠内，而不是紧跟在开关下面撑高首屏');
      expect(autoIdx, lessThan(advIdx));
    });

    test('首屏不再有动辄 40+ 字的长说明堆在开关下面', () {
      final src = _src();
      final idx = src.indexOf("title: const Text('离开 App 自动进考试模式')");
      final block = src.substring(idx, idx + 400);
      // 取 subtitle 里的中文串长度做粗判
      final m = RegExp(r"subtitle: const Text\(\s*'([^']+)'").firstMatch(block);
      if (m != null) {
        final len = m.group(1)!.length;
        // ignore: avoid_print
        print('[②] 自动考试模式 subtitle 长度 = $len 字');
        expect(len, lessThanOrEqualTo(40),
            reason: '原文案 39 字且带"改完点保存立即生效"这种废话，'
                '把开关挤得很高');
      }
    });
  });

  group('③ 底部按钮：保存是主操作，不能被两个一次性配置项挤掉', () {
    test('保存按钮独占一行（width: double.infinity）', () {
      final code = _code();
      final saveIdx = code.indexOf("child: Text(_saving ? '保存中...' : '保存')");
      expect(saveIdx, greaterThan(0));
      // 往上找最近的 SizedBox(width: double.infinity)
      final before = code.substring((saveIdx - 800).clamp(0, saveIdx), saveIdx);
      expect(before.contains('double.infinity'), isTrue,
          reason: '保存是每次都要点的主操作，不该和两个配置按钮三等分');
    });

    test('两个框选降为 OutlinedButton（次要视觉层级）', () {
      final src = _src();
      expect(src.contains('框选题目区域'), isTrue);
      expect(src.contains('框选题图'), isTrue);
      // 它们不应再是 FilledButton：检查两个 label 之前最近的那个按钮类型
      for (final label in ['框选题目区域', '框选题图']) {
        final i = src.indexOf("label: const Text('$label')");
        expect(i, greaterThan(0), reason: '找不到 $label');
        final before = src.substring(0, i);
        final lastOutlined = before.lastIndexOf('OutlinedButton');
        final lastFilled = before.lastIndexOf('FilledButton');
        expect(lastOutlined, greaterThan(lastFilled),
            reason: '$label 应是 OutlinedButton（一次性配置），'
                '不该用主色实心按钮抢视线');
      }
    });

    test('三个按钮的功能都还在（框选题目 / 框选题图 / 保存）', () {
      final src = _src();
      expect(src.contains('openRegionSelector'), isTrue);
      expect(src.contains('openImageRegionSelector'), isTrue);
      expect(src.contains('QuizPluginEntry.saveConfig'), isTrue);
    });
  });

  group('④ 悬浮窗尺寸：靠拖拽为主，精确滑块进高级', () {
    test('预设按钮仍在首屏，且标签更短', () {
      final src = _src();
      expect(src.contains("_overlayPresetButton('紧凑'"), isTrue);
      expect(src.contains("_overlayPresetButton('标准'"), isTrue);
      expect(src.contains("_overlayPresetButton('大窗'"), isTrue);
      expect(src.contains("label: const Text('恢复推荐')"), isTrue);
    });

    test('宽/高滑块被移进折叠（本轮与主题色合并为「精细调整」）', () {
      final src = _src();
      // 2026-12-01 第二轮：原「精确尺寸（一般不用改）」与主题色色圈合并，
      // 改名为「精细调整（一般不用改）」——语义更准（不只尺寸）。
      final advIdx = src.indexOf('精细调整（一般不用改）');
      final wIdx = src.indexOf("label: '宽度'");
      final hIdx = src.indexOf("label: '高度'");
      expect(advIdx, greaterThan(0), reason: '需要一个承载精细项的折叠区');
      expect(wIdx, greaterThan(advIdx), reason: '宽度滑块应在折叠内');
      expect(hIdx, greaterThan(advIdx), reason: '高度滑块应在折叠内');
    });

    test('要告诉用户「拖拽优先于这两个数值」', () {
      final src = _src();
      expect(src.contains('拖拽'), isTrue);
      expect(
        src.contains('以拖出来的为准') || src.contains('覆盖'),
        isTrue,
        reason: '否则用户在这里调完数值发现没生效（因为拖过的尺寸优先级更高）'
            '—— 这正是 2026-12-01 悬浮窗那轮的同类坑',
      );
    });
  });

  group('⑤ 显示模式：三种都要留（都有真实实现）', () {
    test('无障碍/通知/手动 三个选项都在', () {
      final src = _src();
      for (final label in ['无障碍悬浮', '通知', '手动']) {
        expect(src.contains(label), isTrue, reason: '$label 缺失');
      }
    });

    test('原生确实按 displayMode 分发（不是死配置）', () {
      final kt = File(
        'android/app/src/main/kotlin/top/hpa888/box/QuizOverlayManager.kt',
      ).readAsStringSync();
      expect(kt.contains('when (displayMode)'), isTrue,
          reason: '三种模式在 QuizOverlayManager 里都有分支，'
              '不能因为"看着像遗留"就删掉');
      expect(kt.contains('"notification"'), isTrue);
      expect(kt.contains('"manual"'), isTrue);
    });

    test('提示文案要短（原无障碍那条 80+ 字）', () {
      final src = _src();
      final idx = src.indexOf('String _displayModeHint');
      expect(idx, greaterThan(0));
      final block = src.substring(idx, (idx + 600).clamp(0, src.length));
      final matches = RegExp(r"'([^']{20,})'").allMatches(block);
      for (final m in matches) {
        final text = m.group(1)!;
        final len = text.length;
        // ignore: avoid_print
        print('[⑤] 文案长度 $len: ${text.substring(0, 20)}…');
        expect(len, lessThanOrEqualTo(60),
            reason: '设置页的说明文字超过 60 字就没人读了');
      }
    });
  });
}

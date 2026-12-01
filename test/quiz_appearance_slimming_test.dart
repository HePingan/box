// 2026-12-01 用户第三张截图：「这里功能和UI能精简吗？」
// 截图是「外观与显示」区块。
//
// 查出来的**真 bug**（不是精简，是错）：
//
// 悬浮窗上长按标题栏可以循环换色（`cycleThemeColor`），它会写原生
// `quiz_plugin_prefs` 的 KEY_THEME_COLOR（**颜色值**）。而设置页读的是
// Flutter 配置里的 `themeColorIndex`（**索引**）—— 两套存储互不知情：
//
//   ① 长按换色 → 悬浮窗变绿 → 进设置页看，勾的还是原来的颜色
//   ② 在设置页点一下「保存」→ 用旧 index 覆盖 → 颜色跳回去
//
// 用户会以为「换色不生效 / 保存会把设置还原」。
//
// 精简方面：
//   · 主题色 5 个色圈 → 长按标题栏已能换色（更自然的操作），色圈收进高级
//   · 宽/高滑块已在上一轮收进「精确尺寸」，本轮与色圈合并为「精细调整」
//   · 拖拽过的尺寸会让三个预设 Chip **全都不亮** → 补「当前：自定义 W×Hdp」
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _part =
    'lib/features/quiz_plugin/presentation/quiz_plugin_config_widgets.part.dart';
const _kt =
    'android/app/src/main/kotlin/top/hpa888/box/QuizAccessibilityService.kt';

String _partSrc() => File(_part).readAsStringSync();
String _ktSrc() => File(_kt).readAsStringSync();

void main() {
  group('① 主题色双存储同步（真 bug）', () {
    test('cycleThemeColor 必须回写 Flutter 配置的 themeColorIndex', () {
      final kt = _ktSrc();
      final idx = kt.indexOf('private fun cycleThemeColor');
      expect(idx, greaterThan(0));
      final body = kt.substring(idx, (idx + 1200).clamp(0, kt.length));
      expect(body.contains('syncThemeIndexToFlutterConfig'), isTrue,
          reason: '不回写的话：长按换色后设置页看不到变化，'
              '而且一点保存就把颜色覆盖回旧值');
    });

    test('回写只替换 themeColorIndex，不整段重写配置', () {
      final kt = _ktSrc();
      final idx = kt.indexOf('private fun syncThemeIndexToFlutterConfig');
      expect(idx, greaterThan(0));
      final body = kt.substring(idx, (idx + 1400).clamp(0, kt.length));
      // 必须用 replaceFirst 精确替换
      expect(body.contains('replaceFirst'), isTrue,
          reason: '整段重写会丢掉 Dart 侧还没落盘的其他配置项');
      expect(body.contains('themeColorIndex'), isTrue);
      // 不能出现整体覆盖式写入（把整个 json 换成新对象）
      expect(body.contains('JSONObject'), isFalse,
          reason: '用 JSONObject 重建会丢字段顺序之外的东西，'
              '且这套配置用的是正则读取，格式必须保持稳定');
    });

    test('回写失败不能影响当前视觉（要有 try/catch）', () {
      final kt = _ktSrc();
      final idx = kt.indexOf('private fun syncThemeIndexToFlutterConfig');
      final body = kt.substring(idx, (idx + 1400).clamp(0, kt.length));
      expect(body.contains('try'), isTrue);
      expect(body.contains('catch'), isTrue);
    });

    test('两个常量（prefs 名 / config key）都在用，不是硬编码', () {
      final kt = _ktSrc();
      final idx = kt.indexOf('private fun syncThemeIndexToFlutterConfig');
      final body = kt.substring(idx, (idx + 1400).clamp(0, kt.length));
      expect(body.contains('CONFIG_PREFS_NAME'), isTrue);
      expect(body.contains('CONFIG_KEY'), isTrue);
    });
  });

  group('② 主题色色圈收进高级，但功能保留', () {
    test('色圈仍在（可精确选色），只是位置移进折叠', () {
      final src = _partSrc();
      expect(src.contains('QuizConfig.themeColors'), isTrue);
      expect(src.contains('themeColorIndex: i'), isTrue,
          reason: '色圈是"精确指定"的入口，不能删');
    });

    test('色圈出现在「精细调整」折叠之内', () {
      final src = _partSrc();
      final advIdx = src.indexOf('精细调整（一般不用改）');
      final swatchIdx = src.indexOf("Text('主题色'");
      expect(advIdx, greaterThan(0), reason: '需要一个折叠承载精细项');
      expect(swatchIdx, greaterThan(advIdx),
          reason: '色圈应在折叠内，不再平铺在首屏');
    });

    test('要告诉用户长按标题栏也能换色', () {
      final src = _partSrc();
      expect(src.contains('长按标题栏'), isTrue,
          reason: '不告诉的话用户不知道有更快的路径，'
              '而这条路径正是把色圈移出首屏的理由');
    });

    test('显示模式与透明度仍在首屏（高频、单值）', () {
      final src = _partSrc();
      expect(src.contains('无障碍悬浮'), isTrue);
      expect(src.contains('overlayOpacity'), isTrue);
      final advIdx = src.indexOf('精细调整（一般不用改）');
      // 透明度滑块在折叠之前
      final opIdx = src.indexOf('_cfg.overlayOpacity');
      expect(opIdx, lessThan(advIdx),
          reason: '透明度是"一眼能感知"的调节，留在首屏更自然');
    });
  });

  group('③ 拖拽过的尺寸要能解释"预设全不亮"', () {
    test('存在 _sizeIsCustom 判定', () {
      final src = _partSrc();
      expect(src.contains('_sizeIsCustom'), isTrue);
    });

    test('它覆盖三个预设的精确值', () {
      final src = _partSrc();
      final idx = src.indexOf('bool get _sizeIsCustom');
      final body = src.substring(idx, (idx + 700).clamp(0, src.length));
      for (final v in ['280', '230', '320', '300', '400', '380']) {
        expect(body.contains(v), isTrue, reason: '预设值 $v 应参与比较');
      }
    });

    test('自定义尺寸时要显示实际数值（让"没亮"有解释）', () {
      final src = _partSrc();
      expect(src.contains('当前：自定义'), isTrue);
      final idx = src.indexOf('当前：自定义');
      final block = src.substring(idx, (idx + 300).clamp(0, src.length));
      expect(block.contains('overlayWidth'), isTrue);
      expect(block.contains('overlayHeight'), isTrue);
    });

    test('预设按钮本身仍写回 setOverlaySize（功能不变）', () {
      final src = _partSrc();
      final idx = src.indexOf('Widget _overlayPresetButton');
      final body = src.substring(idx, (idx + 600).clamp(0, src.length));
      expect(body.contains('QuizPluginEntry.setOverlaySize'), isTrue);
    });
  });

  group('④ 精简后首屏不应再有"同义重复"的控件组', () {
    test('宽度/高度滑块只有一处定义在 UI 里', () {
      final src = _partSrc();
      final w = RegExp(r"label: '宽度'").allMatches(src).length;
      final h = RegExp(r"label: '高度'").allMatches(src).length;
      expect(w, 1, reason: '宽度滑块应只出现一次');
      expect(h, 1, reason: '高度滑块应只出现一次');
    });

    test('尺寸预设 Chip 只有三个（不带已删的重复项）', () {
      final src = _partSrc();
      expect(RegExp(r"_overlayPresetButton\('").allMatches(src).length, 3);
    });

    test('折叠区标题要能自解释（带"一般不用改"）', () {
      final src = _partSrc();
      expect(src.contains('一般不用改'), isTrue,
          reason: '折叠标题若只写"精细调整"，用户不知道要不要点开');
      final cnt = RegExp(r'一般不用改').allMatches(src).length;
      expect(cnt, greaterThanOrEqualTo(2),
          reason: '至少「捕获」「外观」两个区块都有技术折叠，'
              '口径应一致');
    });
  });
}

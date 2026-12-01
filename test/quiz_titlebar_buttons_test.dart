// 2026-12-01 用户问：「悬浮窗上面的一排功能按钮看一下有啥问题不？」
//
// 查出来的四个问题（都能从代码/布局里量出来）：
//
// ① 收拢判定用的是**整屏宽度**，不是窗口宽度
//
//    原：val availPx = (dm.widthPixels - pad).toInt()
//
//    窗口宽曾是 94% 屏宽，差 6% 看不出来。现在默认收到 62% 屏宽、
//    用户还能用手柄拉到任意大小 ⇒ `fullFits` 恒为 true（348dp ≥ 220dp）
//    ⇒ 收拢逻辑**永不触发**，而真实标题栏只有 ~211dp，末尾按钮被
//    HorizontalScrollView 裁掉 = 用户眼里「按钮显示不全 / 点不到」。
//
// ② TITLE_BAR_REQUIRED_DP 少算了左侧常驻区
//
//    原 220dp 只算右侧按钮区（且把已不存在的「题库 26dp」算进去了），
//    漏掉左侧「相似度胶囊 44 + 拖动死区 20」= 64dp。按 layout 真值重算 = 233dp。
//
// ③ TITLE_BAR_HIGH_FREQ_DP 差 2dp（92 → 94，⋯31+AI34+眼睛29），
//    会让**收拢态**也贴边裁切。
//
// ④ 触控目标全部远低于 48dp：⋯26 / AI30 / 框选30 / 眼睛26 / 录入26。
//    手指点不准，用户会以为按钮坏了。标题栏只有 36dp 高、窗又收窄，
//    没有物理空间做大视觉尺寸 ⇒ 用 TouchDelegate 只扩热区、不动观感。
//    且 `View.setTouchDelegate` 是单值，5 个按钮必须用「并集 + 就近分派」
//    一个 delegate，逐个 set 会互相覆盖（只有最后一个生效）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _service =
    'android/app/src/main/kotlin/top/hpa888/box/QuizAccessibilityService.kt';
const _policy =
    'android/app/src/main/kotlin/top/hpa888/box/OverlayGeometryPolicy.kt';
const _layout = 'android/app/src/main/res/layout/quiz_overlay.xml';

String _read(String p) => File(p).readAsStringSync();

/// 去掉注释行，只在**真实代码**里断言（注释里会引用旧实现做说明）。
String _codeOnly(String src) => src
    .split('\n')
    .where((l) => !l.trimLeft().startsWith('//'))
    .where((l) => !l.trimLeft().startsWith('*'))
    .join('\n');

void main() {
  group('① 收拢判定必须用窗口真实宽度，不能用屏宽', () {
    test('availPx 不得由 dm.widthPixels 直接算出', () {
      final code = _codeOnly(_read(_service));
      expect(
        RegExp(r'availPx\s*=\s*\(?\s*dm\.widthPixels').hasMatch(code),
        isFalse,
        reason: '用整屏宽算的话 fullFits 恒为 true（348dp ≥ 220dp），'
            '收拢永不触发，而真实标题栏只有 0.62×屏宽 ≈ 211dp → 末尾按钮被裁',
      );
    });

    test('必须存在 titleBarUsableWidthPx 且优先取 title_bar 实测宽', () {
      final src = _read(_service);
      expect(src.contains('fun titleBarUsableWidthPx'), isTrue);
      final idx = src.indexOf('fun titleBarUsableWidthPx');
      final body = src.substring(idx, idx + 1600);
      expect(body.contains('R.id.title_bar'), isTrue,
          reason: '已布局时 title_bar.width 最准，应作为首选');
      expect(body.contains('overlayParams'), isTrue,
          reason: '未布局时应回退到窗口 LayoutParams');
    });

    test('CollapseIfNeeded 实际调用的是新口径', () {
      final src = _read(_service);
      final idx = src.indexOf('private fun applyTitleBarCollapseIfNeeded');
      expect(idx, greaterThan(0));
      final body = src.substring(idx, idx + 1500);
      expect(body.contains('titleBarUsableWidthPx(view)'), isTrue);
    });
  });

  group('②③ 宽度常量必须与 layout 真值一致', () {
    test('TITLE_BAR_REQUIRED_DP = 233（含左侧胶囊 44 + 拖动死区 20）', () {
      final src = _read(_policy);
      final m = RegExp(r'TITLE_BAR_REQUIRED_DP\s*=\s*(\d+)').firstMatch(src);
      expect(m, isNotNull);
      final v = int.parse(m!.group(1)!);
      // ignore: avoid_print
      print('[②] TITLE_BAR_REQUIRED_DP=$v');
      expect(v, greaterThanOrEqualTo(233),
          reason: '原 220 漏算左侧「胶囊 44 + 拖动死区 20」= 64dp，'
              '按 layout 真值应为 233（含尾部 Space 12）');
    });

    test('TITLE_BAR_HIGH_FREQ_DP ≥ 94（⋯31 + AI34 + 眼睛29）', () {
      final src = _read(_policy);
      final m = RegExp(r'TITLE_BAR_HIGH_FREQ_DP\s*=\s*(\d+)').firstMatch(src);
      expect(m, isNotNull);
      final v = int.parse(m!.group(1)!);
      // ignore: avoid_print
      print('[③] TITLE_BAR_HIGH_FREQ_DP=$v');
      expect(v, greaterThanOrEqualTo(94),
          reason: '92 比实测 94 少 2dp，收拢态也会贴边裁切');
    });

    test('常量单调：全平铺需求 > 收拢需求', () {
      final src = _read(_policy);
      final full = int.parse(
        RegExp(r'TITLE_BAR_REQUIRED_DP\s*=\s*(\d+)').firstMatch(src)!.group(1)!,
      );
      final high = int.parse(
        RegExp(r'TITLE_BAR_HIGH_FREQ_DP\s*=\s*(\d+)').firstMatch(src)!.group(1)!,
      );
      expect(full, greaterThan(high));
    });
  });

  group('④ 触控热区必须扩大（视觉尺寸不动）', () {
    test('存在 applyTitleBarTouchDelegates 且绑定在创建路径', () {
      final src = _read(_service);
      expect(src.contains('fun applyTitleBarTouchDelegates'), isTrue);
      // 创建窗口时调用
      expect(src.contains('applyTitleBarTouchDelegates(view)'), isTrue);
    });

    test('必须用「并集 + 就近分派」的单 delegate，不能逐个 set', () {
      final src = _read(_service);
      expect(src.contains('MultiTargetTouchDelegate'), isTrue,
          reason: 'View.setTouchDelegate 是单值，5 个按钮逐个 set 会互相覆盖，'
              '最后只有 1 个按钮热区变大');
      expect(
        RegExp(r'class MultiTargetTouchDelegate[\s\S]{0,1500}?union').hasMatch(src) ||
            src.contains('union.union(r)'),
        isTrue,
        reason: '应把所有按钮的扩大后可点区域并成一个 rect',
      );
    });

    test('delegate 命中后要按「中心最近」分派，且做了坐标平移', () {
      final src = _read(_service);
      final idx = src.indexOf('class MultiTargetTouchDelegate');
      final body = src.substring(idx, idx + 2000);
      expect(body.contains('bestDist'), isTrue);
      expect(body.contains('offsetLocation'), isTrue,
          reason: '分派前必须把触点坐标平移到目标视图坐标系，'
              '否则按钮收到的是父容器坐标，点不动');
    });

    test('垂直扩到父容器全高（36dp 标题栏），水平各扩 4dp', () {
      final src = _read(_service);
      final idx = src.indexOf('fun applyTitleBarTouchDelegates');
      final body = src.substring(idx, idx + 1600);
      expect(body.contains('parentRect.top'), isTrue);
      expect(body.contains('parentRect.bottom'), isTrue);
      expect(body.contains('4 * d'), isTrue);
    });
  });

  group('布局契约：按钮与常量必须对得上', () {
    test('每个按钮都在 title_actions_row 里（delegate 靠它定位）', () {
      final xml = _read(_layout);
      for (final id in [
        'btn_more',
        'btn_ai_vision',
        'btn_region_entry',
        'btn_hide_overlay',
        'btn_quiz_entry',
      ]) {
        expect(xml.contains('@+id/$id'), isTrue, reason: '缺 $id');
      }
      expect(xml.contains('@+id/title_actions_row'), isTrue);
    });

    test('title_bar 高 36dp（delegate 垂直扩展上限）', () {
      final xml = _read(_layout);
      final idx = xml.indexOf('@+id/title_bar');
      final block = xml.substring(idx, idx + 400);
      expect(block.contains('android:layout_height="36dp"'), isTrue);
    });

    test('每个按钮都有 contentDescription（TalkBack 可读）', () {
      final xml = _read(_layout);
      for (final id in [
        'btn_more',
        'btn_region_entry',
        'btn_hide_overlay',
        'btn_quiz_entry',
        'btn_ai_vision',
      ]) {
        final i = xml.indexOf('@+id/$id');
        expect(i, greaterThan(0));
        final block = xml.substring(i, (i + 1200).clamp(0, xml.length));
        expect(block.contains('contentDescription'), isTrue,
            reason: '$id 缺少 contentDescription，无障碍用户不知道这是什么');
      }
    });
  });
}

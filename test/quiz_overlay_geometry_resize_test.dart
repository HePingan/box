// 2026-12-01 真机：用户截图 + 原话
//
//   「悬浮窗太大了，会遮挡题目，考试模式的悬浮窗有时不会生效，
//     改为悬浮窗可以手动拖拽进行放大缩小，优化悬浮窗显示」
//
// 截图实证：悬浮窗**占满整屏宽度**，盖住选项 C/D；悬浮窗上**看不到任何
// 缩放提示**（用户不知道可以拉）。
//
// 三处根因：
//
// ① 默认尺寸太大：DEFAULT_WIDTH_RATIO = 0.80、DEFAULT_MIN_HEIGHT_RATIO_OF_SCREEN
//    = 0.42。在 2800px 屏上高度下限 = 1176px ≈ 336dp，比答案正文实际需要的
//    大一倍以上 —— 纯粹在挡题。
//
// ② 改了默认值对老用户**完全不生效**：prefs 里的旧尺寸属于 Reason.SAVED，
//    优先级高于 Reason.DEFAULT。必须升 COMPACT_SIZE_SCHEMA 强制清一次。
//    （2026-09 那五连报「改了没变化」就是这个原因。）
//
// ③ 考试模式有时不生效：recheckForegroundForAutoExam 里
//    `if (pkg == lastForegroundPkg) return false` —— **只在包名变化时重算**。
//    驾考 App 的「练习→考试」是同一个包内的页面切换，包名不变 ⇒ 永远不重算。
//
// ④ 考试窗缩放不保存：ACTION_UP 里 `if (!examMode)`，考试模式下拉完就丢，
//    下一题又要重拉 —— 用户会认为「缩放手柄没用」。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _servicePath =
    'android/app/src/main/kotlin/top/hpa888/box/QuizAccessibilityService.kt';
const _policyPath =
    'android/app/src/main/kotlin/top/hpa888/box/OverlayGeometryPolicy.kt';
const _layoutPath = 'android/app/src/main/res/layout/quiz_overlay.xml';

String _read(String p) => File(p).readAsStringSync();

void main() {
  group('A · 默认尺寸必须收小（不再遮挡选项）', () {
    test('默认宽度比例 ≤ 0.70（截图里占满整屏是 0.80 口径）', () {
      final src = _read(_policyPath);
      final m = RegExp(r'DEFAULT_WIDTH_RATIO\s*=\s*([0-9.]+)f').firstMatch(src);
      expect(m, isNotNull, reason: '必须存在 DEFAULT_WIDTH_RATIO');
      final ratio = double.parse(m!.group(1)!);
      // ignore: avoid_print
      print('[A] DEFAULT_WIDTH_RATIO=$ratio');
      expect(ratio, lessThanOrEqualTo(0.70),
          reason: '0.80 在真机截图里就是「占满整屏、盖住选项 C/D」；'
              '收到 0.62 才能既放下答案又露出选项');
      expect(ratio, greaterThanOrEqualTo(0.50),
          reason: '太小会让「答案：让右方道路车辆先行」这类长答案折行过多');
    });

    test('高度下限比例 ≤ 0.30（0.42 在 2800px 屏上 = 1176px，纯挡题）', () {
      final src = _read(_policyPath);
      final m = RegExp(
        r'DEFAULT_MIN_HEIGHT_RATIO_OF_SCREEN\s*=\s*([0-9.]+)f',
      ).firstMatch(src);
      expect(m, isNotNull);
      final ratio = double.parse(m!.group(1)!);
      // ignore: avoid_print
      print('[A] DEFAULT_MIN_HEIGHT_RATIO_OF_SCREEN=$ratio');
      expect(ratio, lessThanOrEqualTo(0.30));
    });

    test('高度/宽度系数 ≤ 0.60（原来 0.9 接近方形，答案卡片不需要）', () {
      final src = _read(_policyPath);
      final m = RegExp(
        r'DEFAULT_HEIGHT_RATIO_OF_WIDTH\s*=\s*([0-9.]+)f',
      ).firstMatch(src);
      expect(m, isNotNull);
      expect(double.parse(m!.group(1)!), lessThanOrEqualTo(0.60));
    });
  });

  group('B · 新默认必须对老用户生效（schema 升级）', () {
    test('COMPACT_SIZE_SCHEMA ≥ 9（低于 9 的老用户尺寸会被清除一次）', () {
      final src = _read(_policyPath);
      final m = RegExp(r'COMPACT_SIZE_SCHEMA\s*=\s*(\d+)').firstMatch(src);
      expect(m, isNotNull);
      final schema = int.parse(m!.group(1)!);
      // ignore: avoid_print
      print('[B] COMPACT_SIZE_SCHEMA=$schema');
      expect(schema, greaterThanOrEqualTo(9),
          reason: '若不升 schema，prefs 里的旧尺寸走 Reason.SAVED，'
              '优先级高于新 DEFAULT —— 改小默认值对老用户等于没改。'
              '这正是 2026-09 那五连报「改了没变化」的机制。');
    });
  });

  group('C · 考试模式判定不能只看包名变化', () {
    test('recheckForegroundForAutoExam 不得用「包名相同就 return」短路', () {
      final src = _read(_servicePath);
      final idx = src.indexOf('private fun recheckForegroundForAutoExam');
      expect(idx, greaterThan(0));
      final body = src.substring(idx, idx + 3000);
      final codeLines = body
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .where((l) => !l.trimLeft().startsWith('*'))
          .join('\n');
      expect(
        RegExp(r'if\s*\(\s*pkg\s*==\s*lastForegroundPkg\s*\)\s*return\s+false')
            .hasMatch(codeLines),
        isFalse,
        reason: '「练习→考试」是同一个包内的页面切换，包名不变。'
            '只按包名变化重算 ⇒ 驾考 App 内永远进不去考试模式（用户报'
            '「有时不会生效」正是这个）。',
      );
      expect(codeLines.contains('wantExam'), isTrue,
          reason: '判据应改为「当前该不该在考试态」而不是「包名变没变」');
    });

    test('进/出考试态两条方向都要能被触发', () {
      final src = _read(_servicePath);
      final idx = src.indexOf('private fun recheckForegroundForAutoExam');
      final body = src.substring(idx, idx + 3000);
      expect(body.contains('!examMode && wantExam'), isTrue,
          reason: '应当能「进入」考试态');
      expect(body.contains('examMode && !wantExam'), isTrue,
          reason: '应当能「退出」考试态（开关关掉时及时退出）');
    });
  });

  group('D · 缩放手柄必须可见且好用', () {
    test('布局里存在 resize_handle，且触控区 ≥ 44dp', () {
      final xml = _read(_layoutPath);
      expect(xml.contains('@+id/resize_handle'), isTrue);
      final idx = xml.indexOf('@+id/resize_handle');
      final block = xml.substring(idx, idx + 900);
      final wMatch = RegExp(r'android:layout_width="(\d+)dp"').firstMatch(block);
      expect(wMatch, isNotNull);
      final dp = int.parse(wMatch!.group(1)!);
      // ignore: avoid_print
      print('[D] resize_handle 宽度=${dp}dp');
      expect(dp, greaterThanOrEqualTo(44),
          reason: '36dp 贴在深色窗体右下角时几乎看不见，用户以为那是装饰；'
              '44dp + 圆形底色才抓得住');
      expect(block.contains('bottom|end'), isTrue,
          reason: '手柄应在右下角（方向直觉：往右下拉 = 放大）');
    });

    test('手柄在展开态可见、折叠/隐藏圆点态隐藏', () {
      final src = _read(_servicePath);
      // 展开分支
      expect(
        src.contains(RegExp(r'resizeHandle\?\.visibility\s*=\s*View\.VISIBLE')),
        isTrue,
      );
      expect(
        src.contains(RegExp(r'resizeHandle\?\.visibility\s*=\s*View\.GONE')),
        isTrue,
      );
    });
  });

  group('E · 考试窗缩放要记住', () {
    test('ACTION_UP 里考试模式也要保存尺寸（原来只有 !examMode 才存）', () {
      final src = _read(_servicePath);
      final idx = src.indexOf('private fun resizeHandleTouch');
      expect(idx, greaterThan(0));
      final body = src.substring(idx, idx + 2600);
      final codeLines = body
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .where((l) => !l.trimLeft().startsWith('*'))
          .join('\n');
      expect(codeLines.contains('saveExamSize'), isTrue,
          reason: '考试模式下拉完不保存 ⇒ 下一题又要重拉 ⇒ 用户认为手柄没用');
    });

    test('考试窗尺寸有独立持久化键，且读取优先于三档预设', () {
      final src = _read(_servicePath);
      expect(src.contains('KEY_EXAM_SIZE'), isTrue);
      final idx = src.indexOf('private fun examOverlayDimensions');
      final body = src.substring(idx, idx + 1200);
      expect(body.contains('loadExamSize'), isTrue,
          reason: '用户手拉过的尺寸必须优先于三档预设，否则每进一次考试就被覆盖');
      expect(body.contains('examSize('), isTrue,
          reason: '没有手拉记录时才回落到三档预设');
    });
  });
}

// 2026-12-01 用户截图 + 自检日志：
//
//   图上是「机动车所有人自收到机动车号牌之日起多少日后，临时行驶车号牌作废」，
//   悬浮窗却显示「港湾式停靠站」（红色圆圈内标线）。完全不同的另一道题。
//
// 日志按时间线还原得很清楚：
//
//   20:38:05  PARSE qLen=39 opts=4 q="机动车所有人…临时行驶车号牌作废…"
//   20:38:05  MATCH HIT ans=三日                        ← 正确答案已上屏
//   20:38:08  PARSE qLen=13 opts=4 q="红色圆圈内标线含义是什么？"
//   20:38:08  MATCH HIT ans=港湾式停靠站                 ← 把答案顶掉了
//
// 关键推理：屏幕上的题干是 39 字，不可能是 13 字。所以 13 字那道题
// **不在屏幕上** —— 是 ViewPager/RecyclerView 预加载的相邻题页被读了进来。
//
// 采集端三道防线全部漏了：
//   ① `isVisibleToUser` —— 对预加载的相邻页仍返回 true
//   ② `screenRegion == null` 时 `isNodeInsideSelectedRegion` 直接 return true
//      （用户没框选过区域，等于完全不过滤）
//   ③ `bounds.isEmpty` 直接 return true
//
// 所以在采集端补 isNodeOnRealScreen()。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _kt =
    'android/app/src/main/kotlin/top/hpa888/box/QuizAccessibilityService.kt';

String _src() => File(_kt).readAsStringSync();

/// 取某个函数体（按大括号配对，最多取 4000 字符）
String _fn(String name, {int max = 4000}) {
  final src = _src();
  final idx = src.indexOf(name);
  expect(idx, greaterThan(0), reason: '找不到 $name');
  return src.substring(idx, (idx + max).clamp(0, src.length));
}

void main() {
  group('① 屏幕外节点必须被剔除（本次根因）', () {
    test('存在 isNodeOnRealScreen', () {
      expect(_src().contains('private fun isNodeOnRealScreen'), isTrue,
          reason: '没有这道防线，相邻题页会一直被读进来，'
              '表现为「悬浮窗答案和题目对不上」');
    });

    test('判据是节点中心点是否落在屏幕内', () {
      final body = _fn('private fun isNodeOnRealScreen');
      expect(body.contains('centerX()'), isTrue);
      expect(body.contains('centerY()'), isTrue);
      expect(body.contains('lastScreenW'), isTrue);
      expect(body.contains('lastScreenH'), isTrue,
          reason: '预加载页中心通常 x>=屏宽 或 y>=屏高');
    });

    test('屏幕尺寸未初始化时必须放行（不能误杀）', () {
      final body = _fn('private fun isNodeOnRealScreen');
      expect(
        body.contains('lastScreenW <= 0 || lastScreenH <= 0'),
        isTrue,
        reason: '采集入口还没设尺寸就调用时，一律拒绝会导致整题漏读',
      );
    });

    test('空边界必须放行 —— 拒绝会误伤正常节点', () {
      final body = _fn('private fun isNodeOnRealScreen');
      expect(body.contains('if (bounds.isEmpty) return true'), isTrue,
          reason: 'Flutter/Compose 容器可能报空 bounds；'
              '一律拒绝会让屏幕上的真题被筛掉（漏读比误读更糟）');
    });

    test('不能出现「可见面积占比」这类激进阈值', () {
      final body = _fn('private fun isNodeOnRealScreen');
      expect(body.contains('ratio'), isFalse,
          reason: '我第一版写了 <15% 可见面积就拒绝，'
              '但首版节点、翻页动画中间态都可能面积很小，会误杀');
    });
  });

  group('② 校验必须真的接进采集链路', () {
    test('collectText 里调用了 isNodeOnRealScreen', () {
      final body = _fn('private fun collectText(');
      expect(body.contains('isNodeOnRealScreen(bounds)'), isTrue,
          reason: '只定义不调用等于没修');
    });

    test('它必须在 region 判定**之前**执行', () {
      final src = _src();
      final callIdx = src.indexOf('if (!isNodeOnRealScreen(bounds)) return');
      final regionIdx = src.indexOf('isNodeInsideSelectedRegion(bounds)');
      expect(callIdx, greaterThan(0));
      expect(regionIdx, greaterThan(0));
      expect(callIdx, lessThan(regionIdx),
          reason: 'isNodeInsideSelectedRegion 在 region==null 时直接 return true，'
              '如果先走它，屏幕外过滤就永远轮不到');
    });

    test('extractAndSend 采集前刷新屏幕尺寸', () {
      final body = _fn('private fun extractAndSend');
      expect(body.contains('lastScreenW'), isTrue);
      expect(body.contains('lastScreenH'), isTrue);
      expect(body.contains('displayMetrics'), isTrue);
    });

    test('刷新尺寸必须在 collectText 调用之前', () {
      final body = _fn('private fun extractAndSend');
      final setIdx = body.indexOf('lastScreenW');
      final collectIdx = body.indexOf('collectText(root, candidates, 0)');
      expect(setIdx, greaterThan(0));
      expect(collectIdx, greaterThan(0));
      expect(setIdx, lessThan(collectIdx),
          reason: '先采集再设尺寸，第一轮就白过滤了');
    });
  });

  group('③ 现有的两道防线不能被删（预防回归）', () {
    test('isVisibleToUser 仍在', () {
      final body = _fn('private fun collectText(');
      expect(body.contains('isVisibleToUser'), isTrue);
    });

    test('region 判定仍在（用户框选过区域时优先按区域过滤）', () {
      final body = _fn('private fun collectText(');
      expect(body.contains('isNodeInsideSelectedRegion'), isTrue);
      expect(body.contains('isNodeInsideRegion'), isTrue);
    });

    test('region 为 null 时的既有语义不变', () {
      final body = _fn('private fun isNodeInsideSelectedRegion');
      expect(body.contains('screenRegion ?: return true'), isTrue,
          reason: '没框选区域时按整屏处理是原有设计，'
              '屏外过滤由 isNodeOnRealScreen 负责，别改这里');
    });
  });

  group('④ 日志时间线自校验（把根因固化成可读断言）', () {
    test('39 字题干与 13 字题干不可能同屏 —— 证明是跨页污染', () {
      // 这组数字直接来自用户 20:38 的自检日志
      const realQ = '机动车所有人自收到机动车号牌之日起多少日后，临时行驶车号牌作废，不得继续使用？';
      const ghostQ = '红色圆圈内标线含义是什么？';
      expect(realQ.length, 39, reason: '与日志 qLen=39 对齐');
      expect(ghostQ.length, 13, reason: '与日志 qLen=13 对齐');
      expect(realQ.contains(ghostQ), isFalse);
      expect(ghostQ.contains('临时行驶车号牌'), isFalse,
          reason: '两者是完全不同的题，只可能来自不同页面');
    });

    test('答案「港湾式停靠站」只属于 13 字那道题', () {
      const ghostAnswer = '港湾式停靠站';
      const realStemOptions = ['五日', '三日', '一日', '二日'];
      expect(realStemOptions.contains(ghostAnswer), isFalse,
          reason: '临时号牌题的选项是时间词，不可能出现「港湾式停靠站」');
    });
  });
}

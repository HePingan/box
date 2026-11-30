// 2026-11-30 二次事故（1.21.76+433，19:33 真机仍循环）的根因回归。
//
// 日志证据（同一秒内）：
//   19:33:22 THROTTLE recordTerminalFailure ... cooldownS=20
//   19:33:22 MATCH candidates scored cand=53 passed=3 bestQ=72
//   19:33:22 MATCH 拒绝：并列最高分 + 选项集相同 + 答案互斥
//   19:33:22 THROTTLE recordTerminalFailure ... cooldownS=20     ← 又记一次
//   ...同一秒重复 3~5 次
//
// 两个根因：
//
// A) 冷却被自己清掉：`searchWithProbeText`（原生试捕/自动继续搜）转调
//    `manualSearch`，method 同样是 'manualSearch'；上一版把 method 名字当
//    「手动」判据并 clearTerminalFailure() ⇒ 每拍都清冷却 ⇒ 冷却写了也白写。
//
// B) 原生去重失效：同一题在同一屏上会给出两种等价 payload
//      rawLines=3  opts=2 sawOpt=false type=true_false
//      rawLines=11 opts=3 sawOpt=true  type=single_choice
//    只比 `payload == lastQuestion` 恒不相等 ⇒ 900ms 去重形同虚设。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_search_policy.dart';

const _stem = '驾驶小型载客汽车载人超过核定人数百分之五十以上未达到百分之百的，一次记3分。';

void main() {
  group('A · 冷却不能被「长得像手动」的自动路径清掉', () {
    late QuizSearchPolicy policy;
    late DateTime now;

    setUp(() {
      policy = QuizSearchPolicy();
      now = DateTime(2026, 11, 30, 19, 33);
      policy.clock = () => now;
    });

    test('模拟 19:33 那 5 拍：冷却只记一次，其余 4 拍必须被拦', () {
      var ran = 0;
      var blocked = 0;
      for (var tick = 0; tick < 5; tick++) {
        // 每拍都是自动触发（userInitiated=false）
        if (policy.inTerminalCooldown(stem: _stem, options: const ['正确', '错误'])) {
          blocked++;
        } else {
          ran++;
          policy.recordTerminalFailure(stem: _stem, options: const []);
        }
        now = now.add(const Duration(milliseconds: 300)); // 日志里同秒连发
      }
      // ignore: avoid_print
      print('[A] 5 拍：跑了 $ran 轮，拦下 $blocked 轮');
      expect(ran, 1, reason: '第一拍跑，之后全部应被冷却拦下');
      expect(blocked, 4);
    });

    test('换页后同一题（题干一样、选项形态不同）仍算同题', () {
      policy.recordTerminalFailure(stem: _stem, options: const []);
      // 形态A：options=['正确','错误']；形态B：options 解析出 3 项（含噪声）
      expect(
        policy.inTerminalCooldown(stem: _stem, options: const ['正确', '错误']),
        isTrue,
      );
      expect(
        policy.inTerminalCooldown(stem: _stem, options: const ['正确', '错误', '本题技巧']),
        isTrue,
        reason: '登记时未带选项 ⇒ 只按题干匹配，选项形态差异不该放行',
      );
    });
  });

  group('B · 原生去重必须按题干指纹而不是整串 payload', () {
    String readKt() {
      final f = File(
        'android/app/src/main/kotlin/top/hpa888/box/QuizAccessibilityService.kt',
      );
      expect(f.existsSync(), isTrue, reason: '工作目录应为仓库根');
      return f.readAsStringSync();
    }

    test('必须用 lastSentStemKey 做去重（不能只比 payload == lastQuestion）', () {
      final kt = readKt();
      expect(kt.contains('lastSentStemKey'),
          isTrue,
          reason: '同题多种 payload 形态下，整串比较恒不相等 ⇒ 去重失效');
      expect(
        kt.contains('if (stemKey == lastSentStemKey && now - lastQuestionSentAt < 1500L) return'),
        isTrue,
        reason: '去重窗口至少 1.5s，900ms 挡不住同秒连发',
      );
      // 旧写法必须已移除
      expect(
        kt.contains('if (payload == lastQuestion && now - lastQuestionSentAt < 900L) return'),
        isFalse,
        reason: '旧的整串比较 + 900ms 窗口是本次循环的直接成因',
      );
    });

    test('stemKey 取首行并去空白（换行差异不该被当成新题）', () {
      final kt = readKt();
      expect(kt.contains('lastSentStemKey = stemKey'), isTrue,
          reason: '投递后必须更新指纹，否则同题会被永久放行');
    });
  });

  group('C · forceRedraw 不得绕过终结态冷却', () {
    test('冷却检查必须在 forceRedraw 判定之外（源码契约）', () {
      final f = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      );
      final src = f.readAsStringSync();
      // 冷却检查块应出现在 _shouldSkipDuplicateSearch 调用之前
      final cooldownIdx = src.indexOf('跳过：同题仍在终结态冷却窗口内');
      final skipCallIdx = src.indexOf('if (!forceRedraw && _shouldSkipDuplicateSearch(');
      expect(cooldownIdx, greaterThan(0));
      expect(skipCallIdx, greaterThan(0));
      expect(cooldownIdx, lessThan(skipCallIdx),
          reason: '终结态冷却必须先于 forceRedraw 豁免判定 —— 否则回滑重绘会反复触发'
              '必然失败的全量检索（19:33 日志里每拍一次的 score=40/拒绝/记终结态三连）');
    });
  });
}

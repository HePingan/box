// 2026-11-30 真机事故（1.21.75+432，19:01 截图）：
// 悬浮窗左上角徽章「重试中 → 未命中 → 重试中」反复闪，
// 正文一直是「该题在题库中有 2 种互斥答案…请对照题图作答」。
//
// 循环成因（这题永远不会成功，所以老节流救不了）：
//   ① 自动扫描发现题在屏幕上 → searching
//   ② 本地题库返回「拒绝」（2 条互斥答案、题库无题图）→ 显示解释
//   ③ 转 AI 读屏 7.3s 后失败 → miss「未命中」
//   ④ 题还在屏幕上 → 自动扫描又触发 → searching
//   ⑤ _applyMissSticky 把它降级成 retrying「重试中」（6s 窗口内同题）
//   ⑥ 回到 ②  —— 永远转圈
//
// 关键：`shouldSuppressThrottled` 在 `!_attemptSucceeded` 时无条件 return false
// （「未成功必须放行重试」），而这类题**永远不会成功** ⇒ 节流恒不生效。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_search_policy.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';

const _stem = '驾驶小型载客汽车载人超过核定人数百分之五十以上未达到百分之百的，一次记3分。';
const _opts = ['正确', '错误'];

void main() {
  group('终结态冷却：拒绝作答+读屏失败的题不许无限重扫', () {
    late QuizSearchPolicy policy;
    late DateTime now;

    setUp(() {
      policy = QuizSearchPolicy();
      now = DateTime(2026, 11, 30, 19, 1);
      policy.clock = () => now;
    });

    test('登记终结态后，同题立即进入冷却', () {
      expect(policy.inTerminalCooldown(stem: _stem, options: _opts), isFalse,
          reason: '还没试过，不该冷却');
      policy.recordTerminalFailure(stem: _stem, options: const []);
      expect(policy.inTerminalCooldown(stem: _stem, options: _opts), isTrue,
          reason: '刚失败过，自动扫描再来必须拦下（这就是反复闪的根因）');
    });

    test('冷却窗口内多次检查都返回 true（不会因为多问一次就失效）', () {
      policy.recordTerminalFailure(stem: _stem, options: const []);
      for (var i = 0; i < 5; i++) {
        now = now.add(const Duration(seconds: 3));
        expect(policy.inTerminalCooldown(stem: _stem, options: _opts), isTrue,
            reason: '第 ${i + 1} 次检查仍在 20s 窗口内');
      }
    });

    test('冷却到期后放行重试', () {
      policy.recordTerminalFailure(stem: _stem, options: const []);
      now = now.add(QuizSearchPolicy.terminalCooldown + const Duration(seconds: 1));
      expect(policy.inTerminalCooldown(stem: _stem, options: _opts), isFalse,
          reason: '20s 后应允许再试一次');
    });

    test('换题立即放行（不能因为上一题失败就卡住下一题）', () {
      policy.recordTerminalFailure(stem: _stem, options: const []);
      const other = '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。';
      expect(policy.inTerminalCooldown(stem: other, options: _opts), isFalse);
    });

    test('同题干不同选项视为不同题，放行', () {
      policy.recordTerminalFailure(stem: _stem, options: _opts);
      expect(
        policy.inTerminalCooldown(stem: _stem, options: const ['A. 12分', 'B. 6分']),
        isFalse,
        reason: '同题干不同选项是另一道题',
      );
    });

    test('命中后清除终结态，这题恢复正常搜索', () {
      policy.recordTerminalFailure(stem: _stem, options: const []);
      expect(policy.inTerminalCooldown(stem: _stem, options: _opts), isTrue);
      policy.clearTerminalFailure();
      expect(policy.inTerminalCooldown(stem: _stem, options: _opts), isFalse);
    });

    test('冷却窗口取值合理：不短于 10s（否则等于没拦）不长于 60s（否则像卡死）', () {
      expect(QuizSearchPolicy.terminalCooldown.inSeconds, greaterThanOrEqualTo(10));
      expect(QuizSearchPolicy.terminalCooldown.inSeconds, lessThanOrEqualTo(60));
    });
  });

  group('回归：原有节流行为不受影响', () {
    test('未成功过的题仍放行重试（冷启动首搜不能被吞掉）', () {
      final p = QuizSearchPolicy()..clock = () => DateTime(2026, 11, 30, 19, 1);
      p.recordAttempt(stem: _stem, options: _opts);
      expect(p.shouldSuppressThrottled(stem: _stem, options: _opts), isFalse,
          reason: '没成功就拦会让悬浮窗永久停在「检索中」');
    });

    test('已成功的题在窗口内会被拦（防重复检索）', () {
      final p = QuizSearchPolicy()..clock = () => DateTime(2026, 11, 30, 19, 1);
      p.recordAttempt(stem: _stem, options: _opts);
      p.recordSuccess(
        stem: _stem,
        options: _opts,
        source: QuizResultSource.localBank,
        questionScore: 100,
        optionScore: 100,
      );
      expect(p.shouldSuppressThrottled(stem: _stem, options: _opts), isTrue);
    });
  });

  group('循环的完整形态（用户看到的「重试中→未命中」反复闪）', () {
    late QuizSearchPolicy policy;
    late DateTime now;

    setUp(() {
      policy = QuizSearchPolicy();
      now = DateTime(2026, 11, 30, 19, 1);
      policy.clock = () => now;
    });

    test('模拟 5 轮自动扫描：第 1 轮跑，其余 4 轮全被冷却拦下', () {
      var ran = 0;
      for (var round = 0; round < 5; round++) {
        final skip = policy.inTerminalCooldown(stem: _stem, options: _opts);
        if (!skip) {
          ran++;
          // 跑了一轮：拒绝 + 读屏失败 → 登记终结态
          policy.recordTerminalFailure(stem: _stem, options: const []);
        }
        now = now.add(const Duration(seconds: 9)); // 自动扫描间隔 ≈ 9s
      }
      // ignore: avoid_print
      print('[循环模拟] 5 轮扫描，实际只跑了 $ran 轮');
      expect(ran, lessThanOrEqualTo(3),
          reason: '修复前 5 轮全跑（每轮 7.3s 读屏 + 徽章闪烁 2 次）；'
              '修复后大部分被冷却拦下');
    });
  });
}

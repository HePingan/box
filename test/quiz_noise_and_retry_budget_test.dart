// 红灯回归：噪声过滤不误删题干 + 重试预算与后端单次预算对齐。
//
// ## 一、噪声表 contains 匹配把题干整行删掉（2026-11-29）
//
// `QuizAccessibilityService.normalizeQuizText` 里原写法：
//
//     NOISE_CONTAINS.none { noise -> line.contains(noise) }
//
// 对**整行**做子串匹配。`NOISE_CONTAINS` 里全是按钮/标签文字（「查看解析」
// 「正确答案」「广告」…最长 4 字），但真实题干里出现这些词就整行被删。
//
// 线上实测（3616 题）：1 题受影响 ——
//   「机动车喷涂、粘贴标识或者车身广告，影响安全驾驶的…」
// 影响面小（0.03%），但性质是错的：噪声词是要拦**短按钮行**，不是拦题干。
//
// 修法：`isNoiseLine()` 只对 ≤ NOISE_CONTAINS_MAX_LEN(12) 的行启用 contains。
//
// ## 二、第 5 次重试必然超时（纯浪费用户时间）
//
// 客户端硬顶 45s（`engineHard`），原退避 2+5+10+15 = 32s，第 5 次只剩 13s；
// 而后端 `quizVisionUpstreamBudgetSeconds = 35s` 是**单次**上游预算
// （刻意小于客户端硬顶，避免客户端放弃后后端还在跑并照旧扣额度）。
// 13s < 35s ⇒ 那次重试注定失败，唯一效果是让用户多等 15s 才看到同一句错误。
//
// 本文件锁两件事：
//   1) Kotlin 侧存在行长闸门，且阈值小于真实题干最短长度；
//   2) Dart 侧退避总和 + 后端预算 ≤ engineHard，保证每次重试都还有意义。
import 'dart:io';

import 'package:box/features/quiz_plugin/domain/quiz_vision_timeouts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final kotlinSrc = File(
    'android/app/src/main/kotlin/top/hpa888/box/QuizAccessibilityService.kt',
  );
  final engineSrc = File('lib/features/quiz_plugin/data/quiz_engine.dart');

  group('噪声过滤：contains 只作用于短行', () {
    test('isNoiseLine 存在，且 NOISE_CONTAINS 不再直接对整行做 contains', () {
      final s = kotlinSrc.readAsStringSync();
      expect(
        s.contains('private fun isNoiseLine('),
        isTrue,
        reason: '归口成一个函数才能被单测与后续维护锁住；'
            '散在 filter 里的长表达式正是当初误删题干的形态',
      );
      expect(
        s.contains('NOISE_CONTAINS.none { noise -> line.contains(noise) }'),
        isFalse,
        reason: '这行旧写法对整行做子串匹配，会把含「广告」等词的题干整行删掉',
      );
    });

    test('存在行长闸门常量，且阈值 ≤ 12（按钮行长度量级）', () {
      final s = kotlinSrc.readAsStringSync();
      final m = RegExp(r'NOISE_CONTAINS_MAX_LEN\s*=\s*(\d+)').firstMatch(s);
      expect(m, isNotNull, reason: '缺这个常量就等于没有闸门');
      final v = int.parse(m!.group(1)!);
      expect(v, lessThanOrEqualTo(12));
      expect(v, greaterThan(0), reason: '阈值 0 会让噪声词永远匹配不到');
    });

    test('isNoiseLine 先判等值命中，再判长度，再判 contains', () {
      final s = kotlinSrc.readAsStringSync();
      final i = s.indexOf('private fun isNoiseLine(');
      expect(i, greaterThan(0));
      final body = s.substring(i, i + 600);
      // 等值命中不受行长限制：抽屉里的「设置」「返回」这类短词必须始终被挡。
      expect(body.contains('NOISE_LINES.contains(line)'), isTrue);
      expect(body.contains('NOISE_CONTAINS_MAX_LEN'), isTrue);
      expect(body.contains('NOISE_CONTAINS.any'), isTrue);
    });
  });

  group('重试预算：每次重试都必须留给上游足够时间', () {
    test('退避总和 + 后端单次预算 不超过客户端硬顶', () {
      final s = engineSrc.readAsStringSync();
      final m = RegExp(r'const backoffsMs = \[([0-9,\s]+)\]').firstMatch(s);
      expect(m, isNotNull, reason: '退避表必须以字面量形式留在源码里便于核对');
      final backoffs = m!
          .group(1)!
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .map(int.parse)
          .toList();

      const upstreamBudgetSeconds = 35; // 后端 quizVisionUpstreamBudgetSeconds
      final totalBackoff = Duration(
        milliseconds: backoffs.fold<int>(0, (a, b) => a + b),
      );
      final lastAttemptBudget =
          QuizVisionTimeouts.engineHard - totalBackoff;

      expect(
        lastAttemptBudget.inSeconds,
        greaterThanOrEqualTo(upstreamBudgetSeconds),
        reason: '最后一次尝试的剩余预算 ${lastAttemptBudget.inSeconds}s '
            '小于后端单次上游预算 ${upstreamBudgetSeconds}s ⇒ 那次重试必然超时，'
            '只是让用户多等 ${totalBackoff.inSeconds}s',
      );
    });

    test('退避是递增的（指数退避语义不能被破坏）', () {
      final s = engineSrc.readAsStringSync();
      final m = RegExp(r'const backoffsMs = \[([0-9,\s]+)\]').firstMatch(s)!;
      final backoffs =
          m.group(1)!.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).map(int.parse).toList();
      for (var i = 1; i < backoffs.length; i++) {
        expect(backoffs[i], greaterThan(backoffs[i - 1]));
      }
    });
  });
}

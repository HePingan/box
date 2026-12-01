// 2026-12-01 18:13 真机自检日志暴露两个问题。
//
// ## ① 「No host specified in URI /chat/completions」
//
// ```
// 18:13:54 RESULT 读屏 VISION#24028 ✖ 异常 0ms: Invalid argument(s):
//          No host specified in URI /chat/completions
// 18:13:55 RESULT 读屏 VISION#34677 ⚠ 代理 401（登录档）→ 尝试降级匿名设备令牌
// ```
//
// 根因链：
//   1. 用户手填了读屏端点（指向 flr.hpa888.top/v1），走 ownKey 档；
//   2. 该档 401 → 触发降级，调 `resolveAnonymous(config)`；
//   3. `_resolveAnonymousInner` 见到 `userConfigured == true` 就**原样返回**
//      `resolveQuizVisionEndpoint(config, serverUrl: '')` —— 也就是说
//      「降级」拿到的还是**同一个被拒的端点**，等于没降级；
//   4. 若该 endpoint 的 baseUrl 为空（unavailable 路径），引擎拼出
//      `/chat/completions`（无 host）→ Dart HttpClient 抛 Invalid argument。
//
// 用户看到的「读屏请求异常」完全指不出真实原因，还白烧一个 10s 重试窗口。
//
// ## ② 解析页空题干
//
// ```
// 18:14:00 PARSE 题干为空：题库必然查不到，属解析器/采集问题
//          text="本题技巧 横风握稳转向盘，来风方向适当. - 试题详解 有问题 视频讲解"
// ```
//
// 这条**行为是对的**：用户停在解析页，屏幕确实没有题干。解析器已正确判空。
// 本组测试锁住「不许为此编造假题干」。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_vision_endpoint.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

void main() {
  group('A · visionBaseRejection：没有 host 的 base 必须被拦下', () {
    test('空 base（降级路径拿不到服务器地址）→ 给出可读原因', () {
      final r = visionBaseRejection('');
      // ignore: avoid_print
      print('[A] 空 base → $r');
      expect(r, isNotNull, reason: '空 base 拼出来就是 /chat/completions，无 host');
      expect(r, contains('端点'));
    });

    test('纯空白 base → 同样拦下', () {
      expect(visionBaseRejection('   '), isNotNull);
    });

    test('只有路径没有 host → 拦下（这正是真机那条异常）', () {
      expect(visionBaseRejection('/chat/completions'), isNotNull,
          reason: 'Dart 会抛 "No host specified in URI /chat/completions"');
      expect(visionBaseRejection('/api/quiz/vision'), isNotNull);
    });

    test('非 http(s) 协议 → 拦下', () {
      expect(visionBaseRejection('ftp://example.com'), isNotNull);
      expect(visionBaseRejection('file:///tmp/x'), isNotNull);
    });

    test('合法地址 → 放行', () {
      expect(visionBaseRejection('https://background.hpa888.top/api/quiz/vision'),
          isNull);
      expect(visionBaseRejection('https://flr.hpa888.top/v1'), isNull);
      expect(visionBaseRejection('http://47.109.97.1:8799'), isNull);
    });

    test('原因文案必须能指导用户（不能只说"异常"）', () {
      final r = visionBaseRejection('')!;
      expect(
        r.contains('设置') || r.contains('网络') || r.contains('端点'),
        isTrue,
        reason: '用户看到"读屏请求异常"根本不知道要做什么；'
            '文案必须指出下一步',
      );
    });
  });

  group('B · 手填端点的降级语义', () {
    test('手填非平台端点 → 不应被当作平台代理', () {
      final cfg = const QuizConfig(apiUrl: 'https://flr.hpa888.top/v1');
      // 手填地址不含平台代理路径段 ⇒ 引擎的 viaProxy 判定应为 false
      expect(
        cfg.apiUrl.contains(QuizVisionEndpoint.proxyPathSegment),
        isFalse,
        reason: '这是 401 后"降级"仍在用同一端点、等于没降级的根源',
      );
    });

    test('平台代理路径段的判定口径', () {
      const platform = 'https://background.hpa888.top/api/quiz/vision';
      expect(
        platform.contains(QuizVisionEndpoint.proxyPathSegment),
        isTrue,
        reason: '只有指向平台代理路径的地址才允许走匿名降级',
      );
    });
  });

  group('C · 解析页空题干不许编造假题干', () {
    test('源码契约：haveNoQuestionCandidate 优先于 firstQuestionCandidateLine', () {
      final src = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      ).readAsStringSync();
      final idx = src.indexOf('static String _questionFingerprint');
      expect(idx, greaterThan(0));
      final body = src.substring(idx, idx + 1800);
      final codeLines = body
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .where((l) => !l.trimLeft().startsWith('*'))
          .join('\n');
      expect(codeLines.contains('hasNoQuestionCandidate'), isTrue,
          reason: '整帧只剩「本题技巧/试题详解」这类解析页结构文字时必须返回空指纹，'
              '不能拿 firstQuestionCandidateLine 去凑一个假题干检索');
      // 判空必须先于兜底
      final noQ = codeLines.indexOf('hasNoQuestionCandidate');
      final firstLine = codeLines.indexOf('firstQuestionCandidateLine');
      expect(noQ, lessThan(firstLine),
          reason: '判空必须在兜底之前，否则解析页会产出 fp=本题技巧 去检索');
    });
  });
}

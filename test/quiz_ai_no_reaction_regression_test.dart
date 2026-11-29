// 红灯回归：「答题插件的 AI 功能点了没反应」（2026-11-29 真机）。
//
// ## 真机现场（用户贴的「答题助手自检」）
//
//   10:04:46 RESULT engine.search 返回 ok=false ms=79 src=-
//   10:04:46 RESULT 无结果：引擎未命中，悬浮窗停在检索中
//   10:05:34 PARSE parsed rawLines=3 lines=0 ... qLen=0 q=""
//   10:05:34 PARSE 题干为空：题库必然查不到，属解析器/采集问题
//            text="做题进度 1/100题 倒计时 44:50 继续答题"
//
// 同期服务端日志：`GET /api/quiz/vision/config` 一直在被调用，
// 但 `POST /api/quiz/vision` **一条都没有** —— 读屏请求从未发出。
//
// ## 根因（代码证实）
//
// `visionSearch` 开头是 `if (captured.isEmpty) return;`。解析器没抓到题干时
// （qLen=0），用户点 AI 按钮得到的是**完全静默的 return**：界面不变、无提示、
// 无请求。第二个坑是随后 `if (fingerprint.isEmpty) return;` —— 同样因为题干空
// 而触发，把整条链路再掐一次。
//
// 关键认知：**读屏走「截图 → 大模型」，根本不需要题干**。空题干只是让
// 「题库检索」失去意义，不该成为读屏的拦路条件。
//
// ## 本文件锁住的契约
//
//   1) 空题干不得静默退出：必须发起截图（截图是读屏的第一步）；
//   2) 空题干时用哨兵指纹，请求版本控制仍然成立（不会被自己的守卫误杀）；
//   3) 任何失败出口都必须留下**可读原因**（lastVisionFailure），
//      否则用户贴出自检结论我也判断不出死在哪一步。
import 'dart:convert';

import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';
import 'package:box/features/quiz_plugin/domain/quiz_search_policy.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('top.hpa888.box/quiz_plugin');

int _captureCalls = 0;
int _visionRequests = 0;

void _mockNative({bool captureReturnsBytes = true}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_channel, (call) async {
        switch (call.method) {
          case 'captureRegionScreenshot':
            _captureCalls++;
            if (!captureReturnsBytes) return null;
            return <String, Object?>{
              'bytes': Uint8List.fromList(List<int>.filled(64, 9)),
              'dHash': '0123456789abcdef',
            };
          case 'accessibilityDiagnostics':
            return <String, Object?>{
              'enabled': true,
              'running': true,
              'overlayView': true,
              'apiLevelOk': true,
              'apiLevel': 33,
            };
          case 'isAccessibilityEnabled':
            return true;
          default:
            return null;
        }
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// 需要「允许外部网络搜题」已开启的配置：读屏的唯一授权闸门。
  ///
  /// 注意本插件把配置存进 SharedPreferences（键 `quiz_plugin_config`），
  /// 且 `updateOverlayContent` 还会读一遍配置判断 `enabled`。
  /// 不预置它的话 `loadConfig()` 会抛 MissingPluginException，
  /// 测试的失败原因会被存储异常掩盖（那是环境问题，不是被测行为）。
  String configJson({bool allowExternal = true}) {
    const base = QuizConfig(
      enabled: true,
      allowExternalApi: false,
      autoSearch: true,
      accessibilityCapture: true,
    );
    return jsonEncode(
      base.copyWith(allowExternalApi: allowExternal).toJson(),
    );
  }

  setUp(() {
    _captureCalls = 0;
    _visionRequests = 0;
    QuizPluginEntry.captureTimeout = const Duration(milliseconds: 150);
    QuizPluginEntry.visionFlowTimeout = const Duration(milliseconds: 600);
    QuizPluginEntry.visionRepeatCooldown = Duration.zero;
    QuizPluginEntry.lastVisionFailure = '';
    QuizPluginEntry.lastVisionOutcome = '';
    SharedPreferences.setMockInitialValues({
      'flutter.quiz_plugin_config': configJson(),
    });
    _mockNative();
  });

  tearDown(() {
    QuizPluginEntry.captureTimeout = const Duration(seconds: 8);
    QuizPluginEntry.visionFlowTimeout = const Duration(seconds: 75);
    QuizPluginEntry.visionRepeatCooldown = const Duration(seconds: 10);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  group('空题干不得掐断 AI 读屏（本次事故根因）', () {
    test('题干为空时仍要发起截图 —— 读屏不依赖题干', () async {
      // 真机那份解析器没抓到题干的屏（qLen=0）。
      await QuizPluginEntry.visionSearch('');
      expect(
        _captureCalls,
        greaterThan(0),
        reason: '空题干在读屏链路里不是错误：截图 + 大模型不需要题干。'
            '旧实现 `if (captured.isEmpty) return;` 让按钮完全静默 —— '
            '这就是用户说的「点 AI 没反应」',
      );
    });

    test('题干为空时不能停留在「未检测」状态，必须留下可读结论', () async {
      await QuizPluginEntry.visionSearch('');
      // 无论成功失败，都必须有去向记账；空串代表「压根没记录」= 静默失败。
      expect(
        QuizPluginEntry.lastVisionOutcome.isNotEmpty,
        isTrue,
        reason: '静默 return 会让自检结论里什么都看不到，'
            '用户只有手机、读不到日志',
      );
    });
  });

  group('哨兵指纹：空题干也不能让请求版本控制自杀', () {
    test('哨兵指纹能被 stemFingerprint 原样保留（否则归属校验恒不等）', () {
      // 取一个真实哨兵：空题干路径用的就是它。
      const sentinel = '__vision_no_stem__';
      expect(
        QuizSearchPolicy.stemFingerprint(sentinel),
        sentinel,
        reason: 'stemFingerprint 会剥前缀/去空白/小写化；哨兵必须扛得住，'
            '否则 _isCurrentRequest 永远判「已切题」，答案被静默丢弃',
      );
    });

    test('哨兵与真实题干不会撞车', () {
      const sentinel = '__vision_no_stem__';
      for (final real in <String>[
        '机动车驾驶人因服兵役无法在规定时间内办理驾驶证审验时',
        '这个标志是何含义？',
        '下列哪种行为属于违法行为？',
      ]) {
        expect(
          QuizSearchPolicy.sameStemIdentity(sentinel, real),
          isFalse,
          reason: '哨兵与真题干撞车会让不同题的答案互相覆盖',
        );
      }
    });

    test('同一哨兵视为同一屏（连续手动点击不该互相作废）', () {
      const sentinel = '__vision_no_stem__';
      expect(QuizSearchPolicy.sameStemIdentity(sentinel, sentinel), isTrue);
    });
  });

  group('失败必须带原因（自检结论要能定位）', () {
    test('截图拿不到时记下具体原因，而不是只说「失败」', () async {
      _mockNative(captureReturnsBytes: false);
      await QuizPluginEntry.visionSearch('驾驶机动车在高速公路上行驶');
      expect(
        QuizPluginEntry.lastVisionFailure,
        isNotEmpty,
        reason: '「未搜到答案」这类笼统文案无法区分权限问题/网络问题，'
            '必须把真实原因记下来（截图无响应 / 服务被系统关闭 / 凭证不可用）',
      );
      expect(QuizPluginEntry.lastVisionOutcome, '失败');
    });

    test('未开启「允许外部网络搜题」时要指出是开关问题', () async {
      SharedPreferences.setMockInitialValues({
        'flutter.quiz_plugin_config': configJson(allowExternal: false),
      });
      await QuizPluginEntry.visionSearch('驾驶机动车在高速公路上行驶');
      // allowExternalApi=false 时，应在原因里指向设置项。
      expect(
        QuizPluginEntry.lastVisionFailure,
        contains('允许外部网络搜题'),
        reason: '用户不知道「开关没开」时只会以为插件坏了',
      );
    });
  });

  group('无障碍诊断：区分「开关关了」与「服务被杀了」', () {
    test('诊断通道回报 running 与 apiLevel，而不只是一个布尔', () async {
      final diag = await QuizPluginEntry.accessibilityDiagnostics();
      expect(diag['enabled'], isTrue);
      expect(diag['running'], isTrue);
      expect(diag['apiLevelOk'], isTrue);
      expect(diag['apiLevel'], 33);
    });

    test('通道不可用时退化为至少回报 enabled（不整页崩）', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'isAccessibilityEnabled') return true;
            throw PlatformException(code: 'UNIMPLEMENTED');
          });
      final diag = await QuizPluginEntry.accessibilityDiagnostics();
      expect(diag['enabled'], isTrue);
    });
  });

  group('配置开关是读屏的唯一授权闸门', () {
    test('开启开关即视为可用（不因 apiUrl 为空而静默失效）', () {
      expect(
        QuizPluginEntry.visionFallbackEnabled(
          const QuizConfig(allowExternalApi: true),
        ),
        isTrue,
      );
    });

    test('关闭开关不可用', () {
      expect(
        QuizPluginEntry.visionFallbackEnabled(const QuizConfig()),
        isFalse,
      );
    });
  });
}

import '../domain/quiz_vision_timeouts.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../design_system/app_tokens.dart';
import '../../../utils/app_logger.dart';
import '../../policy/plugin_policy.dart';
import '../domain/ocr_quiz_parser.dart';
import '../domain/quiz_bank.dart';
import '../data/quiz_cloud_pull.dart';
import '../data/quiz_cloud_auto_sync.dart';
import '../domain/quiz_capture_session.dart';
import '../domain/quiz_config.dart';
import '../../account/data/account_store.dart';
import '../data/quiz_engine.dart';
import '../data/quiz_vision_credentials.dart';
import '../data/quiz_ocr_client.dart';
import '../data/quiz_vision_reporter.dart';
import '../data/quiz_vision_server_config.dart';
import '../domain/quiz_diag.dart';
import '../domain/quiz_probe.dart';
import '../domain/quiz_search_policy.dart';
import '../domain/quiz_vision_presets.dart';
import '../data/quiz_cloud_push.dart';
import '../data/quiz_model_list_client.dart';
import '../domain/quiz_vision_endpoint.dart';
import '../domain/quiz_answer_readback.dart';
import '../domain/quiz_learn_recorder.dart';
import '../domain/vision_answer_adoption.dart';
import '../domain/quiz_learn_pending_store.dart';
import 'quiz_question_image_store.dart';
import 'quiz_question_image_cropper.dart';
import '../domain/quiz_vision_usage.dart';
import '../utils/ai_process_bridge.dart';

import 'quiz_plugin_self_check_page.dart';
part 'quiz_plugin_config_widgets.part.dart';
part 'quiz_plugin_region_widgets.part.dart';
part 'quiz_plugin_cloud_widgets.part.dart';
part 'quiz_plugin_overlay_format.part.dart';

/// 答题插件 - MethodChannel 名称
const String _kChannel = 'top.hpa888.box/quiz_plugin';

class _OcrEntrySaveResult {
  const _OcrEntrySaveResult({required this.status, required this.message});

  final QuizBankWriteStatus status;
  final String message;
}

class QuizOverlayDecision {
  const QuizOverlayDecision({
    required this.status,
    this.answerKey,
    this.lowConfidence = false,
    this.ambiguousCause = QuizAmbiguousCause.none,
    this.confidence = 0.0,
  });

  final String status;
  final String? answerKey;
  final bool lowConfidence;

  /// 待确认的**成因**。UI 据此给出不同文案：
  ///
  /// 用户 2026-12-02 反馈：「ai做的题咋也有候选」—— 他只看到「候选 1：A」，
  /// 不知道这是"题库自相矛盾"还是"AI 自己没把握"，无法判断该不该信。
  ///
  /// 两者含义天差地别：
  ///   · 题库多答案互斥 → 题库本身有问题，需要人看图裁断
  ///   · AI 置信度不足   → AI 不确定，答案可能是错的（实测有答错案例）
  ///
  /// 必须分开讲，否则用户会误以为"AI 给的候选=系统已确认的答案"。
  final QuizAmbiguousCause ambiguousCause;

  /// AI/引擎自评置信度（0~1）。只在 [QuizAmbiguousCause.lowConfidence] 时有意义。
  final double confidence;
}

/// 待确认的成因。
enum QuizAmbiguousCause {
  /// 不是待确认状态。
  none,

  /// 题库里同题有多个互斥答案（`hasCompetingAnswers`）。
  competingAnswers,

  /// 引擎/AI 自评置信度不足阈值。
  lowConfidence,

  /// 两者同时成立。
  both,
}

/// 答题插件入口
///
/// 功能：
/// 1. 配置页：开启/关闭、设置 API、主题色
/// 2. 控制原生无障碍服务 + 悬浮窗
/// 3. 手动搜题预览
class QuizPluginEntry {
  QuizPluginEntry._();

  static const MethodChannel _channel = MethodChannel(_kChannel);

  /// 截图（平台通道）回包超时上限。
  ///
  /// 为什么必须有上限（2026-10-01 真机事故）：截图是 `invokeMethod` 等原生回包，而原生侧
  /// **只在「自己仍是最新请求」时才回包**（`QuizAccessibilityService.currentRequestId`），
  /// 一旦被更新的截图请求顶掉、或框架回调异常没到，这里的 await 就**永远挂住**：
  /// 界面一直停在「读屏中」，超过 45s 只显示「等待超时，可重新点击 AI 读屏重试」，
  /// 用户再点也是挂同一处（报障原话：「还是超时，点击 AI 按钮也没反应」）。
  /// 任何等待都必须有终点：超时按「没拿到截图」处理，并把原因写进日志与界面。
  ///
  /// 单测会把这里调小到几十毫秒（真等 8s 太慢）。
  static Duration captureTimeout = QuizVisionTimeouts.capture;

  /// 截不到图时给用户的**可行动**原因。
  ///
  /// 手动点 AI 读屏却拿不到截图时绝不能退化成「未搜到答案。点右上角紫色 AI 按钮」——
  /// 那等于让用户去点一个必然再次失败的按钮（本 Bug 的用户体验就是这么坏掉的）。
  static String visionCaptureFailureHint() =>
      '没拿到屏幕截图（截图无响应，或权限被系统关闭）。'
      '请到「设置 → 无障碍」确认「答题助手」服务仍开启后重试。';

  // 一键批量录入状态
  static bool _batchRunning = false;
  static int _batchSuccessCount = 0;
  static int _batchFailCount = 0;

  /// 自动搜题引擎
  static QuizEngine? _engineForAutoSearch;

  // B2: 题图区域 dHash 短期缓存。
  //
  // 搜题与「OCR 录入保存」是两次独立的异步链路，两者之间用户可能已翻页，
  // 二次截屏拿到的会是下一题的题图。缓存让同一道题的搜题与入库共用同一枚指纹，
  // 同时避免连续调用重复走 MethodChannel 截屏。
  static String? _imageRegionHashCache;
  static DateTime? _imageRegionHashCachedAt;
  static const Duration _imageRegionHashTtl = Duration(milliseconds: 300);

  /// 题图指纹缓存命中判定（TTL 内视为同一道题）。
  static bool get _imageRegionHashCacheFresh {
    final at = _imageRegionHashCachedAt;
    if (at == null) return false;
    return DateTime.now().difference(at) < _imageRegionHashTtl;
  }

  /// 清空题图指纹缓存（切题时调用，防止跨题复用）。
  static void invalidateImageRegionHashCache() {
    _imageRegionHashCache = null;
    _imageRegionHashCachedAt = null;
  }

  /// 带 TTL 缓存的题图区域 dHash 捕获。
  static Future<String?> captureImageRegionHashCached({
    bool debug = false,
  }) async {
    if (_imageRegionHashCacheFresh) {
      if (debug) {
        debugPrint('[QuizImageHash] cache hit');
      }
      return _imageRegionHashCache;
    }
    final stopwatch = Stopwatch()..start();
    final hash = await captureImageRegionHash();
    stopwatch.stop();
    _imageRegionHashCache = hash;
    _imageRegionHashCachedAt = DateTime.now();
    if (debug) {
      final valid = RegExp(r'^[0-9a-f]{16}$').hasMatch(hash ?? '');
      debugPrint(
        '[QuizImageHash] capture ${stopwatch.elapsedMilliseconds}ms '
        'valid=$valid',
      );
    }
    return hash;
  }

  /// 启动一键批量录入（Flutter侧触发）
  static Future<bool> startBatchEntry() async {
    try {
      await _channel.invokeMethod('batchStart').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      _batchRunning = true;
      _batchSuccessCount = 0;
      _batchFailCount = 0;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 停止一键批量录入
  static Future<void> stopBatchEntry() async {
    try {
      await _channel.invokeMethod('batchStop').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
    _batchRunning = false;
  }

  /// 获取批量录入状态
  static Map<String, dynamic> getBatchStatus() => {
    'running': _batchRunning,
    'success': _batchSuccessCount,
    'fail': _batchFailCount,
  };

  // 配置持久化
  static const String _configKey = 'quiz_plugin_config';

  /// 异步截图请求归属：防止 OCR 自动搜题、录入和区域试识互相使用对方的截图。
  static final QuizCaptureSessionCoordinator _coordinator =
      QuizCaptureSessionCoordinator();

  /// 供自检页「读屏试搜」使用的引擎实例。
  ///
  /// **必须复用** `_engineForAutoSearch` 这个单例，不能 new 一个新的：
  /// 自检的意义就是「用真机搜题时完全相同的那套配置再跑一次」。
  /// 另建实例会因为配置未加载/未同步而与真实行为不一致，那份报告就成了假证据。
  ///
  /// 若还没被创建过，就用当前已保存的配置创建一次（与其它入口一致）。
  static Future<QuizEngine> engineForProbe() async {
    final config = await loadConfig();
    return _engineForAutoSearch ??= QuizEngine(config: config);
  }

  /// 只读读屏探针：读一次前台窗口文字，**不触发搜题、不弹浮层**。
  ///
  /// 返回结构化结论（见 [QuizScreenReadOutcome]），全部失败原因分开给：
  /// 服务没在跑 / 读不到窗口 / 读到空文本，三者的处置完全不同。
  ///
  /// 为什么要有超时：`invokeMethod` 等原生回包，若无障碍服务在主线程上
  /// 卡住（历史上出现过 `rootInActiveWindow` 遍历死循环），这里的 await
  /// 会**永远挂住**，界面停在「正在读取…」。任何等待都必须有终点。
  static Future<QuizScreenReadOutcome> readScreenProbe({
    bool bypassRegion = true,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    try {
      final raw = await _channel
          .invokeMapMethod<String, dynamic>(
            'readScreenProbe',
            {'bypassRegion': bypassRegion},
          )
          .timeout(timeout);
      return QuizScreenReadOutcome.fromNative(raw);
    } catch (e) {
      return QuizScreenReadOutcome(
        ok: false,
        reason: e is TimeoutException ? 'timeout' : 'channel_error',
        detail: e is TimeoutException
            ? '读取超时（${timeout.inSeconds}s）。无障碍服务可能卡住了，'
                  '可先把服务关掉再打开，然后重试。'
            : '通道调用失败：$e',
        packageName: '',
        chars: 0,
        lines: 0,
        text: '',
        elapsedMs: 0,
        bypassRegion: bypassRegion,
      );
    }
  }

  static Future<QuizConfig> loadConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_configKey);
    if (raw == null || raw.isEmpty) return const QuizConfig();
    try {
      final decoded = jsonDecode(raw);
      return QuizConfig.fromJson(decoded as Map<String, dynamic>);
    } catch (_) {
      return const QuizConfig();
    }
  }

  /// 推送一条「学习入库」的题到服务端（用户点「确认上传」才调）。
  ///
  /// ⚠️ 2026-12-01：用户选定策略是「确认后才推服务端」，所以这个方法是
  /// **唯一**的上传入口，且只能由 UI 上的确认按钮触发 —— 学习链路本身
  /// 绝不自动调用它。
  ///
  /// 返回 true = 推送成功（服务端已收）。
  ///
  /// ⚠️ 2026-12-03 真机事故：**上传路径不能只是"按 id 取出来就推"**。
  ///
  /// 时间线（实测）：
  ///   · 12:15 我修正了服务端 70 条裸字母答案（C → 最高速度 等）；
  ///   · 12:47:48 用户点「确认上传」⇒ `q_qjYBmmPFclVg` 又被写回 `C`；
  ///   · 12:48:08 同样的 `q_HFH_wZerVctG` 被写回 `D`。
  ///
  /// 原因：手机本地 `QuizLearnPendingStore` 里攒的是**旧版本学到的脏数据**
  /// （字母形态答案，448 之前入库的），`_pushOne` → 本函数**只按 id 找条目
  /// 就直接推**，没有任何答案形态校验 ⇒ 一按就污染服务端，把修正覆盖掉。
  ///
  /// 防线：推送前做本地校验，裸字母一律拒推（返回 false，界面提示"稍后重试"，
  /// 用户可自行「丢弃」）。宁可少推一条，也不能让脏数据回灌。
  static Future<bool> pushLearnedItem(String questionId) async {
    try {
      final all = await QuizBankStorage.loadAll();
      QuizBankItem? item;
      for (final e in all) {
        if (e.id == questionId) {
          item = e;
          break;
        }
      }
      if (item == null) {
        // 题可能已被删除/合并
        return false;
      }
      // ---------- 推送前形态校验 ----------
      // 答案必须能对上卷面选项正文；裸字母（只采到徽标、没采到文字）拒推。
      final opts = item.options
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final resolved =
          QuizLearnRecorder.resolveAnswerText(item.correctAnswer, opts);
      if (opts.length < 2 || resolved.isEmpty) {
        QuizDiag.log(
          QuizDiagStage.result,
          '学习结果拒绝推送：答案形态异常',
          fields: {
            'qid': questionId,
            'ansLen': item.correctAnswer.length,
            'opts': opts.length,
            // 不打印答案原文（可能很长），只给形态与长度
            'reason': opts.length < 2 ? '选项不足' : '答案无法映射到选项正文',
          },
          level: LogLevel.warn,
        );
        return false;
      }
      final coordinator = QuizCloudPushCoordinator();
      // 推规范化后的条目：correctAnswer 用映射结果，避免"D"这类裸字母外泄。
      // ⚠️ QuizBankItem 没有 copyWith，只能显式重建（字段多但不漏，构造器全 required 的只有 5 个）。
      final toPush = resolved == item.correctAnswer
          ? item
          : QuizBankItem(
              id: item.id,
              question: item.question,
              type: item.type,
              options: item.options,
              correctAnswer: resolved,
              analysis: item.analysis,
              source: item.source,
              createdAt: item.createdAt,
              imageUrl: item.imageUrl,
              imageSha256: item.imageSha256,
              imagePerceptualHash: item.imagePerceptualHash,
              imageRegionHash: item.imageRegionHash,
              imageVisualFingerprint: item.imageVisualFingerprint,
              imageEmbedding: item.imageEmbedding,
              category: item.category,
              origin: item.origin,
              syncStatus: item.syncStatus,
              lastSubmitAt: item.lastSubmitAt,
              lastSubmitError: item.lastSubmitError,
              remoteSubmissionId: item.remoteSubmissionId,
              isNewRule: item.isNewRule,
            );
      final result = await coordinator.pushItems([toPush]);
      // 任何一类"服务端已收"都算成功（含 merged = 云端已有同题）
      final accepted = result.submitted + result.pending + result.merged > 0;
      // ⚠️ 2026-12-04（458 修 Bug 4）：推送成功后回写本地 syncStatus。
      //
      // 旧代码只发数据、不改本地状态 —— 本地条目仍是 local_only，
      // 下次云端同步会把它当"本地新题"再推一遍，服务端产生重复投稿。
      //
      // 口径：merged 说明云端已有同题 ⇒ 标 published；
      //       其余（服务端已收但待审核）⇒ pending_review。
      // 失败不改状态：留 local_only 让用户能重试。
      if (accepted) {
        try {
          final nextStatus = result.merged > 0
              ? QuizSyncStatus.published
              : QuizSyncStatus.pendingReview;
          await QuizBankStorage.upsertItem(
            QuizBankItem(
              id: toPush.id,
              question: toPush.question,
              type: toPush.type,
              options: toPush.options,
              correctAnswer: toPush.correctAnswer,
              analysis: toPush.analysis,
              source: toPush.source,
              createdAt: toPush.createdAt,
              imageUrl: toPush.imageUrl,
              imageSha256: toPush.imageSha256,
              imagePerceptualHash: toPush.imagePerceptualHash,
              imageRegionHash: toPush.imageRegionHash,
              imageVisualFingerprint: toPush.imageVisualFingerprint,
              imageEmbedding: toPush.imageEmbedding,
              category: toPush.category,
              origin: toPush.origin,
              syncStatus: nextStatus,
              lastSubmitAt: DateTime.now(),
              lastSubmitError: '',
              remoteSubmissionId: toPush.remoteSubmissionId,
              isNewRule: toPush.isNewRule,
            ),
          );
          QuizDiag.log(
            QuizDiagStage.result,
            '学习结果已推送并回写本地状态',
            fields: {
              'qid': questionId,
              'status': nextStatus,
              'submitted': result.submitted,
              'pending': result.pending,
              'merged': result.merged,
            },
            level: LogLevel.info,
          );
        } catch (e) {
          // 回写失败不影响"已推送"这个事实，但要留痕
          QuizDiag.warn(
            QuizDiagStage.result,
            '推送成功但回写本地状态失败',
            fields: {'qid': questionId, 'err': e.toString().split('\n').first},
          );
        }
      }
      return accepted;
    } catch (e) {
      QuizDiag.log(
        QuizDiagStage.result,
        '学习结果推送失败',
        fields: {'err': e.toString().split('\n').first},
        level: LogLevel.warn,
      );
      return false;
    }
  }

  static Future<void> saveConfig(QuizConfig config) async {
    // 远程禁止时强制落盘为关闭，防止本地开关绕过
    var toSave = config;
    final denial = await PluginGate.denial(
      PluginIds.quizAnswer,
      feature: PluginFeature.overlay,
      highRisk: true,
    );
    if (denial != null && config.enabled) {
      toSave = config.copyWith(enabled: false);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_configKey, jsonEncode(toSave.toJson()));
    // 通知无障碍服务：按新配置重算「离开 App 自动考试模式」
    try {
      await _channel.invokeMethod('onConfigChanged').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  // 原生交互
  /// 无障碍服务诊断（开关 / 服务在跑 / 悬浮窗有无 / API 版本是否够截图）。
  ///
  /// 为什么需要这一格：真机 2026-11-29 自检页显示「无障碍服务：未启用」，
  /// 但用户坚持开关是开的，而服务端从 09:00 起**零条** `POST /api/quiz/vision`。
  /// 只回报一个布尔值，把「开关被系统关掉」和「服务被 ROM 杀掉」混成同一句话，
  /// 用户去设置页看到开关是开的，就卡住了 —— 两种故障的处置完全不同。
  static Future<Map<String, dynamic>> accessibilityDiagnostics() async {
    try {
      final raw = await _channel
          .invokeMethod('accessibilityDiagnostics')
          .timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      if (raw is Map) return raw.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {}
    // 通道不可用（旧版本原生侧 / 非安卓）：至少把 Dart 侧能问到的那个值给出来。
    return {'enabled': await isAccessibilityEnabled()};
  }

  /// 手动 AI 读屏在「题干解析为空」时使用的**屏幕哨兵指纹**。
  ///
  /// 为什么需要它：读屏走「截图 → 大模型」，与题库检索的题干指纹无关；
  /// 但请求版本控制（[_isCurrentRequest] / [_acceptVisionResult]）要靠指纹
  /// 判「这次结果还算不算当前这题」。题干为空时若无指纹，整条链路被静默掐断
  /// （2026-11-29 真机：点了 AI 按钮界面毫无变化，服务端零请求）。
  ///
  /// 取值约束：必须能被 [QuizSearchPolicy.stemFingerprint] 原样保留
  /// （不含空格、可直接小写比较），且**不可能与真实题干撞车**。
  static const String _manualVisionFallbackFingerprint = '__vision_no_stem__';

  static Future<bool> isAccessibilityEnabled() async {
    try {
      return await _channel
              .invokeMethod('isAccessibilityEnabled')
              .timeout(QuizVisionTimeouts.channel, onTimeout: () => null)
          as bool? ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> requestAccessibility() async {
    try {
      await _channel.invokeMethod('requestAccessibility').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  static Future<void> requestOverlayPermission() async {
    try {
      await _channel.invokeMethod('requestOverlayPermission').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  static Future<void> requestNotificationPermission() async {
    try {
      await _channel.invokeMethod('requestNotificationPermission').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  static Future<bool> setOverlayVisible(
    bool visible, {
    String displayMode = 'overlay',
  }) async {
    try {
      final result = await _channel.invokeMethod('setOverlayVisible', {
        'visible': visible,
        'displayMode': displayMode,
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      // 新版返回诊断 Map；兼容旧版返回 bool
      if (result is Map) {
        return result['visible'] as bool? ?? false;
      }
      return result as bool? ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 返回诊断信息（可见性 + 权限/失败原因），用于精准提示。
  static Future<Map<String, dynamic>> setOverlayVisibleWithDiag(
    bool visible, {
    String displayMode = 'overlay',
  }) async {
    try {
      final result = await _channel.invokeMethod('setOverlayVisible', {
        'visible': visible,
        'displayMode': displayMode,
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      if (result is Map) {
        return Map<String, dynamic>.from(result);
      }
      return {'visible': (result as bool? ?? false)};
    } catch (e) {
      return {'visible': false, 'reason': 'exception:$e'};
    }
  }

  static Future<bool> isOverlayVisible() async {
    try {
      return await _channel.invokeMethod('isOverlayVisible').timeout(QuizVisionTimeouts.channel, onTimeout: () => null) as bool? ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> hasOverlayPermission() async {
    try {
      return await _channel.invokeMethod('hasOverlayPermission').timeout(QuizVisionTimeouts.channel, onTimeout: () => null) as bool? ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> updateOverlayContent({
    required String question,
    String? answers,
    bool? isSearching,
    String displayMode = 'overlay',
    String? status,
    String? answerKey,
    int? similarity,
    int? matchIndex,
    int? matchCount,
    List<String>? answersList,
  }) async {
    try {
      // 关闭答题助手时不推送内容，避免答案悬浮窗再次弹出干扰 OCR 录入
      final cfg = await loadConfig();
      if (!cfg.enabled) return;
      final denial = await PluginGate.denial(
        PluginIds.quizAnswer,
        feature: PluginFeature.overlay,
      );
      if (denial != null) return;

      // status: idle | searching | hit | miss
      final resolvedStatus =
          status ??
          (isSearching == true
              ? 'searching'
              : (answers == null || answers.trim().isEmpty)
              ? 'idle'
              : (answers.contains('未找到') ||
                        answers.contains('失败') ||
                        answers.contains('未开启') ||
                        answers.contains('未命中')
                    ? 'miss'
                    : 'hit'));
      await _channel.invokeMethod('updateOverlayContent', {
        'question': question,
        'displayMode': displayMode,
        'answers': ?answers,
        'isSearching': ?isSearching,
        'status': resolvedStatus,
        'answerKey': ?answerKey,
        if (similarity != null) 'similarity': similarity.clamp(0, 100),
        'matchIndex': ?matchIndex,
        'matchCount': ?matchCount,
        'answersList': ?answersList,
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  /// 拉起原生悬浮窗框选。返回 false 表示无障碍服务未运行、无法进入框选。
  static Future<bool> openRegionSelector() async {
    try {
      final opened = await _channel.invokeMethod('openRegionSelector').timeout(QuizVisionTimeouts.userInteraction, onTimeout: () => null);
      return opened == true;
    } catch (_) {
      return false;
    }
  }

  /// 设置答案悬浮窗透明度（0.3~1.0）。
  static Future<void> setOverlayOpacity(double opacity) async {
    try {
      await _channel.invokeMethod('setOverlayOpacity', {
        'opacity': opacity.clamp(0.3, 1.0),
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  /// 设置普通答题悬浮窗宽高（逻辑像素 dp），考试模式由独立档位控制。
  static Future<void> setOverlaySize(double widthDp, double heightDp) async {
    try {
      await _channel.invokeMethod('setOverlaySize', {
        'widthDp': widthDp.clamp(240, 640),
        'heightDp': heightDp.clamp(140, 720),
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  static Future<void> resetOverlaySize() async {
    try {
      await _channel.invokeMethod('resetOverlaySize').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  /// 请无障碍服务截屏识别区域，返回 PNG 字节（失败返回 null）。
  ///
  /// 原生在同一个 MethodChannel 调用完成时回传本次字节；Dart 侧再用
  /// [QuizCaptureSessionCoordinator] 校验 requestId，防止并发 OCR/录入/试识串图。
  /// 上一次截图是否**以超时收尾**（原生压根没回包）。
  ///
  /// 用来区分两种失败，决定要不要补一次：
  ///   * 快速回 null → 多半是「被更新的截图请求顶掉」或被系统节流，补一次很容易拿到；
  ///   * 超时 → 原生没回包（看门狗都要 6s），再补一次只会让用户再多等 8 秒，不补。
  static bool _lastCaptureTimedOut = false;

  /// [retryIfQuickNull]：手动点 AI 读屏时传 true（见 [_captureRegionScreenshotOnce]）。
  static Future<Uint8List?> captureRegionScreenshot({
    bool retryIfQuickNull = false,
    int extraAttempts = 1,
  }) async {
    final first = await _captureRegionScreenshotOnce();
    if (first != null || !retryIfQuickNull || _lastCaptureTimedOut) return first;
    // 真机 2026-10-01：翻题时自动流程会不停发起截图，与手动这一次抢同一个
    // `currentRequestId`，原生把旧请求的回包丢弃 ⇒ 手动这一次只拿到 null。
    // 补试（此刻我们是最新请求），把这种「偶发被顶掉」变成可用。
    //
    // 2026-11-19 真机教训：手动点 AI 时**只补 1 次**、250ms 后就放弃，紧接着
    // 「读屏跳过：未拿到截图 manual=true」—— 用户点了按钮什么也没发生。
    // 手动档补 3 次并逐次加长间隔（250/600/1200ms）：翻题冲突通常一瞬间，
    // 一次 250ms 的重试根本撞不过去。
    const delays = [250, 600, 1200];
    for (var i = 0; i < extraAttempts && i < delays.length; i++) {
      QuizDiag.warn(
        QuizDiagStage.result,
        '截图快速回空，补第 ${i + 1} 次（疑似被顶掉）',
        fields: {'cmd': 'captureRegionScreenshot', 'delayMs': delays[i]},
      );
      await Future<void>.delayed(Duration(milliseconds: delays[i]));
      final again = await _captureRegionScreenshotOnce();
      if (again != null) return again;
      if (_lastCaptureTimedOut) return null;
    }
    return null;
  }

  /// 单次截图（不做任何重试）：原生在同一个 MethodChannel 调用完成时回传本次字节；
  /// Dart 侧再用 [QuizCaptureSessionCoordinator] 校验 requestId，防止并发 OCR/录入/试识串图。
  static Future<Uint8List?> _captureRegionScreenshotOnce() async {
    _lastCaptureTimedOut = false;
    final requestId = _coordinator.begin();
    try {
      final raw = await _channel
          .invokeMethod('captureRegionScreenshot', {'requestId': requestId})
          .timeout(captureTimeout);
      if (raw == null) return null;
      // 原生侧返回 {bytes: Uint8List, dHash: String}
      if (raw is Map) {
        final bytes = _bytesFromRaw(raw['bytes']);
        if (bytes == null || bytes.isEmpty) return null;
        if (!_coordinator.accept(requestId, bytes)) return null;
        final taken = _coordinator.take(requestId);
        if (taken == null || taken.isEmpty) return null;
        return Uint8List.fromList(taken);
      }
      final bytes = _bytesFromRaw(raw);
      if (bytes == null || bytes.isEmpty) return null;
      if (!_coordinator.accept(requestId, bytes)) return null;
      final taken = _coordinator.take(requestId);
      if (taken == null || taken.isEmpty) return null;
      return Uint8List.fromList(taken);
    } on TimeoutException catch (_) {
      // 原生不回包（被更新的请求顶掉/框架异常）：自己收尾，别无限等。
      _lastCaptureTimedOut = true;
      QuizDiag.warn(QuizDiagStage.result, '截图无响应（超时）', fields: {
        'cmd': 'captureRegionScreenshot',
        'timeoutMs': captureTimeout.inMilliseconds,
      });
    } catch (_) {
      // 截图不可用由调用方展示对应状态。
    }
    return null;
  }

  /// 请无障碍服务截屏识别区域，返回 PNG 字节 + dHash（失败返回 null）。
  static Future<MapEntry<Uint8List?, String?>?>
  captureRegionScreenshotWithHash() async {
    final requestId = _coordinator.begin();
    try {
      final raw = await _channel
          .invokeMethod('captureRegionScreenshot', {'requestId': requestId})
          .timeout(captureTimeout);
      if (raw == null || raw is! Map) return null;
      final bytesRaw = raw['bytes'];
      final dHash = raw['dHash'] as String?;
      final bytes = _bytesFromRaw(bytesRaw);
      if (bytes == null || bytes.isEmpty) return null;
      if (!_coordinator.accept(requestId, bytes)) return null;
      final taken = _coordinator.take(requestId);
      if (taken == null || taken.isEmpty) return null;
      return MapEntry(Uint8List.fromList(taken), dHash);
    } on TimeoutException catch (_) {
      QuizDiag.warn(QuizDiagStage.result, '截图无响应（超时）', fields: {
        'cmd': 'captureRegionScreenshotWithHash',
        'timeoutMs': captureTimeout.inMilliseconds,
      });
    } catch (_) {
      // 截图不可用由调用方展示对应状态。
    }
    return null;
  }

  /// 更新识别区域。
  static Future<void> updateRegion(Rect region) async {
    try {
      await _channel.invokeMethod('updateRegion', {
        'left': region.left.toDouble(),
        'top': region.top.toDouble(),
        'right': region.right.toDouble(),
        'bottom': region.bottom.toDouble(),
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  /// 应用识别区域预设（比例 0~1）。
  static Future<void> applyRegionPreset(Rect rectF) async {
    try {
      await _channel.invokeMethod('applyRegionPreset', {
        'left': rectF.left,
        'top': rectF.top,
        'right': rectF.right,
        'bottom': rectF.bottom,
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  /// 标题相似度取结构化置信度，正文正则仅为旧数据兼容回退。
  static int? similarityPercentForAnswer(QuizAnswer answer) {
    final confidence = answer.confidence;
    if (confidence.isFinite && confidence > 0) {
      return (confidence * 100).round().clamp(0, 100);
    }
    return int.tryParse(
      RegExp(r'相似度\s*[:：]?\s*(\d{1,3})').firstMatch(answer.text)?.group(1) ??
          '',
    );
  }

  // ───────────────────────────────────────────────────────────────────────
  // 悬浮窗标题栏排版（2026-09-13 用户拍板 B 档）
  //
  // 真因：AI 读屏按钮加成第 5 个后，标题栏固定需求 216dp（徽章 56 + 5×(26+4)
  // + 右内边距 6），而悬浮窗在真机上只有 137~175dp（defaultOverlaySize 的
  // coerceIn 用了像素而非 dp），最右侧「小眼睛」被裁掉。
  //
  // 修法：相似度徽章搬离标题栏，标题栏只留 AI读屏/眼睛/关闭，
  // 「区域」「录入」收进溢出菜单。下方常量与 Kotlin 侧 quiz_overlay.xml 必须
  // 保持一致 —— 改一处要改两处，单测是防止漂移的唯一护栏。
  // ───────────────────────────────────────────────────────────────────────

  /// 单个标题栏按钮宽度（dp）。与 `quiz_overlay.xml` 中 ImageButton 一致。
  static const int overlayTitleButtonDp = 26;

  /// 标题栏按钮之间的间距（dp）。
  static const int overlayTitleButtonMarginDp = 2;

  /// 标题栏右内边距（dp）。
  static const int overlayTitleBarPaddingEndDp = 4;

  /// 紧凑标题栏按钮顺序：眼睛必须留栏内（用户拍板：点击眼睛隐藏悬浮窗）。
  static const List<String> overlayTitleBarKeys = <String>[
    'aiVision',
    'hideOverlay',
    'close',
  ];

  /// 收进溢出菜单的低频动作：区域选择、一键录入。
  static const List<String> overlayOverflowMenuKeys = <String>[
    'area',
    'quizEntry',
  ];

  /// 紧凑标题栏固定宽度需求（dp）＝ 3×26 + 3×2 + 4 = 88。
  static int get overlayTitleBarWidthDp =>
      overlayTitleBarKeys.length *
              (overlayTitleButtonDp + overlayTitleButtonMarginDp) +
          overlayTitleBarPaddingEndDp;

  /// 旧布局（徽章 56 + 5 键）固定宽度需求，仅用于回归测试留证。
  static int get overlayLegacyTitleBarWidthDp =>
      56 + 4 + 5 * (26 + 4) + 6;

  /// 标题栏在给定悬浮窗宽度下是否放得下（左侧拖动留白可压缩到 0）。
  ///
  /// [widthDp] 默认取紧凑布局需求，可传旧布局值做回归对照。
  static bool overlayTitleBarFits({
    required double windowWidthDp,
    int? widthDp,
  }) {
    final need = widthDp ?? overlayTitleBarWidthDp;
    return windowWidthDp >= need;
  }

  /// 标题栏富余宽度（dp），负数表示溢出（眼睛会被裁掉）。
  static double overlayTitleBarSlackDp({
    required double windowWidthDp,
    int? widthDp,
  }) =>
      windowWidthDp - (widthDp ?? overlayTitleBarWidthDp);

  // ───────────────────────────────────────────────────────────────────────
  // 大模型读屏进度文案（2026-09-13 用户拍板 A 档）
  //
  // 最坏要等满 45s（截图 → 压缩 → 退避 2s/5s/10s/15s 重试）。
  // 静态一句「最长约 45 秒」用户会以为卡死，按已等待时长分三档给预期。
  // ───────────────────────────────────────────────────────────────────────

  /// 已等待秒数（徽章倒计时用）。未满 1 秒不进位，避免 0s 直接跳 1s。
  static int visionElapsedSeconds(Duration elapsed) {
    final s = elapsed.inMilliseconds / 1000;
    return s < 0 ? 0 : s.floor();
  }

  /// 按已等待时长给出阶段文案；任何时长都返回非空兜底。
  static String visionProgressText(Duration elapsed) {
    final s = visionElapsedSeconds(elapsed);
    if (s < 3) {
      return '正在识别题目…';
    }
    if (s < 15) {
      return '正在请求大模型（首次较慢，请稍候）…';
    }
    if (s < 45) {
      return '仍在重试（网络波动，最长约 45 秒）…';
    }
    return '等待超时，可重新点击 AI 读屏重试。';
  }

  // ───────────────────────────────────────────────────────────────────────
  // 悬浮窗第二轮视觉优化（2026-09-13 用户反馈「有点丑」+「AI 按钮没显示」）
  // ───────────────────────────────────────────────────────────────────────

  /// 未命中引导文案：本地/OCR 都没搜到时的正文提示，明确指向 AI 读屏。
  ///
  /// 用户诉求原话：「搜不出这道题时，加入提示请点击大模型按钮进行联网搜题」。
  /// 关键：必须说清**按钮在哪 + 长什么样**（右上角紫色「AI」胶囊），
  /// 正在读屏时不能再说「点击」，否则用户会重复点导致重复请求。
  static String visionMissHint({required bool isVisionRunning}) {
    if (isVisionRunning) {
      return '正在用 AI 联网读屏识别，请稍候…';
    }
    return '未搜到答案。点右上角紫色 AI 按钮，用 AI 联网搜题。';
  }

  /// 标题栏内联相似度胶囊文案。取代原独立 `status_row`（那条白底+蓝块很割裂）。
  ///
  /// 约束：必须短（≤6 字符），否则窄机型标题栏又被挤爆（本轮已修过一次）。
  ///
  /// ⚠️ 2026-11-30：检索中不再写「读屏中」。本地题库检索（毫秒级）也叫
  /// searching，写「读屏中」会让用户以为正在联网等大模型 —— 其实根本没碰
  /// 网络。真正读屏由进度横幅的「正在识别题目…／正在请求大模型…」表达。
  static String similarityPillText(int? percent,
      {required bool hit, bool searching = false}) {
    if (searching) {
      return '检索中';
    }
    if (!hit || percent == null) {
      return '未命中';
    }
    return '$percent%';
  }

  /// 胶囊品牌色（随状态变化，让用户扫一眼就知道结果好坏）。
  /// 返回 ARGB 十六进制字符串，Kotlin 侧直接 `Color.parseColor`。
  static String similarityPillColor(int? percent,
      {required bool hit, bool searching = false}) {
    if (searching) {
      return '#F59E0B'; // 琥珀：与读屏进度条同色，表示进行中
    }
    if (!hit || percent == null) {
      return '#98A2B3'; // 中性灰：无结果
    }
    return '#12B76A'; // 绿：命中
  }

  static int _searchGeneration = 0;
  static String _activeQuestionFingerprint = '';

  /// 当前在飞的读屏请求所属题干（纯题干指纹）。空串 = 没有在飞。
  static String _visionInFlightStem = '';

  /// 最近一次**读屏成功**的题干与时刻。
  ///
  /// 真机 2026-11-17 21:05 截图实录：过程区已经写着「④ 识别成功，用时 15108ms」，
  /// 结论区却是「未搜到答案。点右上角紫色 AI 按钮，用 AI 联网搜题。」——
  /// 因为读屏这条链慢（15s），期间/之后总有另一条搜索流程跑完并推送**通用未命中**，
  /// 把刚拿到的答案盖掉。所以：同一道题刚命中过读屏，就不许再报「未搜到」。
  static String _lastVisionHitStem = '';
  static DateTime? _lastVisionHitAt;

  /// 读屏命中后的「不许被通用未命中覆盖」保护窗口。
  static const Duration visionHitPaintGuard = Duration(seconds: 30);

  /// 未命中/失败提示的**保底停留**窗口。
  ///
  /// 用户 2026-11-18 报障：「AI 读屏不成功时提示闪烁一下就没了，太快了看不清」。
  /// 真因不是提示没画出来，而是**画完立刻被下一轮 `searching` 推送清空**：
  /// 原生渲染遇到 `status=searching` 会无条件把正文置空（历史写法，为的是
  /// 「检索中不与标题三重复」），而失败后同一道题还留在屏幕上 ⇒ 下一拍扫描
  /// 又推一次 searching ⇒ 结论区被清空，用户看到的就是「闪一下」。
  ///
  /// 规则：同题的失败提示在 [missStickyWindow] 内不许被 searching 抹掉 ——
  /// 该次 searching 降级为 `retrying`（进度照常显示，正文保留上一条提示）。
  /// 换题（指纹不同）或窗口过期则一切照旧。
  static const Duration missStickyWindow = Duration(seconds: 6);
  static String _lastMissFingerprint = '';
  static String _lastMissAnswers = '';
  static DateTime? _lastMissAt;

  /// `_pushOverlay` 的漏斗变换：要不要把这次 searching 降级成 retrying。
  ///
  /// 纯函数（只读上面三个状态字段），便于单测直接钉行为。
  static ({String status, String answers}) _applyMissSticky(
    String status,
    String answers,
    String? fingerprint,
  ) {
    if (status != 'searching') return (status: status, answers: answers);
    final at = _lastMissAt;
    if (at == null || _lastMissAnswers.isEmpty) {
      return (status: status, answers: answers);
    }
    if (fingerprint == null || fingerprint.isEmpty) {
      return (status: status, answers: answers);
    }
    if (fingerprint != _lastMissFingerprint) {
      return (status: status, answers: answers);
    }
    if (DateTime.now().difference(at) >= missStickyWindow) {
      return (status: status, answers: answers);
    }
    // 正文换成上一条失败提示：原生对 retrying **不清空**正文，提示就留住了。
    return (status: 'retrying', answers: _lastMissAnswers);
  }

  /// 单测接缝：直接观察漏斗变换的结果。
  @visibleForTesting
  static Map<String, String> debugApplyMissSticky(
    String status,
    String answers,
    String? fingerprint,
  ) {
    final r = _applyMissSticky(status, answers, fingerprint);
    return {'status': r.status, 'answers': r.answers};
  }

  /// 单测接缝：登记一条「刚展示过的失败提示」。
  @visibleForTesting
  static void debugRecordMiss(String fingerprint, String answers, {DateTime? at}) {
    _lastMissFingerprint = fingerprint;
    _lastMissAnswers = answers;
    _lastMissAt = at ?? DateTime.now();
  }

  /// 「本次读屏其实成功过，但结果因为换题被丢弃」的题干指纹。
  ///
  /// 用途只有一个：**别用「未搜到」骗人**。读屏成功、屏幕却出现未命中文案，
  /// 会让用户以为 AI 白跑了一趟（用户 2026-11-18 截图实证）。
  static String _discardedVisionStem = '';

  /// 本题是否属于「读屏已成功、只是归属变了」—— 命中即消费掉标记。
  static bool _consumeDiscardedVision(String fingerprint) {
    if (_discardedVisionStem.isEmpty) return false;
    if (_discardedVisionStem != QuizSearchPolicy.stemFingerprint(fingerprint)) {
      return false;
    }
    _discardedVisionStem = '';
    return true;
  }

  /// 单测接缝。
  @visibleForTesting
  static void debugSetDiscardedVisionStem(String stem) =>
      _discardedVisionStem = stem;

  /// 单测接缝。
  @visibleForTesting
  static bool debugConsumeDiscardedVision(String fingerprint) =>
      _consumeDiscardedVision(fingerprint);

  /// 记下「这道题读屏命中了」。
  static void _markVisionHit(String fingerprint) {
    final stem = QuizSearchPolicy.stemFingerprint(fingerprint);
    if (stem.isEmpty) return;
    _lastVisionHitStem = stem;
    _lastVisionHitAt = DateTime.now();
  }

  /// 这次的「未搜到/未命中」文案该不该**不画**。
  ///
  /// 两种情况都让路：
  ///   1. 同题还有一条读屏请求在飞 —— 答案马上就到，先别报未命中（文案会闪两次）；
  ///   2. 同题刚刚读屏命中过（[visionHitPaintGuard] 内）—— 不许把答案盖掉。
  static bool _missPaintBlocked(String fingerprint) {
    final stem = QuizSearchPolicy.stemFingerprint(fingerprint);
    if (stem.isEmpty) return false;
    if (_visionInFlightStem.isNotEmpty && stem == _visionInFlightStem) {
      QuizDiag.log(QuizDiagStage.result, '跳过未命中重绘：同题读屏仍在飞',
          fields: {'fp': stem.length > 16 ? '${stem.substring(0, 16)}…' : stem});
      return true;
    }
    final at = _lastVisionHitAt;
    if (at != null &&
        stem == _lastVisionHitStem &&
        DateTime.now().difference(at) < visionHitPaintGuard) {
      QuizDiag.log(QuizDiagStage.result, '跳过未命中重绘：同题刚读屏命中，别把答案盖掉',
          fields: {'ageMs': DateTime.now().difference(at).inMilliseconds});
      return true;
    }
    return false;
  }

  /// **所有**「未命中 / 失败」提示的唯一出口。
  ///
  /// 2026-11-18 审计：守卫原先只接在 2 条链路收尾处，其余 6 处 `status:'miss'` 推送
  /// 全部裸奔（OCR 失败 / 未授权 / 低置信度 / 未开启搜题方式…）。11-17 那个
  /// 「过程区写着识别成功、结论区却是未搜到」的故障在这些路径上还能复发。
  /// 收成一个出口之后，新增任何 miss 分支都不可能再绕过守卫。
  ///
  /// miss 态答案正文的「不变量」清洗器。
  ///
  /// 返回 `null` 表示原值合规、无需改动；返回非 null 表示原值看起来在
  /// **断言一个答案**（那是命中态才允许的事），必须换成标准未命中提示。
  ///
  /// 这条不变量是 2026-12-05 从真机事故反推出来的：
  /// 本地题库正确为 A，悬浮窗 miss 态却显示「答案：C」，而 C 是卷面上
  /// 「您选择」的字母 —— 有调用点把用户的选择当成答案塞进了 miss 分支。
  /// 不去猜是哪一个调用点，直接在唯一入口立规矩：
  /// **未命中态绝不允许给出答案。**
  @visibleForTesting
  static String? sanitizeMissAnswers(String answers) {
    final t = answers.trim();
    if (t.isEmpty) return null;

    // 整个正文就是个字母：直接当「没搜到答案」。
    if (t.length == 1 && RegExp(r'^[A-Ha-h]$').hasMatch(t)) {
      return _missStdText;
    }

    // 「答案…C」这种断言式文本（含「正确答案A」，含全角冒号）。
    // 注意 `(?![A-Za-z])`：`答案：Confidence` 不该被误判成字母 C。
    final assertion = RegExp(r'答案\s*[:：]?\s*[A-Ha-h](?![A-Za-z])');
    if (assertion.hasMatch(t)) {
      return _missStdText;
    }
    return null;
  }

  /// 卫兵替换用的标准未命中文案（与 visionMissHint 同源，避免两份措辞漂移）。
  static String get _missStdText => visionMissHint(isVisionRunning: false);

  /// 指纹只取前 8 位进日志：够定位，不至于把整串设备级哈希写进 logcat。
  static String _fpPrefix(String fingerprint) =>
      fingerprint.length <= 8 ? fingerprint : fingerprint.substring(0, 8);

  /// 日志裁剪：单行化 + 截断，避免脏串把日志刷爆（也避免把题干原文写进日志）。
  static String _clipForLog(String s) {
    final oneLine = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return oneLine.length <= 60 ? oneLine : '${oneLine.substring(0, 60)}…';
  }

  static Future<void> _pushMiss({
    required String fingerprint,
    required String question,
    required String answers,
    required QuizConfig config,
  }) async {
    if (_missPaintBlocked(fingerprint)) return;

    // ⚠️ 2026-12-05 第一分叉点必须留痕 + 脏数据拦截。
    //
    // 真机复现（两次以上记 12 分那题）：本地题库正确答案是 A，悬浮窗 miss 态
    // 却输出「答案：C」，而 C 正是卷面「您选择」的字母。同期徽章是灰的「未命中」。
    // 也就是说：**某个调用点把「用户选择」当成了答案 `answers` 推进来**。
    //
    // 这里不猜是哪一个调用点，直接在唯一入口上立不变量：
    //   miss 态（= 没搜到答案）绝不允许携带「答案：X」这种断言。
    // 命中就给一条标准未命中提示，并把原始值打进日志 —— 静默改写不留痕的话，
    // 「没触发 / 被拦下 / 写错了」三种故障长得一模一样（460 教训）。
    final sanitized = sanitizeMissAnswers(answers);
    if (sanitized != null) {
      debugPrint('[QUIZ][WARN] miss-answers-look-like-answer '
          'fp=${_fpPrefix(fingerprint)} raw=${_clipForLog(answers)}');
      answers = sanitized;
    }

    // 记下来：这条提示接下来 6 秒内不许被同题的 searching 清空（见 _applyMissSticky）。
    _lastMissFingerprint = fingerprint;
    _lastMissAnswers = answers;
    _lastMissAt = DateTime.now();
    // ⚠️ 2026-11-30：同时登记「终结态」。这条提示意味着本次尝试彻底没答案，
    // 自动扫描再扫到同一题时必须冷却，否则会陷入
    //   searching → 拒绝(解释) → 读屏 7.3s → miss → 自动扫描 → retrying → 循环
    // （真机徽章「重试中 → 未命中 → 重试中」反复闪的直接原因）。
    _searchPolicy.recordTerminalFailure(stem: fingerprint, options: const []);
    await _pushOverlay(
      question: question,
      answers: answers,
      displayMode: config.displayMode,
      status: 'miss',
      fingerprint: fingerprint,
    );
  }

  /// 无障碍读到的这段文字，是否已经是**可用于题库匹配的真实题目**。
  ///
  /// ⚠️ 2026-11-30 真机 20:41：用户「我没有使用 OCR，一直用的无障碍读屏」，
  /// 但屏幕长时间挂着「OCR 兜底识别中…」。
  ///
  /// 根因是 OCR 兜底只判 `config.ocrSearch` 开关，不判「这题是不是无障碍已经
  /// 读到了」。OCR 的价值恰恰是**无障碍给不出文字时**的兜底；无障碍已经给出
  /// 结构化题干时再走一遍「截图 → 上传 → 等网络」，只是白白让用户看着
  /// 「识别中」干等，还会因为 OCR 更慢/更差把题搜得更糟。
  ///
  /// 判据（宁严勿宽：误判成「不是题」只会退回 OCR，不至于错答）：
  ///   · 能解析出非空题干；
  ///   · 且（选项 ≥2 项，或题干长度 ≥8 —— 判断题没有选项）。
  @visibleForTesting
  static bool looksLikeRealQuestion(String raw) {
    if (OcrQuizParser.hasNoQuestionCandidate(raw)) return false;
    final parsed = OcrQuizParser.parse(raw);
    final q = parsed.question.trim();
    if (q.isEmpty) return false;
    if (parsed.options.length >= 2) return true;
    if (q.length >= 8) return true;
    return false;
  }

  /// 单测接缝：直接问「这次未命中文案会不会被拦」。
  @visibleForTesting
  static bool debugMissPaintBlocked(String fingerprint) => _missPaintBlocked(fingerprint);

  /// 单测接缝：暴露悬浮窗答案正文的生成结果。
  ///
  /// 2026-11-29 事故（悬浮窗显示「答案：正确」，实际正确答案是「错误」）
  /// 必须能被单测锁住，否则同类问题会在改兜底逻辑时静默复发。
  @visibleForTesting
  static String debugOverlayTextForAnswer(QuizAnswer answer) =>
      _overlayTextForAnswer(answer);

  /// 单测接缝：模拟一次读屏命中。
  @visibleForTesting
  static void debugMarkVisionHit(String fingerprint) => _markVisionHit(fingerprint);

  /// 单测接缝：清空命中/在飞状态。
  @visibleForTesting
  static void debugResetVisionState() {
    _discardedVisionStem = '';
    _lastMissFingerprint = '';
    _lastMissAnswers = '';
    _lastMissAt = null;
    _lastVisionHitStem = '';
    _lastVisionHitAt = null;
    _visionInFlightStem = '';
  }

  /// 高质量命中才短路同题刷新；半题/低分命中允许选项补齐后纠错。
  static final QuizSearchPolicy _searchPolicy = QuizSearchPolicy();
  static Timer? _captureDebounce;

  /// 题目指纹：题干优先，去掉空白/题号/选项行，避免选项逐步加载时误判新题。
  /// 由 OCR 原始文本推导「搜索指纹/题干」。
  ///
  /// 可见性放开（原 `_questionFingerprint`）仅为让单测直接覆盖真实实现，
  /// 避免测试里复制一份等价逻辑导致口径漂移（历史缺陷：同类逻辑散落多处）。
  @visibleForTesting
  static String questionFingerprint(String raw) => _questionFingerprint(raw);

  static String _questionFingerprint(String raw) {
    final parsed = OcrQuizParser.parse(raw);
    var q = parsed.question.trim();
    if (q.isEmpty) {
      // 真机 1.18.9 (232) 日志（2026-09-12T21:19:20~21:19:28）暴露的真根因：
      // 用户答完题后 App 跳到「解析页」，采集抓到该帧。此时屏幕上**没有题干**，
      // 解析器已正确判空；但原兜底会取「第一个非选项行」→ 拿到「本题技巧」
      // 这类页面区块标记，产出 fp=本题技巧 去全量检索：必然不中，
      // 且把假指纹写进节流状态（日志里 THROTTLE 指纹不匹配 attempt=51 now=4）。
      //
      // 正确语义：整帧只剩解析页结构文字时，**放弃本次检索**，返回空指纹，
      // 由调用方（_runSearch 的 fingerprint.isEmpty 分支）静默跳过。
      // 宁可不搜，也不要拿假题干去搜 —— 假题干只会污染状态并误导后续判断。
      if (OcrQuizParser.hasNoQuestionCandidate(raw)) return '';
      q = OcrQuizParser.firstQuestionCandidateLine(raw);
    }
    if (q.isEmpty) return '';
    return QuizBankTextNormalizer.cleanForMatch(q);
  }

  /// 「这次请求还算不算当前这题」的唯一判据。
  ///
  /// ⚠️ 2026-11-17 真机报障「一直读屏闪烁不出答案」的根因就在这个函数里：
  /// 以前是 `fingerprint == _activeQuestionFingerprint` 的**字面量**比较，而
  /// 传进来的 requestFingerprint 带 `|image:<dHash>` 后缀（切题身份用）。dHash
  /// 会随屏幕任何视觉变化而变，**包括我们自己的悬浮窗刚画出来的答案与进度**。
  /// 于是读屏在飞行中（实测 1.5~10.5s；后端日志 `quiz-vision upstream=200
  /// bytes≈560` 证明答案每次真的拿到了）时，自动捕获再抓一屏、dHash 变了 ⇒
  /// 判成「换题」⇒ generation 自增 ⇒ 回来的答案被静默丢弃、悬浮窗重画成
  /// 「检索中」⇒ 用户看到的就是**一直闪、始终没有答案**。
  ///
  /// 题目身份只能是**纯题干**（[QuizSearchPolicy.stemFingerprint] 就是为此存在），
  /// 题图 dHash 只用于消歧，不参与「是否换题」。
  static bool _isCurrentRequest(int generation, String fingerprint) {
    if (generation != _searchGeneration) return false;
    return QuizSearchPolicy.sameStemIdentity(fingerprint, _activeQuestionFingerprint);
  }

  /// 读屏结果是「同一道题」的结果吗？
  ///
  /// 与 [_isCurrentRequest] 只差一条：**不要求 generation 相等**。
  /// 读屏是付费且慢的请求，只要问的还是同一道题，答案就该上屏；
  /// 「期间又抓了一屏」不是否定它的理由（这正是上面那个 bug 的另一半）。
  static bool _acceptVisionResult(int generation, String fingerprint) {
    if (_isCurrentRequest(generation, fingerprint)) return true;
    final same = QuizSearchPolicy.sameStemIdentity(
        fingerprint, _activeQuestionFingerprint);
    QuizDiag.log(
      QuizDiagStage.result,
      same ? '读屏结果救回：仍是同一道题（generation 漂移，答案照常上屏）' : '读屏结果丢弃：题干已变',
      fields: {'gen': generation, 'curGen': _searchGeneration},
      level: same ? LogLevel.info : LogLevel.warn,
    );
    return same;
  }

  /// 新题第一时间废弃旧答案，考试模式会显示「新题 · 检索中」。
  static Future<void> _showNewQuestionSearching(
    String question,
    QuizConfig config,
  ) {
    // 新题开始检索 → 先清掉上一题的 AI 作答过程，避免串题（用户会以为
    // 过程属于当前这题）。若本次走 AI 搜题，quiz_engine 随后会重新推送。
    AiProcessBridge.clear();
    return _pushOverlay(
      question: question,
      answers: '新题 · 检索中…',
      displayMode: config.displayMode,
      status: 'searching',
      isSearching: true,
      answerKey: '',
      matchIndex: 0,
      matchCount: 1,
      answersList: const [],
    );
  }

  /// 该次请求是否应当跳过（节流）。委托给 QuizSearchPolicy（单一事实源）。
  ///
  /// 原先只有 `shouldSuppressThrottled`，它只拦截「已有成功结果」的完全重复请求；
  /// 首次请求失败/未完成时必须放行，否则冷启动时题库未加载完的首搜会连同紧随的
  /// 重试一起被吞掉，悬浮窗永久停在「检索中」——这正是「第一题一直不出答案」的根因。
  ///
  /// ⚠️ 2026-11-30：新增「终结态冷却」。原来只有 `shouldSuppressThrottled`，
  /// 而它在 `!_attemptSucceeded` 时无条件放行 —— 对「本地拒绝作答 + 读屏也失败」
  /// 这类**永远不会成功**的题完全失效，于是自动扫描每一次都全量重跑：
  ///
  ///   searching → 拒绝(解释) → 7.3s 读屏 → miss → 自动扫描 → retrying → 循环
  ///
  /// 真机表现就是徽章「重试中 → 未命中 → 重试中」反复闪（19:01 截图）。
  ///
  /// 现在同题终结后进 20s 冷却，冷却内直接跳过（悬浮窗保留现有结论）。
  ///
  static bool _shouldSkipDuplicateSearch(
    String question,
    String method,
    List<String> probeOptions, {
    /// 是否为**用户主动点击**触发的检索。
    ///
    /// ⚠️ 2026-11-30 二次修正（1.21.76+433 仍循环）：不能靠 `method` 名字判断。
    /// 真机日志证明 `searchWithProbeText`（原生的试捕/自动捕获继续搜）会转调
    /// `manualSearch`，于是 method 同样是 'manualSearch'。上一版在这个白名单里
    /// `clearTerminalFailure()`，等于**每拍都主动把冷却清掉** —— 冷却写了也白写，
    /// 日志里 `recordTerminalFailure cooldownS=20` 与紧接的下一轮检索交替出现。
    ///
    /// 所以判定权交给调用方：只有用户在悬浮窗/App 里**真的点了**按钮，
    /// 才是「明确想再试一次」，才允许清冷却并放行。
    bool userInitiated = false,
  }) {
    if (userInitiated) {
      _searchPolicy.clearTerminalFailure();
      return false;
    }
    if (_searchPolicy.inTerminalCooldown(
      stem: question,
      options: probeOptions,
    )) {
      QuizDiag.log(QuizDiagStage.throttle, '跳过：同题仍在终结态冷却窗口内',
          fields: {'cooldownS': QuizSearchPolicy.terminalCooldown.inSeconds});
      return true;
    }
    return _searchPolicy.shouldSuppressThrottled(
      stem: question,
      options: probeOptions,
    );
  }

  /// 把一次搜索结果组装成悬浮窗内容并推送 —— **成功结果的唯一出口**。
  ///
  /// 2026-11-18 审计 P1-1：这段组装原本在 5 处各写一遍，而且已经漂移：
  ///   · 文本题库路径少了 `imageQuestion`（同题干爆炸）分支；
  ///   · 手动读屏路径同样少了 `imageQuestion`，也没走平台超时预算；
  ///   · 有一条分支在一次调用里把 `_answersListForOverlay` 算了 5 遍（每次都重算
  ///     列表与去重，纯浪费）;
  ///   · debugCapture 的拼接只有一处有，其余路径开了调试也看不见原文。
  /// 漂移的后果不是"代码丑"，而是**同类 bug 改一处漏三条路径** ——
  /// 11-17（dHash 污染题目身份）与 11-18（未命中盖掉答案）两次报障都是这个形状。
  ///
  /// 参数 [question] 是**要显示在悬浮窗上的题干**（调用方决定用捕获文本还是
  /// 模型回填的题干）；[result] 须为 `isSuccess` 的结果，失败请走 `_pushMiss`。
  static Future<void> pushResultOverlay(
    QuizResult result, {
    required String question,
    required QuizConfig config,
  }) async {
    assert(result.isSuccess, 'pushResultOverlay 只用于成功结果；失败走 _pushMiss');
    // 只算一次：下面所有分支共用（原实现在一处算了 5 遍）。
    final list = _answersListForOverlay(result);
    final ambiguity = overlayDecisionForResult(result, list);
    // 歧义（多个同分候选）与同题干爆炸（标志图题）是两种**不同**的态：
    // 前者端出候选让用户挑，后者任何候选都是随机误导 ⇒ 只提示「对照题图作答」。
    final ambiguousText = ambiguity.status == 'ambiguous'
        ? ambiguousCandidatesForOverlay(
            result,
            cause: ambiguity.ambiguousCause,
            confidence: ambiguity.confidence,
          )
        : null;
    final imageQuestionText = ambiguity.status == 'imageQuestion'
        ? imageQuestionOverlayBody(result)
        : null;
    final overlayList = imageQuestionText != null
        ? <String>[imageQuestionText]
        : ambiguousText == null
            ? list
            : <String>[ambiguousText];
    var overlayAnswers = imageQuestionText ??
        ambiguousText ??
        (overlayList.isNotEmpty
            ? _withSimilarityMarker(overlayList.first, result)
            : _withSimilarityMarker(_formatResultForOverlay(result), result));
    // 「识别成功、没出答案」（用户 2026-11-18 报障）的兜底：
    // 过程区已经写了「④ 识别成功」，结论区却可能是空白 —— 只要正文去掉隐藏
    // 相似度 marker 后为空，用户看到的就是**没有任何文字**，屏幕上只剩一个
    // 状态徽章。**命中态绝不允许渲染空白**，宁可明说「没解析出答案」。
    final visibleText = overlayAnswers
        .replaceAll(RegExp(r'\s*\[\[SIM:\d{1,3}]]'), '')
        .trim();
    var resultStatus = ambiguity.status;
    if (visibleText.isEmpty) {
      QuizDiag.warn(
        QuizDiagStage.result,
        '命中但正文为空：改为可读提示（不渲染空白）',
        fields: {
          'answers': result.answers.length,
          'list': overlayList.length,
          'firstAnswer': result.answers.first.correctAnswer,
          'firstTextLen': result.answers.first.text.length,
        },
      );
      overlayAnswers = 'AI 已识别这道题，但没解析出可读答案。点右上角 AI 重试，或手动录入。';
      resultStatus = 'miss';
    }
    await _pushOverlay(
      question: question,
      answers: config.debugCapture
          ? '$overlayAnswers\n\n--- 调试捕获文本 ---\n${_formatDebugCapture(question)}'
          : overlayAnswers,
      displayMode: config.displayMode,
      status: resultStatus,
      answerKey: resultStatus == 'miss' ? null : ambiguity.answerKey,
      similarity: _similarityForResult(result),
      matchIndex: 0,
      matchCount: overlayList.isNotEmpty
          ? overlayList.length
          : result.answers.length.clamp(1, 9),
      answersList: overlayList,
    );
  }

  static Future<void> _pushOverlay({
    required String question,
    required String answers,
    required String displayMode,
    required String status,
    String? answerKey,
    int? similarity,
    int matchIndex = 0,
    int matchCount = 1,
    bool isSearching = false,
    List<String>? answersList,
    String? fingerprint,
  }) {
    // 失败提示保底停留：同题 6 秒内的 searching 降级成 retrying（正文不置空）。
    final sticky = _applyMissSticky(status, answers, fingerprint);
    return updateOverlayContent(
      question: question,
      answers: sticky.answers,
      isSearching: isSearching,
      displayMode: displayMode,
      status: sticky.status,
      answerKey: answerKey,
      similarity: similarity,
      matchIndex: matchIndex,
      matchCount: matchCount,
      answersList: answersList,
    );
  }

  /// 查题库里同题干的已知答案（归一化），供 AI 答案交叉验证。
  ///
  /// 用引擎 `search` 而不是 `QuizBankStorage.loadAll()`：
  ///   · 引擎带题干索引与缓存，单次 1~10ms；loadAll 要读 3461 条；
  ///   · 引擎的 `answers` 已是"题库认为的答案"，口径和本地搜索一致。
  ///
  /// ⚠️ 这里**不关心引擎是否"命中"**，只关心它给出哪些答案：
  /// 引擎因互斥/爆炸而 [QuizResult.refused] 时答案在 `refusedAnswers` 里，
  /// 那正是我们要的信息 —— 题库自己没定论，AI 也不能替它定。
  ///
  /// 返回空列表 = 题库没有这题（新题）。
  static Future<List<String>> _lookupBankAnswers(
    String stem, {
    List<String> probeOptions = const [],
  }) async {
    final trimmed = stem.trim();
    if (trimmed.isEmpty) return const [];
    try {
      final engine =
          _engineForAutoSearch ??= QuizEngine(config: await loadConfig());
      final result = await engine.search(trimmed, probeOptions: probeOptions);
      // ⚠️ 2026-12-04（459 修 Bug 5）：**不把 refusedAnswers 混进来**。
      //
      // 旧实现：
      //   {...result.answers, ...result.refusedAnswers}
      // 但 `refusedAnswers` 是**题库自相矛盾的互斥候选**——它正是
      // 「题库无法定论」的证据，不是"题库答案"。
      // 混进来会恒使 `distinct.length > 1` ⇒ 一律 reject。
      //
      // 对标志图题（225 个互斥答案）碰巧结论相同（本来就该 reject），
      // 但语义错了：这类题应当由「refused ⇒ 单独判 reject」处理，
      // 而不是靠"答案集合恰好大于 1"蒙对。
      //
      // 现在：只取 `result.answers`（引擎认为可采信的候选）。
      // `result.refused` 为真时直接返回空集合 —— 让 decide 走
      // needsConfirm（新题语义），而不是误判成"题库有互斥答案"。
      if (result.refused && result.answers.isEmpty) {
        return const [];
      }
      final answers = <String>{
        ...result.answers.map((a) => a.correctAnswer),
      };
      return answers
          .map((a) => QuizBankTextNormalizer.normalizeOption(a))
          .where((a) => a.isNotEmpty)
          .toList();
    } catch (_) {
      // 查询失败 ⇒ 当新题处理（needsConfirm，不静默写），安全侧倾斜
      return const [];
    }
  }

  /// 学习入库的闸门与落库。
  ///
  /// ⚠️ 2026-12-01 用户需求原话：
  ///   「答对的题会自动跳到下一道题继续作答，只有答错了会停留到这道题，
  ///     然后把这道题正确的题目信息及答案存入本地题库，如果有相同题目的题
  ///     就把答案更新帮我覆盖服务端，如果是新题就追加更新题库」
  ///
  /// 用户选定：**先入本地库 + 弹一次确认，确认后才推服务端**。
  /// 所以这里只写本地 + 进待确认队列，绝不直接发网络请求。
  ///
  /// 三道闸门（任一不满足就静默返回，不写任何数据）：
  ///   ① `config.learnOnWrong` 没开 → 什么都不做（默认关）
  ///   ② 原始文本为空 → 判不出对错（原生没带 raw 的旧版本）
  ///   ③ `readback` 判不出对错且没开 `learnFromAnswerOnly` → 不入库
  ///
  /// ⚠️ 2026-12-03 新增第 ④ 条来源：[visionResult]。
  ///
  /// 用户 21:27 自检日志（考试模式 26/100）暴露：**考试模式页面根本不显示答案**。
  /// 截图实证：选项 A 正确 / B 错误只是两个普通圆圈，无任何对错标记；
  /// 屏上的「答案：B」是我们自己的紫色浮窗画的。于是：
  ///
  /// ```
  /// PARSE ... answer=(空) sawOpt=true
  /// RESULT 学习入库：跳过 verdict=unknown reason=没读到「答案：」行
  /// ```
  ///
  /// 用户答的每一道题都在这里退出，待确认永远不涨（"答了很多新题还是两道"）。
  /// 而 AI 读屏**已经算出答案**，只是没交给学习链路。
  ///
  /// 现在：读不到答案时，用 AI 答案经 [VisionAnswerAdoption] 闸门判定后兜底。
  /// 采信规则见该类的文档（题库一致才写、冲突/多答案/新题都不静默写）。
  static Future<void> _maybeLearnFromCapture(
    String question,
    String rawText, {
    QuizResult? visionResult,
  }) async {
    try {
      // ⚠️ 这里不能缓存配置：用户在设置页改了开关应立即生效，
      // 缓存反而会出现「开了但没生效」的假象（历史踩过）。
      final config = await loadConfig();
      // ⚠️ 2026-12-05（460）：**这一行以前是静默 return，是本轮最大的坑**。
      //
      // 真机日志（16:51）里读屏连续成功三次（answer=A / B），题库 3698 题
      // 一条都没涨，而日志里**完全看不到学习链路说过一句话** ——
      // 因为 `learnOnWrong` 默认 false，这里第一行就把整条链路掐掉了。
      //
      // `QuizLearnRecorder.record` 全项目只有这一个调用点，
      // 关掉它等于「自动学习」这个功能完全不存在，且用户无从察觉：
      // 自检页从头到尾没有一行显示这个开关。
      //
      // 教训：**链路的第一个分叉点必须留痕**。静默 return 会让
      // "没触发 / 被拦下 / 逻辑写错" 三种完全不同的故障看起来一模一样。
      if (!config.learnOnWrong) {
        QuizDiag.log(
          QuizDiagStage.result,
          '学习跳过：未开启「答错自动记录」',
          fields: {
            'fp': _questionFingerprint(question),
            'hint': '设置 → 答题助手 → 答错时自动记录',
          },
        );
        return;
      }
      if (question.trim().isEmpty) return;
      if (rawText.trim().isEmpty) {
        // 老版本原生不传 raw：说明这次捕获拿不到「答案：」「您选择」，
        // 判不出对错，宁可跳过也不猜。
        QuizDiag.log(
          QuizDiagStage.result,
          '学习入库跳过：未收到原始读屏文本',
          fields: {'qLen': question.length},
          level: LogLevel.info,
        );
        return;
      }

      // 卷面选项：从已解析的题干里再抽一次（捕获 payload 已含选项）
      final parsed = OcrQuizParser.parse(question);
      // ⚠️ 2026-12-05（460）：**卷面抽不到选项时，必须借 AI 返回的选项**。
      //
      // 真机日志（16:51）里每一行都是：
      //   PARSE parsed rawLines=1 ... opts=0 answer=(空) sawOpt=false
      //
      // 考卷/考试模式下选项是画在 Canvas 上的，无障碍层读不到 ⇒
      // `parsed.options` 为空 ⇒ `resolveAnswerText('A', [])` 无从映射
      // ⇒ AI 回的裸字母 "A" 原样进库（或直接 reject）。
      //
      // 459 修「字母要先映射成选项正文」时假设了 options 非空，
      // 这个假设在考试模式下不成立 —— 所以那个修复实际没生效。
      //
      // AI 的 options 是视觉模型看图读出来的，比无障碍层可靠得多，
      // 而且 `_visionResultToQuizResult` 已经解析好放在 `answers[0].options`。
      final visionOptions = visionResult?.answers.isNotEmpty == true
          ? visionResult!.answers.first.options
          : const <String>[];
      final options = parsed.options.isNotEmpty
          ? parsed.options
          : visionOptions;
      if (parsed.options.isEmpty && visionOptions.isNotEmpty) {
        QuizDiag.log(
          QuizDiagStage.result,
          '学习：卷面选项为空，改用 AI 视觉选项',
          fields: {'n': '${visionOptions.length}'},
        );
      }
      var readback = QuizAnswerReadbackParser.parse(
        rawText,
        options: options,
      );

      // ---------- AI 答案兜底（考试模式唯一出路）----------
      //
      // ⚠️ 2026-12-03（455）：考试模式下卷面不显示答案，`readback.correctText`
      // 恒为空 ⇒ verdict=unknown ⇒ 下面 record() 直接返回 skipped，
      // 用户答的题全部白费（这就是「待确认一直 2 条」的真根因）。
      //
      // AI 读屏已经算出答案，这里经 VisionAnswerAdoption 闸门判定：
      //   · 题库答案与 AI 一致  ⇒ adopt（题库已有，用 AI 答案核对）
      //   · 冲突 / 题库多互斥答案 / AI 置信度低 ⇒ reject，跳过
      //   · 新题（题库没有）⇒ needsConfirm，**进待确认让人看一眼**
      String? adoptedAnswer;
      var adoptNeedsConfirm = false;
      if (readback.correctText.trim().isEmpty && visionResult != null) {
        final ai = VisionAnswerAdoption.fromResult(visionResult);
        if (ai != null) {
          // 用引擎查题库已知答案（它已带缓存，比 loadAll 快）。
          // 引擎的 result.answers 就是题库候选；refusedAnswers 是互斥候选。
          final engineResult = await _lookupBankAnswers(
            parsed.question.trim().isNotEmpty
                ? parsed.question.trim()
                : question,
            probeOptions: options,
          );
          // ⚠️ 2026-12-04（459 修 Bug 3）：先把 AI 的字母答案映射成选项正文。
          //
          // AI 常回裸字母（"A"），而 `decide` 拿它跟题库的**选项正文**比
          // （"3分"）⇒ 归一化后 "a" vs "3分" 仍不等 ⇒ 误判 reject。
          // `resolveAnswerText` 正是干这个的（字母 → 选项正文），
          // 映射不出来时退回原值，让 decide 按原文比对。
          final aiAnswerText = QuizLearnRecorder.resolveAnswerText(
            ai.text,
            options,
          ).trim();
          final verdict = VisionAnswerAdoption.decide(
            visionAnswer: aiAnswerText.isEmpty ? ai.text : aiAnswerText,
            visionConfidence: ai.confidence,
            bankAnswers: engineResult,
          );
          QuizDiag.log(
            QuizDiagStage.result,
            'AI 答案兜底判定：${verdict.name}',
            fields: {
              'ai': QuizDiag.snip(ai.text),
              'conf': ai.confidence.toStringAsFixed(2),
              'bank': engineResult.length,
            },
            level: LogLevel.info,
          );
          // ⚠️ 2026-12-03（455 修复）：原来这里只处理 adopt，
          // `needsConfirm` **一行代码都没有** —— 注释承诺「进待确认」，
          // 实际 `adoptedAnswer` 保持 null、readback 仍是空答案、
          // record() 提前返回 ⇒ 真正的新题一条都收不进来。
          //
          // 这正是用户「我答了很多新题了，为啥子还是两道」的最后一环：
          // 454 的闸门判对了（日志会写 needsConfirm），但判完就把结果扔了。
          //
          // ⚠️ 2026-12-04（459 修）：入库值必须用**映射后的正文**，不能用 ai.text。
          //
          // AI 常回裸字母 "A"，而 `record()` 里：
          //   final ans = resolveAnswerText(rawAnswer, opts);
          //   final matchedOption = opts.firstWhere((o) => _sameOption(o, ans), ...)
          // 传 "A" 进去时 resolveAnswerText 会再映射一次（能救回来），
          // 但若 AI 回的是 "A. 3分" 这种带前缀形态，映射结果不稳；
          // 而传映射好的正文（"3分"）是确定的。用确定的那个。
          final adoptedText =
              aiAnswerText.isEmpty ? ai.text : aiAnswerText;
          if (verdict == VisionAnswerVerdict.adopt) {
            adoptedAnswer = adoptedText;
          } else if (verdict == VisionAnswerVerdict.needsConfirm) {
            // 新题：题库没有可交叉验证的答案，只进待确认，不静默写。
            adoptedAnswer = adoptedText;
            adoptNeedsConfirm = true;
          }
        }
      }
      // 用 AI 答案补全 correctText。
      //
      // ⚠️ 2026-12-04（457，方案 B）：**只替换正确答案，不动 verdict/chosenText**。
      //
      // 旧实现（455）是整块重建：
      //   QuizAnswerReadback(verdict: adoptNeedsConfirm ? unknown : correct,
      //                      correctText: adoptedAnswer, chosenText: '')
      // 两个后果：
      //   1. `chosenText` 恒空 —— 非考试模式下用户「您选 B」这条最可靠的
      //      答错信号被丢掉，答错的知识点无从记录。
      //   2. `verdict` 被改写 —— 用户明明答错了（卷面有「回答错误」），
      //      这里置成 correct/unknown，`record()` 就走不到「改答案」分支，
      //      修错题库最关键的那条路断了。
      //
      // 正确语义：AI 答案只负责**填 correctText 这个空**，
      // 其余字段（verdict / chosenLetter / chosenText / evidence）全部沿用
      // 卷面解析结果 —— 那是比 AI 更可靠的信号（用户真的点了哪个选项）。
      //
      // 只有一种情况需要把 verdict 从 unknown 提升：
      //   卷面读不到答案（考试模式）且 AI 判定可采信 ⇒ 否则 record() 会因
      //   verdict=unknown 拒绝入库，AI 答案白算。
      if (adoptedAnswer != null) {
        // adoptNeedsConfirm：新题，无交叉验证 ⇒ 保持 unknown（走"见答案即入库"）
        // 其余：卷面本来有答案 ⇒ 保留原 verdict（可能是 wrong，必须保留！）
        final keepOriginalVerdict =
            !adoptNeedsConfirm && readback.isKnown;
        readback = QuizAnswerReadback(
          verdict: keepOriginalVerdict ? readback.verdict : (adoptNeedsConfirm ? QuizAnswerVerdict.unknown : QuizAnswerVerdict.correct),
          correctText: adoptedAnswer,
          // ⚠️ 关键：保留用户选择，答错信号不能丢
          chosenLetter: readback.chosenLetter,
          chosenText: readback.chosenText,
          evidence: readback.evidence,
        );
        QuizDiag.log(
          QuizDiagStage.result,
          'AI 答案补全 correctText（保留卷面 verdict/chosen）',
          fields: {
            'verdict': readback.verdict.name,
            'kept': keepOriginalVerdict,
            'chosen': QuizDiag.snip(readback.chosenText),
          },
          level: LogLevel.info,
        );
      }

      // 补图：先把截图落盘，再交给记录器。
      //
      // ⚠️ 复用既有的 `QuizQuestionImageStore.persistBytes`（presentation 层）：
      // 它已经做了 sha256 + dHash + 内容寻址落盘，而且和「手动上传题图」
      // 走同一套，保证两条来源的指纹口径一致（能互相消歧）。
      //
      // 顺序上先做轻量判断再截图：每道题都截会让捕获明显变慢，
      // 只在"有答案 + 有选项"（即可能入库）时才截。
      QuizQuestionImage? savedImage;
      final worthCapturingImage =
          readback.correctText.trim().isNotEmpty && options.length >= 2;
      if (worthCapturingImage) {
        try {
          // ⚠️ 2026-12-03 改用 captureQuestionImageForLearning：
          // 老代码直接调 captureImageRegionScreenshot，它依赖**手动框选的题图区域**，
          // 没框选就返回 null ⇒ 补图长期静默失败（题库 946 条看图题一直没图）。
          // 新入口在没框选时自动截识别区域再裁出图块，覆盖率才上得去。
          final shot = await captureQuestionImageForLearning();
          final bytes = shot?.bytes;
          if (bytes != null && bytes.isNotEmpty) {
            savedImage = await QuizQuestionImageStore.persistBytes(
              Uint8List.fromList(bytes),
            );
          }
        } catch (_) {
          // 补图失败不影响文字入库
        }
      }

      final outcome = await QuizLearnRecorder.record(
        question: parsed.question.trim().isNotEmpty
            ? parsed.question.trim()
            : question,
        options: options,
        readback: readback,
        questionType: parsed.questionType,
        // ⚠️ 2026-12-03（455）：`adoptNeedsConfirm` 为真时必须放开这个开关。
        //
        // 考试模式永远拿不到「答对/答错」信号（卷面不显示答案），
        // 所以"非答错需要显式允许"这道门槛对考试模式是死路：
        // 用户默认 `learnFromAnswerOnly=false`，新题会在 record() 第 279 行
        // 被拦掉，一条都进不来。
        //
        // 语义上没有放松安全性：放开后走的是「见答案即入库」分支，
        // 而这条路**只收新题**（题库已有同题时 452 的 alreadyKnown 会早退），
        // 且新题一律进待确认由用户过目才推送。真正防脏数据的是
        // VisionAnswerAdoption 的交叉验证闸门，不是这个开关。
        allowWhenNotWrong:
            config.learnFromAnswerOnly || adoptNeedsConfirm,
        analysis: parsed.analysis,
        imagePath: savedImage?.path,
        imageSha256: savedImage?.sha256,
        imagePerceptualHash: savedImage?.perceptualHash,
      );

      QuizDiag.log(
        QuizDiagStage.result,
        '学习入库：${outcome.label}',
        fields: {
          'kind': outcome.kind.name,
          'verdict': readback.verdict.name,
          'qLen': question.length,
          'opts': options.length,
          'reason': outcome.reason,
        },
        level: outcome.wrote ? LogLevel.info : LogLevel.info,
      );

      if (outcome.wrote) {
        // 进待确认队列：用户确认后才推服务端（用户选定的策略）。
        await QuizLearnPendingStore.add(outcome);
      }
    } catch (e) {
      // 学习失败绝不能影响搜题主流程
      QuizDiag.log(
        QuizDiagStage.result,
        '学习入库异常（已忽略）',
        fields: {'err': e.toString().split('\n').first},
        level: LogLevel.warn,
      );
    }
  }

  static Future<void> _handleCapturedQuestion(
    String question,
    String method, {
    String rawForLearning = '',
  }) async {
    final captured = question.trim();
    if (captured.isEmpty) {
      // ⚠️ 2026-11-29 真机事故根因之一：这里原来是 `return;`
      //    —— 读屏抓不到题干时**静默返回**，悬浮窗什么都不改，
      //    于是继续显示**上一道题的答案**。
      //
      // 现场：用户在解析页翻到新题（已持有小型自动挡汽车驾驶证…增加
      // 小型汽车准驾车型后的12个月为实习期），正确答案「错误」；
      // 但悬浮窗还挂着上一题的「答案：正确」→ 用户照它选，答错。
      //
      // 空题必须**主动清掉旧答案**并说明原因，绝不能留着上题的答案冒充本题。
      // 'searching' 状态在原生层会清空正文区，所以先推它再推说明。
      QuizDiag.warn(
        QuizDiagStage.result,
        '读屏未取到题干：清掉旧答案，避免留下上一题的答案',
        fields: {'method': method},
      );
      final config = await loadConfig();
      await _pushOverlay(
        question: '',
        answers: '未读取到题目\n(当前屏幕可能停留在解析页/已答题页，'
            '请翻到题目再试)',
        displayMode: config.displayMode,
        status: 'miss',
        fingerprint: '',
        answersList: const [],
      );
      return;
    }
    final config = await loadConfig();
    if (!config.enabled && method != 'manualSearch') return;
    final denial = await PluginGate.denial(
      PluginIds.quizAnswer,
      feature: PluginFeature.search,
    );
    if (denial != null) {
      if (method == 'manualSearch') {
        await updateOverlayContent(
          question: captured,
          answers: denial,
          isSearching: false,
          displayMode: config.displayMode,
        );
      }
      return;
    }

    final shouldSearch = method == 'manualSearch' || config.autoSearch;
    if (!shouldSearch) {
      await updateOverlayContent(
        question: captured,
        answers: '已捕获题目，自动搜题已关闭',
        isSearching: false,
        displayMode: config.displayMode,
      );
      return;
    }

    final fingerprint = _questionFingerprint(captured);
    if (fingerprint.isEmpty) return;
    final parsedCapture = OcrQuizParser.parse(captured);
    final captureOptions = parsedCapture.options;
    // 图片题常有相同题干和选项，切题身份必须包含当前题图指纹。
    // 捕获入口强制刷新一次，避免快速翻题复用上一题的短时缓存。
    invalidateImageRegionHashCache();
    final capturedImageHash = await _captureImageHashForDisambiguation(config);
    final requestFingerprint = capturedImageHash == null
        ? fingerprint
        : '$fingerprint|image:$capturedImageHash';
    // 同题的可靠命中才抑制刷新；选项补齐/变化、题图变化与手动刷新允许纠错。
    //
    // 真机 1.18.15 (238) 录屏（2026-09-13 11:55）修「回滑就识别不出来」：
    // 用户回滑到一道**曾命中并锁定**的题时，shouldSuppress 返回 true 并直接
    // return —— 但此刻悬浮窗里装的可能是**后一题**的答案（录屏实证：屏幕题干
    // 是「图中地面标记表示」，悬浮窗却是「向侧滑的反方向转动方向盘适量修正」）。
    // 跳过检索可以，但**不能连重绘一起跳过**，否则悬浮窗永远停在别题答案上。
    //
    // 语义修正：节流省的是"重新检索"（算力），不是"重绘"（画面正确性）。
    // 回滑到已锁定题时，走一次重绘 —— 该题在本题库命中（日志实测 7ms、src=localBank），
    // 代价可忽略，换来画面与题干始终一致。
    final isRecapture = _searchPolicy.shouldRedrawOnRecapture(
      stem: fingerprint,
      options: captureOptions,
      imageHash: capturedImageHash,
    );
    if (_searchPolicy.shouldSuppress(
      stem: fingerprint,
      options: captureOptions,
      imageHash: capturedImageHash,
      manualRefresh: method == 'manualSearch',
    )) {
      if (!isRecapture) return;
      // 回滑重绘：绕过节流，把这一题自己的答案重新渲染（内部仍走题库本地命中）。
      QuizDiag.log(QuizDiagStage.throttle, '回滑重绘：同题重复捕获，跳过检索但强制刷新画面');
    }
    // 换题判定用**纯题干**：悬浮窗自己重绘就会改变 dHash，字面量比较会把同一题
    // 判成新题 —— 每画一次就清空一次、判一次过期，那就是「闪烁」。
    final isNewQuestion = !QuizSearchPolicy.sameStemIdentity(
        requestFingerprint, _activeQuestionFingerprint);
    if (isNewQuestion) {
      // 新题立即让旧答案失效；任何旧请求回来都会因 generation 不一致被丢弃。
      _activeQuestionFingerprint = requestFingerprint;
      final generation = ++_searchGeneration;
      _captureDebounce?.cancel();
      await _showNewQuestionSearching(captured, config);
      // 等页面题干/选项稳定，避免翻题动画中抓到半截内容；远小于旧 900/1800ms 节流。
      _captureDebounce = Timer(const Duration(milliseconds: 240), () {
        _runSearch(
          question: captured,
          config: config,
          method: method,
          forceRedraw: isRecapture,
          probeOptions: captureOptions,
          imageHash: capturedImageHash,
          requestGeneration: generation,
          requestFingerprint: requestFingerprint,
          rawForLearning: rawForLearning,
        );
      });
      return;
    }

    // 同题内容变化（选项/解析渐进加载）不重新清答案，仍受重复保护。
    await _runSearch(
      question: captured,
      config: config,
      method: method,
      forceRedraw: isRecapture,
      probeOptions: captureOptions,
      imageHash: capturedImageHash,
      requestFingerprint: requestFingerprint,
      rawForLearning: rawForLearning,
    );
  }

  static void _recordSuccessfulResult({
    required String fingerprint,
    required List<String> probeOptions,
    required QuizResult result,
    String? imageHash,
  }) {
    // 命中即解除终结态冷却：这题已经有答案了，不该再被冷却拦住。
    _searchPolicy.clearTerminalFailure();
    final detail = result.answers.isEmpty ? '' : result.answers.first.text;
    final qScore =
        RegExp(r'相似度\s*[:：]?\s*(\d{1,3})').firstMatch(detail)?.group(1) ?? '0';
    final optionScore =
        RegExp(r'选项(?:决胜)?\s*(\d{1,3})%').firstMatch(detail)?.group(1) ?? '0';
    final source = result.source.contains('本地题库')
        ? QuizResultSource.localBank
        : result.source.contains('OCR')
        ? QuizResultSource.ocrLocalBank
        : QuizResultSource.externalApi;
    _searchPolicy.recordSuccess(
      stem: fingerprint,
      options: probeOptions,
      source: source,
      questionScore: (int.tryParse(qScore) ?? 0).clamp(0, 100).toInt(),
      optionScore: (int.tryParse(optionScore) ?? 0).clamp(0, 100).toInt(),
      imageHash: imageHash,
    );
  }

  /// 真正的搜题执行：按开关路由（无障碍文本 / OCR 截图），二者可并存。
  /// [probeOptions]：试捕解析出的选项，参与题库匹配与相似度计算。
  static Future<void> _runSearch({
    required String question,
    required QuizConfig config,
    required String method,
    bool fromOcr = false,
    bool forceRedraw = false,
    List<String> probeOptions = const [],
    String? imageHash,
    int? requestGeneration,
    String? requestFingerprint,
    /// 用户是否**主动点了**搜索/AI 按钮。
    ///
    /// ⚠️ 2026-11-30：只有这个标志才允许突破终结态冷却。不能看 `method` 名字 ——
    /// 原生试捕（`searchWithProbeText`）转调 `manualSearch` 时 method 也是
    /// 'manualSearch'，靠名字判断会让自动循环伪装成手动点击。
    bool userInitiated = false,

    /// 原始读屏文本（含「答案：」「您选择」行），供学习入库判定对错。
    ///
    /// ⚠️ 2026-12-03：AI 读屏回来后要补一次学习判定（考试模式卷面无答案），
    /// 那次判定需要原始文本才能判 verdict。自动捕获路径会带上来；
    /// 手动/试捕路径没有也正常（它们本来不跑学习链路）。
    String rawForLearning = '',
  }) async {
    final captured = question.trim();
    if (captured.isEmpty) {
      // 同 _handleCapturedQuestion：空题不能静默返回，否则会留着上一题答案。
      // 这里走 search 路径（试捕/手动），同样要清屏并说明。
      QuizDiag.warn(
        QuizDiagStage.result,
        '搜索入口题干为空：清掉旧答案',
        fields: {'opts': probeOptions.length},
      );
      final cfg = await loadConfig();
      await _pushOverlay(
        question: '',
        answers: '未读取到题目\n(当前屏幕可能停留在解析页/已答题页，'
            '请翻到题目再试)',
        displayMode: cfg.displayMode,
        status: 'miss',
        fingerprint: '',
        answersList: const [],
      );
      return;
    }
    final fingerprint = requestFingerprint ?? _questionFingerprint(captured);
    if (fingerprint.isEmpty) return;
    var generation = requestGeneration;
    if (generation == null) {
      // 手动/试捕入口也纳入版本控制，避免与自动捕获的旧请求串结果。
      if (fingerprint != _activeQuestionFingerprint) {
        _activeQuestionFingerprint = fingerprint;
        // B2: 切题时失效题图 dHash 缓存，防止跨题复用上一题的指纹。
        invalidateImageRegionHashCache();
        // 切题必须清掉上一题的来源排名/节流状态，否则上一题命中
        // localBank(rank=4) 后，新题更低秩的来源会被 canReplaceWith 拦掉，
        // 悬浮窗永远停在「检索中」（2026-09-12 三轮报障根因）。
        _searchPolicy.resetForNewQuestion();
        _searchGeneration++;
      }
      generation = _searchGeneration;
    }
    final currentGeneration = generation;
    if (!_isCurrentRequest(currentGeneration, fingerprint)) {
      return;
    }
    // ⚠️ 2026-11-30：终结态冷却必须**先于** forceRedraw 判定。
    //
    // forceRedraw 的本意是「重画已锁定的答案」，可终结态的题**没有锁定答案**
    // （它被拒绝了）—— 重画只会再跑一遍必然失败的全量检索。
    // 真机 19:33 日志里每拍都出现「score=40 / 拒绝 / recordTerminalFailure」三连，
    // 就是因为 forceRedraw 豁免绕过了冷却。
    if (!userInitiated &&
        _searchPolicy.inTerminalCooldown(
          stem: fingerprint,
          options: probeOptions,
        )) {
      QuizDiag.log(QuizDiagStage.throttle, '跳过：同题仍在终结态冷却窗口内',
          fields: {
            'cooldownS': QuizSearchPolicy.terminalCooldown.inSeconds,
            'forceRedraw': forceRedraw,
          });
      return;
    }
    // 回滑重绘必须绕过节流：本题已有锁定答案，节流会把它当"完全重复"吞掉，
    // 而此刻悬浮窗显示的可能正是别的题的答案。
    if (!forceRedraw && _shouldSkipDuplicateSearch(
          fingerprint,
          method,
          probeOptions,
          userInitiated: userInitiated,
        )) {
      return;
    }
    // 记录「本次即将发起」的请求。只有它产出成功结果后，窗口内的完全重复
    // 才会被节流；未成功时放行重试，避免首题卡在「检索中」。
    // 注意：与 `_recordSuccessfulResult` 必须传**同一个口径**的指纹
    // （都用 _questionFingerprint 的结果），否则两边归一化不同
    // （原始文本会带上 A./B. 选项行）会让节流判定恒不相等而彻底失效。
    _searchPolicy.recordAttempt(stem: fingerprint, options: probeOptions);

    // 题库结果要跨出 if (preferText) 作用域，供读屏兜底判断「这题是不是标志图题」。
    QuizResult? textPathResult;
    if (!fromOcr) {
      // 试捕 / 手动搜 / 无障碍捕获：有文本就先走题库（题干+选项）
      final preferText =
          method == 'manualSearch' ||
          method == 'searchWithProbeText' ||
          config.accessibilityCapture;
      if (preferText) {
        final optHint = probeOptions.isEmpty
            ? ''
            : '\n试捕选项 ${probeOptions.length} 个：${probeOptions.take(4).join(' / ')}';
        // 回滑重绘：本题答案已知，**不要**再闪一次"检索中" ——
        // 用户报障的观感正是"回滑后悬浮窗还停在检索中/别题答案"。直接复用本地命中结果。
        if (!forceRedraw) {
          await _pushOverlay(
            question: config.debugCapture ? '调试捕获：正在用下方文本搜题' : captured,
            answers: config.debugCapture
                ? '${_formatDebugCapture(captured)}$optHint\n\n正在搜题（题干+选项）...'
                : '正在搜题（题干+选项）...',
            displayMode: config.displayMode,
            status: 'searching',
            isSearching: true,
            fingerprint: requestFingerprint,
          );
        }
        final engine = _engineForAutoSearch ??= QuizEngine(config: config);
        engine.config = config;
        imageHash ??= await _captureImageHashForDisambiguation(config);
        if (!_isCurrentRequest(currentGeneration, fingerprint)) return;
        QuizDiag.log(QuizDiagStage.result, 'engine.search 发起',
            fields: {'fp': fingerprint, 'probeOpts': probeOptions.length});
        final sw = Stopwatch()..start();
        final result = await engine.search(
          captured,
          forceExternalSearch: method == 'manualSearch',
          probeOptions: probeOptions,
          imagePerceptualHash: imageHash,
        );
        sw.stop();
        textPathResult = result;
        QuizDiag.log(
          QuizDiagStage.result,
          'engine.search 返回',
          fields: {
            'ok': result.isSuccess,
            'ms': sw.elapsedMilliseconds,
            'src': result.isSuccess ? _sourceForResult(result).name : '-',
          },
          level: result.isSuccess ? LogLevel.info : LogLevel.warn,
        );
        // 搜题期间已经切到新题：禁止旧结果覆盖当前“新题检索中”。
        if (!_isCurrentRequest(currentGeneration, fingerprint)) {
          QuizDiag.warn(QuizDiagStage.result, '丢弃：检索期间已切题',
              fields: {'fp': fingerprint});
          return;
        }
        if (!result.isSuccess) {
          if (result.isRefused) {
            // 题库**有**这题，但护栏主动拒绝作答（并列互斥/候选爆炸）。
            // 2026-11-29 前这里也打「未命中」，导致用户以为题库缺题。
            QuizDiag.warn(
              QuizDiagStage.result,
              '本地题库有这题但拒绝作答（答案互斥），转读屏',
              fields: {
                'tied': result.refusedAnswers.length,
                'cand': result.stemExplosionCount,
                'fp': fingerprint,
              },
            );
          } else {
            QuizDiag.warn(QuizDiagStage.result, '无结果：引擎未命中，悬浮窗停在检索中');
          }
        }
        // 本地题库拒绝作答时，用户看到的「检索中」会持续到读屏返回（实测 7.3s）。
        // 期间必须给一句能解释当前状态的话，否则就是「点了没反应」——
        // 他以为是卡住了，其实是护栏在保护他不被给错答案。
        if (result.isRefused && config.allowExternalApi) {
          await _pushOverlay(
            question: captured,
            answers: '本地题库有这题，但存了 ${result.refusedAnswers.isEmpty ? '多种' : '${result.refusedAnswers.length} 种'}'
                '互相矛盾的答案（题干与选项完全相同、题库没有题图，无法区分）。'
                '正在改问 AI 读屏，请稍候…',
            displayMode: config.displayMode,
            status: 'searching',
            fingerprint: fingerprint,
          );
        }
        if (result.isSuccess) {
          final source = _sourceForResult(result);
          // 低优先级结果不能覆盖已展示的高质量命中（如外部 API 盖过本地题库）。
          if (!_searchPolicy.canReplaceWith(source, stem: fingerprint)) {
            // 这里静默 return 是「一直检索中」的直接成因，必须留痕。
            QuizDiag.warn(QuizDiagStage.result,
                '丢弃：低优先级来源不得覆盖已展示结果（悬浮窗保持原样）',
                fields: {'src': source.name, 'fp': fingerprint});
            return;
          }
          _recordSuccessfulResult(
            fingerprint: _questionFingerprint(captured),
            probeOptions: probeOptions,
            result: result,
            imageHash: imageHash,
          );
          await pushResultOverlay(result, question: captured, config: config);
          // ⚠️ 2026-12-03：本地命中路径也要跑学习入库。
          //
          // 原实现只在 `onQuestionCaptured` 里跑一次，且**在搜题之前** ——
          // 现在搜题挪到这里，学习调用必须跟着来，否则"卷面有答案"的
          // 正常模式也会一条都进不了库。
          //
          // 传 visionResult: 这里本来就命中本地库、没走 AI，传 null 即可；
          // 卷面有答案时 readback 能自解析，不依赖 AI 兜底。
          await _maybeLearnFromCapture(captured, rawForLearning);
          return;
        }
        // 文本未命中：若 OCR 开启则兜底，否则展示失败
        if (!config.ocrSearch) {
          // OCR 未开启也要给读屏一次机会（用户拍板：所有本地未命中的题）。
          // ⚠ 这里**不再要求用户手填过 apiUrl**：留空即走平台代理（已登录用
          // session token、未登录用服务端签发的设备令牌）。旧条件
          // `apiUrl.trim().isNotEmpty` 会让没填地址的用户在这一支里静默跳过
          // 读屏，正是「开关开了却没有工作」的老病灶。
          QuizResult? visionOnly;
          if (config.allowExternalApi) {
            visionOnly = await _tryVisionFallback(
              config,
              _engineForAutoSearch ??= QuizEngine(config: config),
              hintQuestion: captured,
              requestGeneration: currentGeneration,
              requestFingerprint: fingerprint,
            );
            if (!_isCurrentRequest(currentGeneration, fingerprint)) return;
            if (visionOnly != null && visionOnly.isSuccess) {
              // 原来这里 `_answersListForOverlay` 算 5 遍、`overlayDecisionForResult`
              // 算 2 遍，且**漏了**同题干爆炸分支 ⇒ 标志图题会端出随机候选。
              await pushResultOverlay(
                visionOnly,
                question: visionOnly.question.isNotEmpty
                    ? visionOnly.question
                    : captured,
                config: config,
              );
              return;
            }
          }
          await _pushMiss(
            question: captured,
            // 读屏发起过就带上它的失败原因（凭证拿不到 / 代理 401 / 模型没答出），
            // 只有压根没发起（开关关着）才是空原因 —— 不吞错，也不编造。
            answers: _visionFailureHint(visionOnly),
            config: config,
            fingerprint: fingerprint,
          );
          return;
        }
      } else if (!config.ocrSearch) {
        await _pushMiss(
          question: captured,
          answers: '未开启任何搜题方式',
          config: config,
          fingerprint: fingerprint,
        );
        return;
      }
    }

    // OCR 截图链路（兜底）
    //
    // ⚠️ 2026-11-30 真机 20:41：用户「切换题目没反应，一直显示 OCR 识别中，
    // 而且我没有使用 OCR，一直用的是无障碍读屏」。
    //
    // 根因：这里只判 `config.ocrSearch`，**不管本次题目是不是无障碍刚刚读到的**。
    // 用户开了 OCR（或旧配置里 ocrEnabled 被当成 ocrSearch 迁移过来），
    // 于是一道无障碍文本本该被仔细匹配的题，也被拖进「截图 → 上传 OCR →
    // 等网络」的链路，屏幕上长时间挂着「OCR 兜底识别中…」，看着就像卡死。
    //
    // 正确语义：**无障碍已经拿到了可用的结构化题目（题干 + 选项）时，
    // OCR 是多余的一环** —— OCR 的价值恰恰是无障碍给不出文字时的兜底。
    // 判据用「无障碍文本是否可匹配」而不是「OCR 开关是否打开」。
    final accessibilityProvidedText =
        config.accessibilityCapture && looksLikeRealQuestion(captured);
    if (config.ocrSearch && !accessibilityProvidedText) {
      final ocrResult = await _tryOcrFallback(
        config,
        _engineForAutoSearch ??= QuizEngine(config: config),
        seedOptions: probeOptions,
        requestGeneration: currentGeneration,
        requestFingerprint: fingerprint,
      );
      if (!_isCurrentRequest(currentGeneration, fingerprint)) return;
      if (ocrResult != null) {
        if (ocrResult.isSuccess) {
          final source = _sourceForResult(ocrResult);
          if (!_searchPolicy.canReplaceWith(source, stem: fingerprint)) {
            QuizDiag.warn(QuizDiagStage.result,
                '丢弃：OCR 兜底结果被来源排名拦下',
                fields: {'src': source.name, 'fp': fingerprint});
            return;
          }
          _recordSuccessfulResult(
            fingerprint: _questionFingerprint(captured),
            probeOptions: probeOptions,
            result: ocrResult,
            imageHash: imageHash,
          );
        }
        if (!ocrResult.isSuccess) {
          // 失败不冒充「歧义/命中」：走未命中出口（守卫在 _pushMiss 里）。
          await _pushMiss(
            fingerprint: fingerprint,
            question: ocrResult.question.isEmpty ? captured : ocrResult.question,
            answers: _formatResultForOverlay(ocrResult),
            config: config,
          );
          return;
        }
        await pushResultOverlay(
          ocrResult,
          question: ocrResult.question.isEmpty ? captured : ocrResult.question,
          config: config,
        );
        // ⚠️ 2026-12-04（457 修 Bug 2）：OCR 搜到题后也要走学习入库。
        //
        // 旧代码这里直接 `return` —— 和 454 的毛病一模一样：
        // 只有「本地命中」和「AI 成功」两条路接了学习，
        // **OCR 成功这条漏了**，于是走 OCR 的用户永远学不到东西。
        //
        // 传 visionResult: ocrResult 的理由和 AI 分支相同：
        // 考试模式卷面没有「答案：」行，需要靠这个结果补 correctText。
        // OCR 结果同样是「外部识别出的答案」，走同一个交叉验证闸门。
        await _maybeLearnFromCapture(
          captured,
          rawForLearning,
          visionResult: ocrResult,
        );
        return;
      }
      if (!config.accessibilityCapture) {
        await _pushMiss(
          question: captured,
          answers: 'OCR 识别失败，且未开启无障碍读屏搜题',
          config: config,
          fingerprint: fingerprint,
        );
        return;
      }
    }

    // AI 读屏兜底（B 档）：走到这里说明题干搜本地库未命中、OCR 文字搜也未命中。
    // 用户 2026-09-13 拍板「所有本地未命中的题」都交给大模型读屏。
    //
    // ⚠️ 2026-12-04（456）：冷却豁免条件从「仅 stemExplosion」扩到
    // 「题库真没有这题（新题）」。
    //
    // 真机 2026-12-04 18:51 日志（1.21.98+455，考试模式）：
    //   18:51:36 读屏跳过：同一屏冷却中 cooldownMs=10000 lastOk=true reason=上次已出答案
    //   18:51:36 PARSE ... answer=(空) q="这个标志是何含义？"
    //   18:51:36 RESULT 本地题库有这题但拒绝作答（答案互斥），转读屏 tied=225
    // 结果：日志里既没有「AI 答案兜底判定」也没有「学习入库」——
    // 学习链路挂在 `visionResult != null` 之后，AI 被冷却挡掉就永远不执行。
    //
    // 关键：`_lastVisionOk=true` 只说明「上次 AI 对这道题出过答案」，
    // **不等于这题已经入库**。用户装的 455 之前根本没收过学习结果，
    // 于是这题永远命中「上次成功」的冷板凳，新题一条都进不来。
    //
    // 现在：只要本题**不是题库里已有答案的题**（即本地没命中，或命中的是
    // 拒绝作答的爆炸题/互斥题），冷却窗口内也允许重跑 AI。
    // 代价可控 —— 这类题本来就必须问 AI 才能答，不存在"白问"。
    // ⚠️ 2026-12-04（457 修 Bug 1）：`textPathResult == null` 不能推断"题库没有"。
    //
    // 456 写的是 `!bankHasAnswer`，而 `bankHasAnswer = textPathResult?.isSuccess ?? false`。
    // `textPathResult` 只在 `if (!fromOcr)` 分支里赋值 ⇒ **fromOcr=true 时它恒为 null**
    // ⇒ `!bankHasAnswer` 恒为 true ⇒ 冷却被整个关掉，OCR 链路每拍都调付费 AI。
    // 456 注释里写"有本地答案的题仍走 10s 冷却"——在 OCR 路径下那句话是假的。
    //
    // 正确语义：只有**确实查过文本库且没查到**才能推断"题库没有"。
    // OCR 路径没查过文本库，不能据此豁免冷却。
    final textBankQueried = !fromOcr;
    final bankHasAnswer = textPathResult?.isSuccess ?? false;
    final bypassRepeatCooldown =
        (textPathResult?.stemExplosion ?? false) ||
        (textPathResult?.refused ?? false) ||
        (textBankQueried && !bankHasAnswer);
    final visionResult = await _tryVisionFallback(
      config,
      _engineForAutoSearch ??= QuizEngine(config: config),
      hintQuestion: captured,
      requestGeneration: currentGeneration,
      requestFingerprint: fingerprint,
      // 题库已判「同题干候选爆炸」（标志图题）⇒ 本地库永远无解，
      // 唯一出路就是 AI 读屏，不许被「同一屏冷却」挡在外面。
      bypassRepeatCooldown: bypassRepeatCooldown,
    );
    if (visionResult != null && visionResult.isSuccess) {
      // ⚠️ 2026-12-04（457 修 Bug 3）：换题丢弃上屏，但**答案已经算出来了，
      // 不能连学习也一起扔**。
      //
      // 旧代码：`if (!_acceptVisionResult(...)) return;` —— 直接 return，
      // 下面的 `_maybeLearnFromCapture(visionResult: ...)` 永远走不到。
      // 用户翻页快时（考试模式常见），AI 答案算完这题已经翻过去了，
      // 于是「付了钱的答案」既不上屏也不入库，纯浪费。
      //
      // 正确做法：先学习（学习是按 captured 题干入库的，不依赖当前屏），
      // 再决定要不要上屏。
      if (!_acceptVisionResult(currentGeneration, fingerprint)) {
        await _maybeLearnFromCapture(
          captured,
          rawForLearning,
          visionResult: visionResult,
        );
        return;
      }
      final source = _sourceForResult(visionResult);
      if (!_searchPolicy.canReplaceWith(source, stem: fingerprint)) {
        QuizDiag.warn(QuizDiagStage.result, '丢弃：读屏结果被来源排名拦下',
            fields: {'src': source.name, 'fp': fingerprint});
        return;
      }
      _recordSuccessfulResult(
        fingerprint: _questionFingerprint(captured),
        probeOptions: probeOptions,
        result: visionResult,
        imageHash: imageHash,
      );
      _markVisionHit(fingerprint);
      await pushResultOverlay(
        visionResult,
        question:
            visionResult.question.isNotEmpty ? visionResult.question : captured,
        config: config,
      );
      // ⚠️ 2026-12-03：AI 答出结果后，补一次学习入库判定。
      //
      // 为什么必须在这里补：学习链路 `_maybeLearnFromCapture` 在
      // `onQuestionCaptured` 里**先于** AI 读屏执行（AI 要 5~15s）。
      // 那时考试模式下 `answer=(空)` ⇒ verdict=unknown ⇒ 直接 skipped。
      // 等 AI 结果回来时学习链路早已跑完，用户的作答又白费一次。
      //
      // 这里带上 visionResult 重跑一次：卷面读不到答案时，用 AI 答案
      // 经 VisionAnswerAdoption 交叉验证后兜底（题库一致才采信）。
      await _maybeLearnFromCapture(
        captured,
        rawForLearning,
        visionResult: visionResult,
      );
      return;
    }

    // 读屏也没产出。但有一种情况**不许报未命中**：本题读屏其实成功了，
    // 只是结果归属变了（换题）—— 那时屏幕该由新题自己的检索来画，
    // 在这里补一句「未搜到」等于把成功说成失败（2026-11-18 真机报障）。
    if (_consumeDiscardedVision(fingerprint)) {
      QuizDiag.log(
        QuizDiagStage.result,
        '不报未命中：本题读屏已成功，结果因换题丢弃',
        fields: {'fp': fingerprint.length > 24 ? fingerprint.substring(0, 24) : fingerprint},
      );
      return;
    }
    // 读屏也未产出：如实告知，绝不编造答案（守卫在 _pushMiss 里）。
    // 题库判了「同题干候选爆炸」时，原因必须说出来：用户看到「未搜到」会以为是
    // 识别坏了，而真相是「题干在这套题库里没有区分度，只能看题图」。
    final explosionCount = textPathResult?.stemExplosionCount ?? 0;
    final explosionHint = (textPathResult?.stemExplosion ?? false)
        ? '这道题在题库里有 $explosionCount 条同题干、答案互不相同，'
            '仅凭文字无法区分。这是图形题，请直接看考试界面的题图作答；'
            '右上角 AI 按钮走的是联网搜题干，对图形题同样无效。\n'
        : '';
    await _pushMiss(
      fingerprint: fingerprint,
      question: captured,
      answers: '$explosionHint${_visionFailureHint(visionResult)}',
      config: config,
    );
  }

  /// 读屏失败时给用户看的兜底文案。
  ///
  /// 刻意区分「未开启」与「已开启但失败」：前者是配置问题（引导去设置），
  /// 后者是链路问题（如实说明原因，不能让用户以为题库没这道题）。
  ///
  /// 2026-09-13 报障教训：原先无论何种原因都显示「未搜到答案（本地题库未命中）」，
  /// 用户据此以为「开关开了但没工作」—— 其实当时是 `apiUrl` 为空被静默跳过。
  /// 现在一律区分：是**没开启**、**没拿到截图**、还是**模型真的没答出来**。
  static String _visionFailureHint(QuizResult? visionResult) {
    final err = visionResult?.error ?? '';
    if (err.isEmpty) {
      // 用户 2026-09-13 诉求：「搜不出这道题时，加入提示请点击大模型按钮进行联网搜题」。
      // 只说「未搜到」用户不知道下一步做什么，必须指路到 AI 按钮。
      //
      // 2026-11-29：如果上一轮读屏确实跑过并失败，把**具体原因**带出来 ——
      // 否则用户看到的永远是同一句「未搜到」，无法判断是权限问题还是网络问题。
      final last = lastVisionFailure;
      if (last.isNotEmpty) {
        return '未搜到答案。上次 AI 读屏失败原因：$last\n'
            '可点右上角紫色 AI 按钮重试；若持续失败请到「答题助手 → 自检」复制结论。';
      }
      return visionMissHint(isVisionRunning: false);
    }
    return 'AI 读屏未成功：$err\n可稍后重试，或点右上角紫色 AI 按钮联网搜题。';
  }

  /// 手动搜索（悬浮窗搜索按钮）：把题目带回 Dart 真正执行搜题。
  static Future<void> manualSearch(
    String question, {
    List<String> probeOptions = const [],
    /// 是否用户在界面上主动点击触发。
    ///
    /// ⚠️ 2026-11-30：`searchWithProbeText`（原生试捕/自动继续搜）会转调本方法，
    /// 那时 method 同样是 'manualSearch'。若按名字判断「手动」就能突破冷却，
    /// 自动循环会伪装成手动点击让冷却彻底失效（1.21.76+433 实测仍循环的根因）。
    /// 因此只有真正的 UI 点击才传 true。
    bool userInitiated = false,
  }) async {
    final config = await loadConfig();
    await _runSearch(
      question: question,
      config: config,
      method: 'manualSearch',
      probeOptions: probeOptions,
      userInitiated: userInitiated,
    );
  }

  /// 手动 AI 读屏（悬浮窗「AI 读屏」按键）：跳过本地/OCR，直接截图交给大模型。
  ///
  /// 用户诉求原话：「答题悬浮窗上面加一个按键，手动启用大模型搜题」。
  /// 设计要点：
  ///   - **不读 `autoSearch`**：手动键就是用户明确要求，必须执行；
  ///   - **不做本地预搜**：用户点这个键的场景就是本地搜不到，再搜一遍纯浪费 3~15s；
  ///   - **仍需 `allowExternalApi`**：读屏是外部请求 + 花钱，必须用户显式授权过；
  ///     未授权时如实提示去设置开启，不静默失败（这正是本次报障的成因）。
  static Future<void> visionSearch(
    String question, {
    List<String> probeOptions = const [],
  }) async {
    final captured = question.trim();
    // ⚠️ 2026-11-30：用户主动点 AI 按钮 = 明确想再试一次 → 解除终结态冷却。
    // 否则被拒绝过的题在 20s 冷却内点 AI 也会被静默拦下（AI 按钮走的是独立
    // 读屏链路、不经过 _runSearch 的冷却门，但冷却状态仍需清掉，
    // 以防用户点完 AI 后自动扫描继续被冷却挡住、画面迟迟不更新）。
    _searchPolicy.clearTerminalFailure();
    // ⚠️ 2026-11-29 真机事故：这里原来是 `if (captured.isEmpty) return;`
    // —— 用户点了 AI 按钮，界面上**什么都不会变**，看起来就是「没反应」。
    // 空题干的真实来源是解析器没抓到题干（自检日志 PARSE qLen=0，rawLines=3
    // 全是「做题进度 1/100题 倒计时 44:50 继续答题」这类界面文字）。
    // 读屏本身**不需要题干**（它把截图交给大模型读），所以这里不该直接放弃：
    // 题干空 = 无题可搜的判据只对「题库检索」成立，对读屏不成立。
    // 现在：空题干也照常发起读屏，只把「空」这件事写进日志与过程区。
    if (captured.isEmpty) {
      QuizDiag.warn(QuizDiagStage.result, 'AI 读屏：题干为空（解析器没抓到题干），改走纯截图读屏', fields: {
        'qLen': 0,
      });
      AiProcessBridge.push('① 题干为空（解析器未抓到题干）\n② 改走整屏截图读屏');
    }
    final config = await loadConfig();
    if (!visionFallbackEnabled(config)) {
      // 此处 `fingerprint` 还没算（在下面的版本控制段），用本次题干即时算一个：
      // 守卫只关心「是不是同一道题」，这里本来就还没上屏任何答案，算出来也不会误拦。
      //
      // 2026-11-29：这条分支也要记账 —— 只弹一句提示而不留结论时，
      // 用户贴出自检报告我仍然看不出「上次是开关没开」，
      // 会误判成截图/凭证问题去查错方向。
      _recordVisionFailure('未开启「允许外部网络搜题」（设置 → 答题插件）');
      await _pushMiss(
        question: captured.isEmpty ? '未读取到题目' : captured,
        answers: '请在「设置 → 答题插件 → 允许外部网络搜题」中开启后重试。',
        config: config,
        fingerprint: _questionFingerprint(captured),
      );
      return;
    }

    // 与 manualSearch 同口径：接入既有请求版本控制，避免与自动捕获串结果。
    // 走 _runSearch 的 generation 分支（传 requestGeneration: null），
    // 由它负责切题失效缓存 / 重置来源排名 / 递增 _searchGeneration。
    _activeQuestionFingerprint = _questionFingerprint(captured);
    var fingerprint = _activeQuestionFingerprint;
    if (fingerprint.isEmpty) {
      // ⚠️ 2026-11-29：这里原来 `if (fingerprint.isEmpty) return;` —— 题干解析
      // 不出来时（自检日志 qLen=0）整条 AI 读屏被静默掐断，用户点了按钮看不到
      // 任何变化。读屏是**截图 + 大模型**，根本不需要题库指纹；指纹只用来做
      // 「这次结果还算不算当前这题」的归属校验。给不了真实指纹时用一个
      // 稳定哨兵，让归属校验仍然成立（同一屏的连续手动读屏视为同一题）。
      fingerprint = _manualVisionFallbackFingerprint;
      _activeQuestionFingerprint = fingerprint;
      QuizDiag.warn(
        QuizDiagStage.result,
        'AI 读屏：题干解析为空，改用屏幕哨兵指纹（读屏不依赖题干）',
        fields: {'fp': fingerprint},
      );
    }
    invalidateImageRegionHashCache();
    _searchPolicy.resetForNewQuestion();
    _searchGeneration++;
    final generation = _searchGeneration;

    final engine = _engineForAutoSearch ??= QuizEngine(config: config);
    final result = await _tryVisionFallback(
      config,
      engine,
      hintQuestion: captured,
      requestGeneration: generation,
      requestFingerprint: fingerprint,
      manual: true,
    );
    if (result != null && result.isSuccess) {
      // 手动读屏同理：同题就上屏，只在题干真的变了时才放弃。
      if (!_acceptVisionResult(generation, fingerprint)) return;
    } else if (!_isCurrentRequest(generation, fingerprint)) {
      return;
    }

    if (result == null) {
      await _pushMiss(
        fingerprint: fingerprint,
        question: captured,
        answers: _visionFailureHint(null),
        config: config,
      );
      return;
    }

    if (result.isSuccess) _markVisionHit(fingerprint);
    final source = _sourceForResult(result);
    if (result.isSuccess) {
      if (!_searchPolicy.canReplaceWith(source, stem: fingerprint)) {
        QuizDiag.warn(QuizDiagStage.result, '丢弃：手动读屏结果被来源排名拦下',
            fields: {'src': source.name, 'fp': fingerprint});
        return;
      }
      _recordSuccessfulResult(
        fingerprint: fingerprint,
        probeOptions: probeOptions,
        result: result,
      );
    }
    // 失败：走未命中出口（它内部就带 `_missPaintBlocked` 守卫，不再重复判断）。
    if (!result.isSuccess) {
      await _pushMiss(
        fingerprint: fingerprint,
        question: result.question.isEmpty ? captured : result.question,
        answers: _visionFailureHint(result),
        config: config,
      );
      return;
    }
    await pushResultOverlay(
      result,
      question: result.question.isEmpty ? captured : result.question,
      config: config,
    );
  }

  /// 歧义结果是待确认候选，不是可自动作答的答案。
  ///
  /// 这里刻意不复用普通答案格式化：普通格式会产生「答案：…」前缀，
  /// 一旦展示在歧义窗口里，用户仍会把第一项误认为系统已确认的答案。
  ///
  /// [cause] 决定抬头文案：题库多答案 vs AI 低置信度必须分开讲
  /// （用户 2026-12-02 反馈「ai做的题咋也有候选」）。
  static String ambiguousCandidatesForOverlay(
    QuizResult result, {
    QuizAmbiguousCause cause = QuizAmbiguousCause.competingAnswers,
    double confidence = 0.0,
  }) {
    return _ambiguousCandidatesForOverlay(
      result,
      cause: cause,
      confidence: confidence,
    );
  }

  /// 同题干爆炸（标志图题）：对外暴露，供测试与原生浮层复用。
  static String imageQuestionOverlayBody(QuizResult result) {
    return _quizImageQuestionOverlayBody(result);
  }

  static QuizOverlayDecision overlayDecisionForResult(
    QuizResult result,
    List<String> answers,
  ) {
    // 同题干候选爆炸（题干无区分度，典型为标志图题）：
    // 此时任何候选都是随机误导，必须单独成一态，显示「对照题图作答」，
    // 绝不能退化成 'miss'（用户会以为题库没有这道题）或 'ambiguous'（端出错误候选）。
    if (result.stemExplosion) {
      return const QuizOverlayDecision(status: 'imageQuestion');
    }
    if (!result.isSuccess || result.answers.isEmpty) {
      return const QuizOverlayDecision(status: 'miss');
    }
    // imageMatchHint 仅供 UI 展示；不再用它驱动 ambiguous 逻辑：
    // 引擎已在多候选未消歧时收窄 top 列表；此处只看最终候选数量和置信度差距。
    final confidence = result.answers.first.confidence;
    // 只有「候选答案正文确有分歧」时才算歧义：
    //   ① 答案正文去重后 >1 条 → 真分歧；
    //   ② 两条候选答案正文为空（引擎未投影出答案）但确有多候选 → 无从判断，保守确认。
    // 同题干重复条目（库内两条、答案一致）不算歧义 —— 与引擎层
    // _competingAnswerSummary「答案一致不打扰用户」的口径对齐。
    final distinctAnswers = answers
        .map((a) => a.trim())
        .where((a) => a.isNotEmpty)
        .toSet();
    final hasCompetingAnswers = distinctAnswers.length > 1 ||
        (result.answers.length > 1 && distinctAnswers.isEmpty);
    final ambiguous = hasCompetingAnswers;
    final lowConfidence = confidence < 0.70;
    final needsConfirmation = ambiguous || lowConfidence;
    final answerKey = needsConfirmation ? null : _extractAnswerKey(result);
    return QuizOverlayDecision(
      status: needsConfirmation ? 'ambiguous' : 'hit',
      answerKey: answerKey,
      lowConfidence: lowConfidence,
      ambiguousCause: !needsConfirmation
          ? QuizAmbiguousCause.none
          : (ambiguous && lowConfidence
              ? QuizAmbiguousCause.both
              : (ambiguous
                  ? QuizAmbiguousCause.competingAnswers
                  : QuizAmbiguousCause.lowConfidence)),
      confidence: confidence,
    );
  }

  /// 打开「题图区域」框选器（独立于 OCR 识别区域）。
  /// 打开时立即清除旧缓存：用户此时正在重新框选题图区域，旧指纹已失效。
  static Future<bool> openImageRegionSelector() async {
    invalidateImageRegionHashCache();
    try {
      final ok = await _channel.invokeMethod('openImageRegionSelector').timeout(QuizVisionTimeouts.userInteraction, onTimeout: () => null);
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// 截取题图区域并返回 dHash。题图区域未配置时返回 null。
  static Future<String?> captureImageRegionHash() async {
    final shot = await captureImageRegionScreenshot();
    return shot?.dHash;
  }

  /// 截取题图区域，**同时拿到图片字节与 dHash**。
  ///
  /// ⚠️ 2026-12-01：原实现只取 `raw['dHash']`，把原生一并返回的 `bytes`
  /// 丢掉了（`MainActivity.kt:381` 一直是
  /// `result.success(mapOf("bytes" to bytes, "dHash" to dHash))`）。
  /// 补图功能需要像素，所以抽这个统一入口，两个调用方各自取所需。
  ///
  /// 返回 null = 未配区域 / 服务未运行 / 超时 / 拿不到图。
  static Future<({String? dHash, List<int>? bytes})?>
      captureImageRegionScreenshot() async {
    final requestId = _coordinator.begin();
    try {
      final raw = await _channel
          .invokeMethod('captureImageRegionScreenshot', {'requestId': requestId})
          .timeout(captureTimeout);
      if (raw == null || raw is! Map) return null;
      final dHash = (raw['dHash'] as String?)?.trim().toLowerCase();
      return (dHash: dHash, bytes: _bytesFromChannelArgs(raw));
    } on TimeoutException catch (_) {
      QuizDiag.warn(QuizDiagStage.result, '截图无响应（超时）', fields: {
        'cmd': 'captureImageRegionScreenshot',
        'timeoutMs': captureTimeout.inMilliseconds,
      });
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 补图专用：拿一张「题图」字节，**没框选题图区域时自动从识别区域里裁**。
  ///
  /// ## 为什么需要这个入口（2026-12-03）
  ///
  /// 题库 3461 条里 946 条看图题没图，全都只能走 AI 读屏（单次 7 秒）。
  /// 用户方案：读屏时顺手把卷面题图裁下来，随「确认上传」写库。
  ///
  /// 但 [captureImageRegionScreenshot] 依赖**手动框选的题图区域**；
  /// 没框选过就返回 null，补图静默失败 —— 这正是「带题图 86 / 缺 946」
  /// 长期上不去的原因：绝大多数用户没去设题图区域。
  ///
  /// 所以这里做两级：
  ///   1. 有题图区域 ⇒ 直接用（精度最高，dHash 口径与既有数据一致）；
  ///   2. 没有 ⇒ 截**识别区域**，交给 [QuizQuestionImageCropper] 自动找图块，
  ///      再对裁出来的图重算 dHash（必须重算：裁完的像素和整块不同）。
  ///
  /// ⚠️ 自动裁剪的结果只当**候选**：`QuizQuestionImageStore.persistBytes`
  /// 落盘后，只有在用户点「确认上传」时才随条目入库，且界面会显示该图。
  /// 绝不静默写库。
  static Future<({String? dHash, List<int>? bytes})?>
      captureQuestionImageForLearning() async {
    // ── 1) 优先：已框选的题图区域 ──
    final framed = await captureImageRegionScreenshot();
    final framedBytes = framed?.bytes;
    if (framedBytes != null && framedBytes.isNotEmpty) return framed;

    // ── 2) 兜底：截识别区域，自动裁 ──
    final regionShot = await _captureOcrRegionShot();
    final regionBytes = regionShot?.bytes;
    if (regionBytes == null || regionBytes.isEmpty) return null;
    try {
      final cropped = await QuizQuestionImageCropper.cropLargestBlock(
        Uint8List.fromList(regionBytes),
      );
      if (cropped == null || cropped.isEmpty) return null;
      // 裁完必须重算 dHash —— 像素变了，原整块的 hash 对不上
      final dHash = await QuizQuestionImageStore.computeDHash(cropped);
      QuizDiag.log(
        QuizDiagStage.result,
        '补图：识别区域内自动裁出题图',
        fields: {
          'inBytes': regionBytes.length,
          'outBytes': cropped.length,
          'dHash': dHash,
        },
      );
      return (dHash: dHash, bytes: cropped);
    } catch (e) {
      QuizDiag.warn(
        QuizDiagStage.result,
        '补图：自动裁剪失败',
        fields: {'err': e.toString().split('\n').first},
      );
      return null;
    }
  }

  /// 截「识别区域」（OCR 区域）整块，仅供自动裁剪使用。
  static Future<({String? dHash, List<int>? bytes})?>
      _captureOcrRegionShot() async {
    final requestId = _coordinator.begin();
    try {
      final raw = await _channel
          .invokeMethod('captureRegionScreenshot', {'requestId': requestId})
          .timeout(captureTimeout);
      if (raw == null || raw is! Map) return null;
      final dHash = (raw['dHash'] as String?)?.trim().toLowerCase();
      return (dHash: dHash, bytes: _bytesFromChannelArgs(raw));
    } on TimeoutException catch (_) {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 题图指纹只认独立框选的题图区域。
  ///
  /// 不回退到 OCR 整块区域：题干+选项占绝大多数像素，整块 dHash 对
  /// 「同题干同选项、仅题图不同」几乎无区分度，会把两道题判成 100% 相似。
  static Future<String?> _captureImageHashForDisambiguation(
    QuizConfig config,
  ) async {
    final hash =
        await captureImageRegionHashCached(debug: config.debugCapture) ?? '';
    return RegExp(r'^[0-9a-f]{16}$').hasMatch(hash) ? hash : null;
  }

  /// 截屏识别区域 → OCR → 用识别文本再搜一次。返回 null 表示 OCR 链路未产出。
  static Future<QuizResult?> _tryOcrFallback(
    QuizConfig config,
    QuizEngine engine, {
    List<String> seedOptions = const [],
    required int requestGeneration,
    required String requestFingerprint,
  }) async {
    if (!_isCurrentRequest(requestGeneration, requestFingerprint)) return null;
    await _pushOverlay(
      question: '新题 · OCR 识别中…',
      answers: '截图识别中…',
      displayMode: config.displayMode,
      status: 'searching',
      isSearching: true,
      answerKey: '',
      answersList: const [],
      fingerprint: requestFingerprint,
    );

    // ⚠️ 2026-11-30（真机 20:41「一直显示 OCR 识别中」）：整条 OCR 兜底必须有
    // 明确终点。原来截图 + 上传 + 重试串起来在弱网下能挂很久，屏幕就一直是
    // 「识别中…」，用户以为卡死。这里给一个总预算，超了就如实报错收尾。
    try {
      return await _runOcrFallbackBody(
        config,
        engine,
        seedOptions: seedOptions,
        requestGeneration: requestGeneration,
        requestFingerprint: requestFingerprint,
      ).timeout(
        QuizVisionTimeouts.ocrFallbackTotal,
        onTimeout: () async {
          QuizDiag.warn(QuizDiagStage.result, 'OCR 兜底总预算耗尽', fields: {
            'budgetS': QuizVisionTimeouts.ocrFallbackTotal.inSeconds,
          });
          if (!_isCurrentRequest(requestGeneration, requestFingerprint)) {
            return null;
          }
          await _pushMiss(
            question: 'OCR 识别超时',
            answers: '识别服务在规定时间内没返回。\n'
                '这道题已改由无障碍文本直接匹配，不需要 OCR。\n'
                '若确实需要 OCR，请检查网络后点 AI 重试。',
            config: config,
            fingerprint: requestFingerprint,
          );
          return null;
        },
      );
    } catch (e) {
      QuizDiag.warn(QuizDiagStage.result, 'OCR 兜底异常', fields: {'err': '$e'});
      if (_isCurrentRequest(requestGeneration, requestFingerprint)) {
        await _pushMiss(
          question: 'OCR 识别失败',
          answers: '$e',
          config: config,
          fingerprint: requestFingerprint,
        );
      }
      return null;
    }
  }

  /// [_tryOcrFallback] 的主体（抽出来是为了给它套总超时）。
  static Future<QuizResult?> _runOcrFallbackBody(
    QuizConfig config,
    QuizEngine engine, {
    required List<String> seedOptions,
    required int requestGeneration,
    required String requestFingerprint,
  }) async {
    final bytes = await captureRegionScreenshot();
    if (!_isCurrentRequest(requestGeneration, requestFingerprint)) return null;
    if (bytes == null || bytes.isEmpty) {
      return null;
    }

    final client = QuizOcrClient(
      endpoint: config.ocrEndpoint,
      token: config.ocrToken,
    );
    final ocr = await client.recognizeBytes(bytes);
    if (!_isCurrentRequest(requestGeneration, requestFingerprint)) return null;
    if (!ocr.isSuccess) {
      await _pushMiss(
        question: 'OCR 识别失败',
        answers: ocr.error ?? 'OCR 未识别到文本',
        config: config,
        fingerprint: requestFingerprint,
      );
      return null;
    }
    if (!ocr.meetsAutoSearchConfidence()) {
      await _pushMiss(
        question: 'OCR 置信度不足',
        answers: '${ocr.confidenceDiagnostic()}；请调整识别区域后试捕，或手动确认后搜题。',
        config: config,
        fingerprint: requestFingerprint,
      );
      return null;
    }

    final ocrText = ocr.fullText.trim();
    final parsed = OcrQuizParser.parse(ocrText);
    final q = parsed.question.trim().isNotEmpty
        ? parsed.question.trim()
        : ocrText;
    final opts = parsed.options.isNotEmpty ? parsed.options : seedOptions;

    await _pushOverlay(
      question: '新题 · OCR 匹配中…',
      answers: 'OCR 已识别，正在匹配…',
      displayMode: config.displayMode,
      status: 'searching',
      isSearching: true,
      answerKey: '',
      answersList: const [],
      fingerprint: requestFingerprint,
    );

    engine.config = config;
    final imageHash = await _captureImageHashForDisambiguation(config);
    if (!_isCurrentRequest(requestGeneration, requestFingerprint)) return null;
    final result = await engine.search(
      q,
      forceExternalSearch: false,
      probeOptions: opts,
      imagePerceptualHash: imageHash,
    );
    if (!_isCurrentRequest(requestGeneration, requestFingerprint)) return null;
    return result.copyWith(
      question: q,
      source: result.source.isEmpty ? 'OCR' : '${result.source}·OCR',
    );
  }

  /// 读屏是否可用 —— **单一判定入口**，UI 提示与执行路径共用，避免两处判据分叉。
  ///
  /// 只要用户明确打开了「允许外部网络搜题」即视为授权可用；
  /// 凭证（手填 key/端点 / 登录 session / 匿名设备令牌）由
  /// `QuizVisionCredentialResolver` 解析，缺失或失败一律如实上报，不再视为「未开启」。
  static bool visionFallbackEnabled(QuizConfig config) =>
      config.allowExternalApi;

  /// AI 读屏兜底（B 档）：把截图直接交给大模型读答案。
  ///
  /// 读屏流程当前阶段（只为「卡住时说清卡在哪」；会出现在用户能看到的提示里）。
  static String visionPhase = '准备';

  /// 上一次读屏**为什么没出结果**（人话，不含令牌）。空串 = 还没跑过或上次成功。
  ///
  /// 2026-11-29 真机教训：自检报告里只有「当前阶段：准备」「读屏额度：未知」，
  /// 用户贴出来我仍然判断不了「点了 AI 没反应」是卡在截图、凭证、还是压根没发起。
  /// 阶段会在流程结束时归零（那是「现在在干什么」的快照），所以**必须另存一份
  /// 上次失败的原因**，否则报告里永远看不出上一轮死在哪。
  static String lastVisionFailure = '';

  /// 上次读屏的最终去向：''（未跑过）/ 失败阶段名 / 'ok'。
  static String lastVisionOutcome = '';

  /// 整个读屏流程的兜底上限（**与具体实现无关**的那层保障）。
  ///
  /// 2026-10-01 真机事故：点 AI 后既不出发请求、也不报错 —— 用户看到的就是「没反应」。
  /// 具体等待已各自有终点（截图 8s、凭证 10s、引擎自身 45s 硬顶），这里再加一层
  /// 兜底：无论内部卡在哪一步，流程都会结束，并把**卡住的阶段**写进用户能看到的
  /// 提示 —— 用户只有手机、读不到日志，提示必须自带诊断信息。
  static Duration visionFlowTimeout = QuizVisionTimeouts.flow;

  /// 同一屏最短重复间隔（读屏是**付费**调用；手动点 AI 不受它限制）。
  static Duration visionRepeatCooldown = const Duration(seconds: 10);

  /// 上次读屏**失败**后的冷却。
  ///
  /// 真机自检页证据（2026-11-18 21:14）：标志图题上
  /// `engine.search 返回 ok=false` 之后连着两条「读屏跳过：同一屏冷却中 10000ms」
  /// —— 本地题库对标志图题必然无解，AI 读屏是唯一出路，却被 10 秒冷却挡在门外，
  /// 用户只能对着「未搜到」干等。失败后没有「已经得到答案」需要保护，冷却只为
  /// 防止连环烧钱，3 秒足够。
  static Duration visionRepeatCooldownAfterFailure = const Duration(seconds: 3);
  static String _lastVisionFingerprint = '';
  static DateTime? _lastVisionAt;

  /// 上次读屏是否拿到了答案（null = 还没跑过）。
  /// 用于区分冷却时长：成功 10s（答案已在屏上，别重复烧钱）；失败 3s（用户还在等）。
  static bool? _lastVisionOk;

  /// 自动路径的「**明显不是题**」判据（纯函数，单测直接覆盖）。
  ///
  /// 2026-10-01 真机：`沉浸浏览，视频220，，2026年9月12日 12:48，，第220个，共1102个`
  /// 这种**界面文字**也照发了一次付费读屏请求（AI 拿到的只是这个界面，自然给不出答案）。
  ///
  /// 口径刻意**只挡噪声、放过一切不确定的**：
  ///   - 屏幕上没文字（解析为空）→ 挡（自动路径若放行，会在任何无文字界面上反复付费）；
  ///   - 位置指示 / 时间戳 / 日期开头 / 视频弹幕类字样 → 挡；
  ///   - 其余一律放行 —— 用户 09-13 拍板「所有本地未命中的题都交给读屏」，
  ///     图题常常只有「如图所示」这种短题干，绝不能因为"短"就拦掉。
  ///   **手动点 AI 永远放行**（那是用户的明确意图，闸门只管自动路径）。
  @visibleForTesting
  static bool isObviousNonQuestion(String question) {
    final q = question.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (q.isEmpty) return true;
    if (RegExp(r'第\d+个|共\d+个|沉浸|弹幕|选集|正在播放').hasMatch(q)) return true;
    if (RegExp(r'^\d{1,2}[:：]\d{2}').hasMatch(q)) return true;
    if (RegExp(r'^\d{4}年\d{1,2}月\d{1,2}日').hasMatch(q)) return true;
    return false;
  }

  /// 单测接缝：把「当前请求」摆成指定代次/指纹，让读屏路径能一路走下去。
  @visibleForTesting
  static void debugSetCurrentRequest(int generation, String fingerprint) {
    _searchGeneration = generation;
    _activeQuestionFingerprint = fingerprint;
  }

  /// 单测接缝：直接跑一次读屏兜底（生产代码路径不变）。
  @visibleForTesting
  static Future<QuizResult?> debugRunVisionFallback(
    QuizConfig config,
    QuizEngine engine, {
    String hintQuestion = '',
    int requestGeneration = 0,
    String requestFingerprint = '',
    bool manual = true,
  }) => _tryVisionFallback(
    config,
    engine,
    hintQuestion: hintQuestion,
    requestGeneration: requestGeneration,
    requestFingerprint: requestFingerprint,
    manual: manual,
  );

  /// 触发条件（2026-09-13 用户拍板）：**所有本地未命中的题**。
  /// 即：题干搜不到本地题库、OCR 文字搜也搜不到 → 才轮到读屏。
  ///
  /// 与 OCR 兜底的区别：OCR 是「截图 → 文字 → 再搜本地库」，读屏是
  /// 「截图 → 大模型直接给答案」，后者能处理读图题（标志/手势图等
  /// 题干本身无区分度的题）。
  ///
  /// 返回 null 表示**压根没发起**（未开启 / 没拿到截图），调用方按普通 miss 处理；
  /// 一旦发起，成功失败都返回 [QuizResult] —— 失败带可读原因（凭证拿不到、
  /// 代理 401/429、模型没答出来各有文案）。**零内置密钥**后绝不允许把
  /// 「拿不到凭证」静默退化成「未搜到答案」。**失败绝不编造答案**。
  static Future<QuizResult?> _tryVisionFallback(
    QuizConfig config,
    QuizEngine engine, {
    String hintQuestion = '',
    required int requestGeneration,
    required String requestFingerprint,
    bool manual = false,
    bool bypassRepeatCooldown = false,
  }) async {
    // 同一题同时只允许一条读屏请求在飞。
    // 真机 2026-11-17：自动捕获与手动按钮各起一条时，悬浮窗会「检索中 → 答案 →
    // 检索中」来回跳（看起来就是闪），而且白烧一次付费调用。
    final stemKey = QuizSearchPolicy.stemFingerprint(requestFingerprint);
    if (stemKey.isNotEmpty && _visionInFlightStem == stemKey) {
      QuizDiag.warn(QuizDiagStage.result, '读屏跳过：同题已有一条请求在飞',
          fields: {'manual': manual});
      // 手动点击撞上在飞请求时，用户必须看到「为什么没有新动作」，
      // 而不是以为按钮失灵又去反复点。
      if (manual) {
        _recordVisionFailure('已有一次读屏正在进行（同一屏），请等它出结果');
      }
      return null;
    }
    if (stemKey.isNotEmpty) _visionInFlightStem = stemKey;
    try {
      return await _runVisionFallback(
        config,
        engine,
        hintQuestion: hintQuestion,
        requestGeneration: requestGeneration,
        requestFingerprint: requestFingerprint,
        manual: manual,
        bypassRepeatCooldown: bypassRepeatCooldown,
      ).timeout(visionFlowTimeout);
    } on TimeoutException catch (_) {
      QuizDiag.warn(
        QuizDiagStage.result,
        '读屏流程无响应（兜底超时中止）',
        fields: {
          'phase': visionPhase,
          'timeoutMs': visionFlowTimeout.inMilliseconds,
          'manual': manual,
        },
      );
      _recordVisionFailure('流程超时（卡在：$visionPhase）');
      if (!manual) return null;
      return QuizResult(
        question: hintQuestion.trim(),
        error:
            'AI 读屏无响应（卡在：$visionPhase）。可重试；若反复出现，'
            '请到「设置 → 无障碍」确认「答题助手」服务仍开启。',
      );
    } finally {
      if (stemKey.isEmpty || _visionInFlightStem == stemKey) {
        _visionInFlightStem = '';
      }
      // 阶段文案是「当前在干什么」的快照：流程一结束就该归位。
      // 自检页曾显示「当前阶段：截图」而实际早已结束（2026-11-18 真机自检输出），
      // 这种残留会让排查者以为卡在截图。
      visionPhase = '空闲';
    }
  }

  /// 记下「这次读屏为什么没出结果」，供自检页与失败文案使用。
  ///
  /// 与 [visionPhase] 的分工：阶段是**进行中**的快照、结束即归零；
  /// 这里是**历史**结论，跨多次点击保留，直到下一次成功或新的失败覆盖。
  static void _recordVisionFailure(String reason) {
    lastVisionFailure = reason;
    lastVisionOutcome = '失败';
    QuizDiag.warn(QuizDiagStage.result, '读屏未出结果：$reason');
  }

  /// [_tryVisionFallback] 的实现体（超时兜底由 [_tryVisionFallback] 负责）。
  static Future<QuizResult?> _runVisionFallback(
    QuizConfig config,
    QuizEngine engine, {
    String hintQuestion = '',
    required int requestGeneration,
    required String requestFingerprint,
    bool manual = false,
    bool bypassRepeatCooldown = false,
  }) async {
    if (!visionFallbackEnabled(config)) {
      _recordVisionFailure('未开启「允许外部网络搜题」（设置 → 答题插件）');
      return null;
    }
    if (!_isCurrentRequest(requestGeneration, requestFingerprint)) {
      _recordVisionFailure('已切题，本次读屏作废');
      return null;
    }

    // A1（2026-10-01）：自动路径不把界面文字当题发付费请求；手动点 AI 一律放行。
    final gateAt = DateTime.now();
    if (!manual) {
      if (isObviousNonQuestion(hintQuestion)) {
        QuizDiag.log(
          QuizDiagStage.result,
          '读屏跳过：这屏明显不是题目（自动路径不发付费请求）',
          fields: {'qLen': hintQuestion.trim().length},
        );
        return null;
      }
      // 题库已判定「同题干候选爆炸」（标志图题）：这类题本地库永远无解，
      // 冷却只会让用户在唯一的出路（AI 读屏）前面干等 —— 直接放行。
      final cooldown = bypassRepeatCooldown
          ? Duration.zero
          : (_lastVisionOk == false
              ? visionRepeatCooldownAfterFailure
              : visionRepeatCooldown);
      if (cooldown > Duration.zero &&
          _lastVisionAt != null &&
          requestFingerprint.isNotEmpty &&
          requestFingerprint == _lastVisionFingerprint &&
          gateAt.difference(_lastVisionAt!) < cooldown) {
        QuizDiag.log(
          QuizDiagStage.result,
          '读屏跳过：同一屏冷却中',
          fields: {
            'cooldownMs': cooldown.inMilliseconds,
            'lastOk': _lastVisionOk ?? '-',
            'reason': _lastVisionOk == false ? '上次失败，短冷却' : '上次已出答案',
          },
        );
        return null;
      }
    }
    _lastVisionFingerprint = requestFingerprint;
    _lastVisionAt = gateAt;
    // 先按「没拿到答案」记账：本次任何非成功出口（截图为空/上游失败/被换题丢弃）
    // 都不用再补写，只有真出答案时置 true。
    _lastVisionOk = false;

    await _pushOverlay(
      question: '新题 · AI 读屏中…',
      answers: '本地题库未命中，正在用 AI 读屏识别…',
      displayMode: config.displayMode,
      status: 'searching',
      isSearching: true,
      answerKey: '',
      answersList: const [],
      fingerprint: requestFingerprint,
    );

    visionPhase = '截图';
    // 手动档多补几次（用户点了按钮，宁可多等 2 秒也别「什么也没发生」）。
    final bytes = await captureRegionScreenshot(
      retryIfQuickNull: manual,
      extraAttempts: manual ? 3 : 1,
    );
    if (!_isCurrentRequest(requestGeneration, requestFingerprint)) {
      _recordVisionFailure('截图后被判定已切题，作废');
      return null;
    }
    if (bytes == null || bytes.isEmpty) {
      QuizDiag.warn(
        QuizDiagStage.result,
        '读屏跳过：未拿到截图',
        fields: {
          'manual': manual,
          'timedOut': _lastCaptureTimedOut,
          // 手动档已补试 3 次仍空 ⇒ 不是偶发竞争，需要看原生 takeScreenshot 日志。
          'retried': manual ? 3 : 1,
        },
      );
      _recordVisionFailure(
        _lastCaptureTimedOut
            ? '截图无响应（原生通道超时）'
            : '系统未返回截图（无障碍服务可能被系统关闭，或 API < 30）',
      );
      // 手动点 AI 读屏时不能悄悄退化成「未搜到答案，点右上角紫色 AI 按钮」——
      // 那会引导用户去点一个必然再次失败的按钮（真机就是这么坏掉的）。
      // 如实给原因 + 指出去哪检查（截图无响应时 Dart 侧已在 captureTimeout 处收尾）。
      if (manual) {
        return QuizResult(
          question: hintQuestion.trim(),
          error: visionCaptureFailureHint(),
        );
      }
      return null;
    }

    // 凭证解析（方案 A + 匿名设备令牌，客户端零内置密钥）：
    //   手填 key/端点 → 原样直连；已登录 → 平台代理（Bearer = session token）；
    //   未登录 → 同一条代理，Bearer = 服务端签发的匿名设备令牌。
    // 解析不出凭证时**如实报错**（内置 key 已删除，不再有任何兜底直连）。
    visionPhase = '读凭证';
    final endpoint = await quizVisionCredentialResolver.resolve(config);
    if (!_isCurrentRequest(requestGeneration, requestFingerprint)) {
      _recordVisionFailure('解析凭证后被判定已切题，作废');
      return null;
    }
    QuizDiag.log(
      QuizDiagStage.result,
      '读屏凭证模式',
      fields: {
        'mode': endpoint.mode.name,
        'proxy': endpoint.viaProxy,
        'base': endpoint.baseUrl,
      },
    );
    if (endpoint.isUnavailable) {
      // 凭证拿不到（未登录且签发失败 / 账号服务器地址缺失）：如实告知原因，
      // 立刻返回，不把读屏整条链路卡死，也不退回「未搜到答案」。
      QuizDiag.warn(
        QuizDiagStage.result,
        '读屏凭证不可用',
        fields: {'why': endpoint.errorMessage},
      );
      _recordVisionFailure('读屏凭证不可用：${endpoint.errorMessage}');
      return QuizResult(
        question: hintQuestion.trim(),
        error: endpoint.errorMessage,
      );
    }
    engine.config = config.copyWith(
      apiUrl: endpoint.baseUrl,
      apiKey: endpoint.apiKey,
    );
    visionPhase = '发请求';
    var sessionCredentialRejected = false;
    final result = await engine.searchVisionApi(
      bytes,
      hintQuestion: hintQuestion,
      // 代理 401 时回调：登录档 → 换匿名设备令牌（设备档 → 先清本机令牌再重签）。
      // 读屏不该因"登录过期"而不可用（2026-10-01 真机事故：会话 30 天 TTL 到期）。
      onCredentialRejected: () async {
        // 只有登录档被拒才算「会话失效」：设备档被拒是令牌问题，不是登录问题
        // （否则会给未登录用户弹一条假的「登录已失效」）。
        if (endpoint.mode != QuizVisionMode.deviceProxy) {
          sessionCredentialRejected = true;
        }
        if (endpoint.mode == QuizVisionMode.deviceProxy) {
          await quizVisionCredentialResolver.invalidateDeviceToken();
        }
        return quizVisionCredentialResolver.resolveAnonymous(config);
      },
    );
    // ⚠️ 用户 2026-11-18 真机画面对证（截图 img_8093e789）：
    //     过程区写着「④ 识别成功，用时 3276ms」，结论区却是「未搜到答案」。
    //     真因就是这一行旧写法：读屏要跑 3~15 秒，跑完那一刻又抓了一屏，
    //     generation 变了 ⇒ 这里把**已经拿到的答案**直接丢掉，调用方随即
    //     走 `_pushMiss` 报未命中 —— 于是「识别成功」和「未搜到」同时出现在
    //     同一块悬浮窗上。
    //     判据与 `_acceptVisionResult` 一致：只认纯题干，同一道题的答案不许
    //     被 generation 漂移否掉。真的换题了才丢，并且记下「本题读屏其实成功过」，
    //     让调用方别用「未搜到」骗人。
    if (!_acceptVisionResult(requestGeneration, requestFingerprint)) {
      _discardedVisionStem =
          QuizSearchPolicy.stemFingerprint(requestFingerprint);
      _recordVisionFailure('读屏答案已拿到，但题干已换，本次作废');
      return null;
    }
    if (!result.isSuccess) {
      _lastVisionOk = false;
      // 代理 401 走到这里 = 降级后仍被拒（或没有可降级的档）：
      //   * 设备档被拒 → 清本机令牌，下次自动重新签发（自愈）；
      //   * 登录档被拒 → 全局标记「登录已失效」，让「我的」页面直接提示重新登录。
      if (result.error == visionProxyCredentialExpiredText) {
        if (endpoint.mode == QuizVisionMode.deviceProxy ||
            sessionCredentialRejected) {
          await quizVisionCredentialResolver.invalidateDeviceToken();
        }
        if (sessionCredentialRejected) markGlobalSessionInvalid();
      }
      QuizDiag.warn(QuizDiagStage.result, '读屏未产出结果',
          fields: {'err': result.error ?? '-'});
      _recordVisionFailure('模型未给出答案：${result.error ?? "上游未返回可解析结果"}');
    } else {
      // 命中静默回流（用户 2026-09-13 拍板）：
      //   截图 + 识别信息留档；conf>=0.9 且选项齐全且已登录才静默上报待审核区。
      //   刻意不 await —— 上报绝不阻塞悬浮窗出答案；内部异常全吞。
      unawaited(QuizVisionReporter().record(
        stem: result.question,
        options: result.answers.isEmpty
            ? const []
            : result.answers.first.options,
        answer: result.answers.isEmpty
            ? ''
            : (result.answers.first.correctAnswer.isNotEmpty
                  ? result.answers.first.correctAnswer
                  : result.answers.first.text),
        confidence: result.answers.isEmpty
            ? 0
            : result.answers.first.confidence,
        screenshot: bytes,
      ));
    }
    _lastVisionOk = true;
    // 成功即清掉上一轮的失败记账，免得自检页把旧故障挂在新结果上。
    lastVisionFailure = '';
    lastVisionOutcome = 'ok';
    return result;
  }

  /// 版本号探测开关。
  ///
  /// widget 测试里没有 `package_info` 的平台通道，`PackageInfo.fromPlatform()`
  /// 永不完成，下面那个 `.timeout(2s)` 就会在 fake_async 里留下一个 pending timer
  /// —— 结果是**任何**调到 `buildDefaultPlugins` 的用例都报
  /// "A Timer is still pending even after the widget tree was disposed"，
  /// 跟被测内容毫无关系。测试里关掉即可，生产默认开启。
  @visibleForTesting
  static bool versionProbeEnabled = true;

  /// 初始化自动搜题监听（接收无障碍服务捕获的题目）
  /// 把 App 版本写进 `QuizEngine.clientVersionTag`（读屏请求头要用）。
  /// 失败静默：拿不到版本号不该影响任何功能。
  static Future<void> _recordClientVersion() async {
    if (!versionProbeEnabled) return;
    if (QuizEngine.clientVersionTag.isNotEmpty) return;
    try {
      final info = await PackageInfo.fromPlatform()
          .timeout(const Duration(seconds: 2));
      QuizEngine.clientVersionTag = '${info.version}+${info.buildNumber}';
    } catch (_) {
      // MissingPluginException / TimeoutException：保持空，请求就不带这个头。
    }
  }

  static Future<void> initAutoSearch() async {
    unawaited(_recordClientVersion());
    // 允许重复设置 handler，避免 FlutterEngine 重建后因旧标记导致通道失效。
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onQuestionCaptured' ||
          call.method == 'manualSearch' ||
          call.method == 'visionSearch') {
        final args = call.arguments;
        final question = args is Map
            ? (args['question']?.toString() ?? '')
            : '';
        // ⚠️ 2026-12-01：「答错自动入库」需要原始读屏文本。
        // `question` 是清洗后的纯题干+选项，「答案：」「您选择」都被剥掉了，
        // 而对错判定只能靠那两行 —— 所以原生额外带了 raw。
        final rawText = args is Map ? (args['raw']?.toString() ?? '') : '';
        try {
          if (call.method == 'manualSearch') {
            // 原生 `btn_search` 是用户**主动点**的搜索键 → 允许突破终结态冷却。
            // 注意：与 `searchWithProbeText`（自动试捕，见下）不是一回事。
            await manualSearch(question, userInitiated: true);
          } else if (call.method == 'visionSearch') {
            await visionSearch(question);
          } else {
            // ⚠️ 2026-12-03：学习链路不再在这里直接调用。
            //
            // 考试模式下卷面不显示答案，此处 `_maybeLearnFromCapture` 必然
            // 因 `answer=(空)` 判 unknown 而跳过（用户"答了很多新题还是两道"
            // 的根因）。而 AI 读屏要 5~15s 才出结果，等它回来时这里早已跑完。
            //
            // 现在把 raw 一路传到 `_runSearch`，由 AI 结果落地处
            // 带着 `visionResult` 补跑一次学习判定（AI 答案经交叉验证后兜底）。
            // 这样「卷面有答案」和「只有 AI 有答案」两条路都能入库，
            // 且不会重复跑两遍（避免同题进两次待确认）。
            await _handleCapturedQuestion(
              question,
              call.method,
              rawForLearning: rawText,
            );
          }
        } catch (_) {
          // 自动搜题失败不影响主流程
        }
      } else if (call.method == 'onRegionPreview') {
        // 原生框选拖动时回传实时区域。原先写进一个 `_regionPreviewNotifier`
        // 但**没有任何读取方**（审计 P1-5：只写不读的状态），产物为零、还得
        // 在各种排查里解释它是什么。这里保留分支但不再建状态（原生照旧能回调）。
      } else if (call.method == 'nativeDebugLog') {
        // 原生侧（悬浮窗尺寸/dp 计算/迁移）诊断日志汇入同一个调试日志库，
        // 用户报「悬浮窗大小没变化」时能在同一处看到原生真实 density 与取值。
        final a = call.arguments;
        final msg = a is Map ? (a['message']?.toString() ?? '') : '';
        if (msg.trim().isNotEmpty) {
          AppLogger.instance.logTo(LogChannel.quiz, '[native] $msg');
        }
      } else if (call.method == 'regionOcrProbe') {
        // 原生截图后携带本次字节，杜绝读取全局旧图。
        final args = call.arguments;
        final autoSearch = args is Map && (args['autoSearch'] == true);
        try {
          await _handleRegionOcrProbe(
            autoSearch: autoSearch,
            bytes: _bytesFromChannelArgs(args is Map ? args : null),
          );
        } catch (e) {
          await _showProbeError('OCR 试识失败', e);
        }
      } else if (call.method == 'searchWithProbeText') {
        final args = call.arguments;
        final text = args is Map ? (args['text']?.toString() ?? '') : '';
        if (text.trim().isNotEmpty) {
          try {
            // 试捕：解析题干+选项 → 联合匹配相似度；失败时 _runSearch 内 OCR 兜底
            final parsed = OcrQuizParser.parse(text.trim());
            final q = parsed.question.trim().isNotEmpty
                ? parsed.question.trim()
                : text.trim();
            await manualSearch(q, probeOptions: parsed.options);
          } catch (e) {
            await _showProbeError('用试识文本搜索失败', e);
          }
        }
      } else if (call.method == 'examQuickEntry') {
        // 考试模式悬浮窗入口：打开可编辑录入窗并立即 OCR 当前题。
        // 保存仍需用户核对后点按，避免把 OCR/页面答案识别错误静默写入题库。
        final opened = await showOcrEntryOverlay();
        if (!opened) {
          throw PlatformException(
            code: 'OCR_ENTRY_UNAVAILABLE',
            message: '录入悬浮窗未打开，请确认无障碍服务和 box 已启动',
          );
        }
        await _ocrEntrySetStatus('正在读取当前题目…');
        try {
          await _handleOcrEntryRecognize();
        } catch (e) {
          await _ocrEntrySetStatus('读取失败：$e；可手动点 OCR识别重试');
        }
        return {'ok': true};
      } else if (call.method == 'ocrEntryRecognize') {
        try {
          await _handleOcrEntryRecognize(
            call.arguments is Map ? call.arguments as Map : null,
          );
        } catch (e) {
          await _ocrEntrySetStatus('OCR 失败：$e');
        }
      } else if (call.method == 'ocrEntryParse') {
        final args = call.arguments;
        final raw = args is Map ? (args['raw']?.toString() ?? '') : '';
        try {
          await _fillOcrEntryFromRaw(raw, status: '已填充，请核对后保存');
          // 确保录入悬浮窗可见，用户能直接看到/保存（试捕与 OCR 共用此入口）
          await showOcrEntryOverlay();
        } catch (e) {
          await _ocrEntrySetStatus('解析失败：$e');
        }
      } else if (call.method == 'ocrEntrySave') {
        final args = call.arguments;
        if (args is Map) {
          try {
            final batchMode = args['batchMode'] == true;
            final result = await _handleOcrEntrySave(
              Map<String, dynamic>.from(args),
              batchMode: batchMode,
            );
            final ok =
                result.status != QuizBankWriteStatus.duplicateSkipped &&
                result.status !=
                    QuizBankWriteStatus.incompleteVariantNeedsRetry;
            return {
              'ok': ok,
              'message': result.message,
              'status': result.status.name,
            };
          } catch (e) {
            throw PlatformException(
              code: 'OCR_SAVE_ERROR',
              message: e.toString(),
            );
          }
        } else {
          throw PlatformException(code: 'BAD_ARGS', message: '参数格式错误');
        }
      }
      return null;
    });
  }

  /// 用已框选/已保存区域直接「试捕」读屏填表（无需重新框选）。
  static Future<bool> probeFromSavedRegion() async {
    try {
      final ok = await _channel.invokeMethod('probeFromSavedRegion').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// 打开 OCR 悬浮录入窗（需无障碍已开）。
  static Future<bool> showOcrEntryOverlay() async {
    try {
      final ok = await _channel.invokeMethod('showOcrEntryOverlay').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> hideOcrEntryOverlay() async {
    try {
      await _channel.invokeMethod('hideOcrEntryOverlay').timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  static Future<void> _ocrEntrySetStatus(String message) async {
    try {
      await _channel.invokeMethod('ocrEntrySetStatus', {'message': message}).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {}
  }

  static Future<bool> _ocrEntryFill({
    required String question,
    required String options,
    required String correctAnswer,
    required String analysis,
    required String raw,
    required String status,
  }) async {
    try {
      final ok = await _channel.invokeMethod('ocrEntryFill', {
        'question': question,
        'options': options,
        'correctAnswer': correctAnswer,
        'analysis': analysis,
        'raw': raw,
        'status': status,
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      return ok != false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _fillOcrEntryFromRaw(
    String raw, {
    String status = '已填充，请核对后保存',
  }) async {
    final parsed = OcrQuizParser.parse(raw);
    // 选项展示：带 A. 前缀更易对驾考 UI
    final optionLines = <String>[];
    for (var i = 0; i < parsed.options.length; i++) {
      final label = String.fromCharCode(0x41 + (i % 26));
      final o = parsed.options[i];
      if (RegExp(r'^[A-D]\s*[.、]').hasMatch(o)) {
        optionLines.add(o);
      } else {
        optionLines.add('$label. $o');
      }
    }
    final filled = await _ocrEntryFill(
      question: parsed.question,
      options: optionLines.join('\n'),
      correctAnswer: parsed.correctAnswer,
      analysis: parsed.analysis,
      raw: parsed.rawText.isNotEmpty ? parsed.rawText : raw,
      status: status,
    );
    if (!filled) {
      // 填充失败时原生窗会是空白的 —— 必须告诉用户，不能让他对着空框猜。
      await _ocrEntrySetStatus('填充失败：请确认无障碍服务仍开启，或改用手工录入');
    }
  }

  static Uint8List? _bytesFromChannelArgs(Map? args) {
    final raw = args?['bytes'];
    if (raw is Uint8List && raw.isNotEmpty) return raw;
    if (raw is List<int> && raw.isNotEmpty) return Uint8List.fromList(raw);
    return null;
  }

  /// 从 MethodChannel invokeMethod 返回值中提取字节（兼容 `Uint8List` / `List<int>`）。
  static Uint8List? _bytesFromRaw(dynamic raw) {
    if (raw is Uint8List && raw.isNotEmpty) return raw;
    if (raw is List<int> && raw.isNotEmpty) return Uint8List.fromList(raw);
    return null;
  }

  /// 从 QuizResult.source 字符串推断来源优先级。
  static QuizResultSource _sourceForResult(QuizResult result) {
    if (!result.isSuccess || result.answers.isEmpty) {
      return QuizResultSource.unknown;
    }
    final src = result.answers.first.source.toLowerCase();
    if (src.contains('本地题库')) return QuizResultSource.localBank;
    if (src.contains('ocr')) return QuizResultSource.ocrLocalBank;
    // AI 读屏（B 档）：source 标记为「AI读屏」，必须早于 externalApi 判断，
    // 否则会被归入通用外搜来源、排名混乱。
    if (src.contains('ai读屏') || src.contains('ai 读屏')) {
      return QuizResultSource.aiVision;
    }
    return QuizResultSource.externalApi;
  }

  /// 原生 OCR 录入：接收本次调用附带的截图字节（兼容旧端再单次截图）。
  static Future<void> _handleOcrEntryRecognize([Map? args]) async {
    Uint8List? bytes = _bytesFromChannelArgs(args);
    bytes ??= await captureRegionScreenshot();
    if (bytes == null || bytes.isEmpty) {
      await _ocrEntrySetStatus('未拿到截图，请先框选区域再识别');
      return;
    }
    final config = await loadConfig();
    final client = QuizOcrClient(
      endpoint: config.ocrEndpoint,
      token: config.ocrToken,
    );
    final ocr = await client.recognizeBytes(bytes);
    if (!ocr.isSuccess) {
      await _ocrEntrySetStatus(ocr.error ?? 'OCR 未识别到文本');
      return;
    }
    await _fillOcrEntryFromRaw(ocr.fullText.trim(), status: '识别完成，请核对后保存');
  }

  /// 保存 OCR 录入到本地题库。
  /// 校验失败时抛出 PlatformException，Native 端会收到 error() 回调。
  static Future<_OcrEntrySaveResult> _handleOcrEntrySave(
    Map<String, dynamic> args, {
    bool batchMode = false,
  }) async {
    final question = (args['question']?.toString() ?? '').trim();
    if (question.isEmpty) {
      await _ocrEntrySetStatus('题目不能为空');
      throw PlatformException(code: 'EMPTY_QUESTION', message: '题目不能为空');
    }
    final optionsRaw = (args['options']?.toString() ?? '').trim();
    var options = optionsRaw
        .split('\n')
        .map((e) => e.trim())
        .map((e) => e.replaceFirst(RegExp(r'^[A-DＡ-Ｄ]\s*[.、．:：)\s]+'), ''))
        .where((e) => e.isNotEmpty)
        .toList();
    if (options.length < 2) {
      // 不能把“试捕只读到题干”的单选题伪造为「正确/错误」判断题。
      // 要求用户补齐至少两项后再写库，避免静默污染题库与后续匹配。
      await _ocrEntrySetStatus('未识别到至少两项选项；请重新框选题干+全部选项，或手工补齐后再保存');
      throw PlatformException(
        code: 'INSUFFICIENT_OPTIONS',
        message: '未识别到至少两项选项',
      );
    }
    // Native OCR 录入窗传 answer；Dart 侧历史字段为 correctAnswer。两者兼容。
    var correct =
        (args['correctAnswer']?.toString() ?? args['answer']?.toString() ?? '')
            .trim();
    // 空答案不再默认取首选项，防止 OCR/用户漏填时污染题库。
    // 保留空值，后续匹配/展示会明确标记“答案待核对”。
    if (correct.isNotEmpty && !options.contains(correct)) {
      // 字母 → 选项
      final letter = RegExp(
        r'[A-D]',
      ).firstMatch(correct.toUpperCase())?.group(0);
      if (letter != null) {
        final idx = letter.codeUnitAt(0) - 0x41;
        if (idx >= 0 && idx < options.length) correct = options[idx];
      }
    }
    final analysis = (args['analysis']?.toString() ?? '').trim();
    // 优先用解析器类型；否则按选项推断
    final typeHint = args['questionType']?.toString();
    final type =
        typeHint == 'true_false' ||
            (options.length == 2 &&
                options.any((o) => o.contains('正确') || o == '对') &&
                options.any((o) => o.contains('错误') || o == '错'))
        ? QuizQuestionType.trueFalse
        : QuizQuestionType.singleChoice;

    // B1: OCR 录入时，若已配置题图区域，捕获 imageRegionHash。
    // 走 B2 缓存：与本题搜题阶段共用同一枚指纹，避免用户已翻页后截到下一题题图。
    final imageRegionHash = await captureImageRegionHashCached();

    final item = QuizBankItem(
      id: UniqueQuizKeyGenerator.key(question, options: options),
      question: question,
      type: type,
      options: options,
      correctAnswer: correct,
      analysis: analysis.isEmpty ? null : analysis,
      source: (args['source']?.toString().isNotEmpty == true)
          ? args['source'].toString()
          : 'OCR录入',
      createdAt: DateTime.now(),
      imageRegionHash: imageRegionHash,
    );
    final status = await QuizBankStorage.insertIfAbsent(
      item,
      batchMode: batchMode,
    );
    final total = (await QuizBankStorage.loadAll()).length;
    if (status == QuizBankWriteStatus.incompleteVariantNeedsRetry) {
      const message = '同题干但选项疑似漏捕；请重试试捕后再翻题';
      await _ocrEntrySetStatus(message);
      return const _OcrEntrySaveResult(
        status: QuizBankWriteStatus.incompleteVariantNeedsRetry,
        message: message,
      );
    }
    if (status == QuizBankWriteStatus.duplicateSkipped) {
      const message = '检测到完全相同的题，未写入题库';
      await _ocrEntrySetStatus('$message（题库共 $total 条）');
      return const _OcrEntrySaveResult(
        status: QuizBankWriteStatus.duplicateSkipped,
        message: message,
      );
    }
    if (status == QuizBankWriteStatus.variantInserted) {
      const message = '同题干不同选项，已作为新变体保存';
      await _ocrEntrySetStatus('$message（题库共 $total 条）');
      return const _OcrEntrySaveResult(
        status: QuizBankWriteStatus.variantInserted,
        message: message,
      );
    }
    const message = '已保存题库';
    await _ocrEntrySetStatus('$message（题库共 $total 条）');
    return const _OcrEntrySaveResult(
      status: QuizBankWriteStatus.inserted,
      message: message,
    );
  }

  /// 悬浮窗里的失败必须让人看见 —— 静默 catch 的表现就是「点了没反应」。
  static Future<void> _showProbeError(String title, Object error) async {
    try {
      await _channel.invokeMethod('setRegionProbeResult', {
        'title': title,
        'body': error.toString(),
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    } catch (_) {
      // 连错误提示都送不到原生时，至少留一条诊断日志。
      QuizDiag.warn(QuizDiagStage.result, '$title: $error');
    }
  }

  /// 区域调节 OCR 试识：使用原生本次携带的截图字节，缺失时单次截图。
  static Future<void> _handleRegionOcrProbe({
    bool autoSearch = false,
    Uint8List? bytes,
  }) async {
    bytes ??= await captureRegionScreenshot();
    if (bytes == null || bytes.isEmpty) {
      await _channel.invokeMethod('setRegionProbeResult', {
        'title': 'OCR 失败',
        'body': '未拿到截图字节',
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      return;
    }
    final config = await loadConfig();
    final client = QuizOcrClient(
      endpoint: config.ocrEndpoint,
      token: config.ocrToken,
    );
    final ocr = await client.recognizeBytes(bytes);
    if (!ocr.isSuccess) {
      await _channel.invokeMethod('setRegionProbeResult', {
        'title': 'OCR 失败',
        'body': ocr.error ?? '未识别到文本',
      }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
      return;
    }
    final text = ocr.fullText.trim();
    // 统一用 OcrQuizParser 整理，使「试捕预览」与「OCR 录入→写入题库」一致
    final parsed = OcrQuizParser.parse(text);
    final buffer = StringBuffer();
    if (parsed.question.isNotEmpty) buffer.writeln(parsed.question);
    for (var i = 0; i < parsed.options.length; i++) {
      final label = String.fromCharCode(0x41 + (i % 26));
      buffer.writeln('$label. ${parsed.options[i]}');
    }
    if (parsed.correctAnswer.isNotEmpty) {
      buffer.writeln('答案：${parsed.correctAnswer}');
    }
    final preview = buffer.toString().trim();
    await _channel.invokeMethod('setRegionProbeResult', {
      'title': 'OCR 试识',
      'body': preview.isEmpty ? '（识别为空）' : preview,
    }).timeout(QuizVisionTimeouts.channel, onTimeout: () => null);
    if (autoSearch) {
      final q = parsed.question.trim().isNotEmpty
          ? parsed.question.trim()
          : text;
      if (q.isNotEmpty) {
        try {
          await manualSearch(q, probeOptions: parsed.options);
        } catch (e) {
          await _showProbeError('自动搜索失败', e);
        }
      }
    }
  }

  // 配置页
  static Future<void> showConfigSheet(BuildContext context) async {
    // 打开前刷新策略
    await PluginPolicyStore.instance.refresh();
    final denial = await PluginGate.denial(
      PluginIds.quizAnswer,
      highRisk: false,
    );
    if (denial != null && context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(denial)));
    }
    final config = await loadConfig();
    if (!context.mounted) return;

    QuizConfig? result;
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) =>
          _QuizConfigSheet(initial: config, onResult: (c) => result = c),
    );

    if (result != null && context.mounted) {
      final remoteDenial = await PluginGate.denial(
        PluginIds.quizAnswer,
        feature: PluginFeature.overlay,
      );
      if (remoteDenial != null && result!.enabled && context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(remoteDenial)));
        result = result!.copyWith(enabled: false);
      }
      await saveConfig(result!);
      await initAutoSearch();
      try {
        if (result!.enabled) {
          final diag = await setOverlayVisibleWithDiag(
            true,
            displayMode: result!.displayMode,
          );
          var shown = diag['visible'] as bool? ?? false;
          var reason = diag['reason'] as String? ?? 'unknown';
          final notificationVisible =
              diag['notificationVisible'] as bool? ?? false;

          // 首次失败且原因指向权限未授予（通知/悬浮窗权限刚弹出尚未允许）时，等待后重试一次
          if (!shown &&
              reason != 'accessibility_add_failed' &&
              context.mounted) {
            await Future.delayed(const Duration(milliseconds: 1500));
            final diag2 = await setOverlayVisibleWithDiag(
              true,
              displayMode: result!.displayMode,
            );
            shown = diag2['visible'] as bool? ?? false;
            reason = diag2['reason'] as String? ?? 'unknown';
          }

          if (context.mounted) {
            final message = shown
                ? '已显示答题悬浮窗，可在屏幕上查看'
                : _overlayFailureHint(reason, diag, notificationVisible);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(message),
                duration: const Duration(seconds: 5),
              ),
            );
          }
        } else {
          // 显式关闭：立即 hide，避免后续捕获/搜题再弹
          await setOverlayVisible(false);
          if (context.mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(const SnackBar(content: Text('已关闭答题助手悬浮窗')));
          }
        }
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('悬浮窗控制失败：$e'),
              duration: const Duration(seconds: 3),
            ),
          );
        }
      }
    }
  }

  /// 根据诊断原因生成精准提示文案。
  static String _overlayFailureHint(
    String reason,
    Map<String, dynamic> diag, [
    bool notificationVisible = false,
  ]) {
    final accessibilityRunning = diag['accessibilityRunning'] as bool? ?? false;
    final notificationTail = notificationVisible ? '（答案已通过通知栏推送，可点开查看）' : '';
    switch (reason) {
      case 'accessibility_add_failed':
        return '无障碍悬浮窗被系统拦截，正在改用普通悬浮窗/通知栏。请在弹出的设置页授予“显示在其他应用上”权限';
      case 'a11y_failed_need_overlay':
        return '你的系统不支持无障碍悬浮窗，需授予“显示在其他应用上”权限改用普通悬浮窗。正在打开设置页…';
      case 'need_permission':
        return '请先开启无障碍服务，并授予“显示在其他应用上”或允许通知$notificationTail';
      case 'need_overlay_or_notification':
        return '无障碍服务未运行：请开启无障碍，或授予“显示在其他应用上”权限 / 允许通知$notificationTail';
      case 'fallback_pending':
        return accessibilityRunning
            ? '无障碍服务已开但悬浮窗创建失败，正在尝试通知栏兜底$notificationTail'
            : '正在尝试通知栏兜底，请允许通知权限后重试$notificationTail';
      default:
        return (accessibilityRunning
                ? '悬浮窗未能显示：无障碍服务已开启但窗口创建失败，请检查系统是否限制悬浮窗'
                : '悬浮窗未能显示：请先开启无障碍服务或授予悬浮窗权限') +
            notificationTail;
    }
  }
}

// ================================================
// 配置 Sheet
// ================================================

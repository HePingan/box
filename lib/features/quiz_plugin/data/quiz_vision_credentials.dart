// 读屏凭证解析（quiz-vision 方案 A 第二轮：客户端零内置密钥）。
//
// 为什么需要这一层：读屏的基准档从「内置 key 直连」换成了「平台代理」，
// 而代理需要一个 Bearer —— 已登录用 session token，未登录用服务端签发的
// **匿名设备令牌**。取 token 涉及存储与网络，不能塞进展示层，
// 于是把「读凭证」收敛到这里，展示层只拿一个纯数据结果
// （[QuizVisionEndpoint]，分流规则在 domain 的 [resolveQuizVisionEndpoint]）。
//
// 口径：
//   * **永不抛**：任何一步失败都翻成可读原因返回 unavailable 档 —— 上层必须
//     如实展示，绝不静默退化成「未搜到答案」，也绝不回落内置 key（已删）；
//   * 手填凭证的用户**完全不碰**这条链路（不读存储、不签发设备令牌）；
//   * 令牌与设备标识只进安全存储，绝不进日志。
//
// 单测接缝：平台通道在单测里不存在，故构造器可注入 [store]/[client]/[accountStore]，
// 全局实例亦可用 [debugSetQuizVisionCredentialResolver] 替换。
import '../domain/quiz_vision_timeouts.dart';
import 'dart:async';

import '../../../utils/app_logger.dart';
import '../../../utils/log_channels.dart';
import '../../account/data/account_store.dart';
import '../../account/domain/account_models.dart';
import '../domain/quiz_config.dart';
import '../domain/quiz_vision_endpoint.dart';
import 'quiz_vision_device_token_client.dart';
import 'quiz_vision_device_token_store.dart';

class QuizVisionCredentialResolver {
  QuizVisionCredentialResolver({
    QuizVisionDeviceTokenStore? store,
    QuizVisionDeviceTokenClient? client,
    BoxAccountStore? accountStore,
  }) : _store = store ?? quizVisionDeviceTokenStore,
       _client = client ?? QuizVisionDeviceTokenClient(),
       _accountStore = accountStore ?? BoxAccountStore();

  final QuizVisionDeviceTokenStore _store;
  final QuizVisionDeviceTokenClient _client;
  final BoxAccountStore _accountStore;

  /// 凭证解析（含本机存储读取）的超时上限。
  ///
  /// 为什么必须有（2026-10-01 真机事故续）：发请求之前除了截图，还有一处**无界等待**
  /// —— 读本机存储（Keystore / SharedPreferences）。它一旦不回，界面同样永远停在
  /// 「读屏中」且服务端零请求。任何等待都要有终点：超时翻成 unavailable + 可读原因。
  /// 单测会把这里调小到几十毫秒。
  static Duration resolveTimeout = QuizVisionTimeouts.resolve;

  /// 解析本次读屏凭证。**不抛异常**：失败一律返回带可读原因的
  /// [QuizVisionMode.unavailable]。
  Future<QuizVisionEndpoint> resolve(QuizConfig config) =>
      _bounded(() => _resolveInner(config), what: '读屏凭证解析');

  /// 只看「本机**已有**的凭证」，**不签发**设备令牌。
  ///
  /// 用途：自检页/设置页拉服务端配置与额度。签发是每 IP 每天 5 次的限额，
  /// 光打开页面就签发会把它烧掉、把读屏自己顶成 429（2026-10-01 踩过）。
  /// 没有可用凭证时返回 unavailable，调用方据此显示「未知」，而不是报错。
  Future<QuizVisionEndpoint> peek(QuizConfig config) =>
      _bounded(() => _peekInner(config), what: '读屏凭证查看');

  Future<QuizVisionEndpoint> _peekInner(QuizConfig config) async {
    final userConfigured =
        config.apiUrl.trim().isNotEmpty || config.apiKey.trim().isNotEmpty;
    final serverUrl = await _loadServerUrl();
    if (userConfigured) {
      return resolveQuizVisionEndpoint(config, serverUrl: serverUrl);
    }
    final session = await _loadSession();
    final sessionToken = session?.token.trim() ?? '';
    if (sessionToken.isNotEmpty) {
      final saved = session!.serverUrl.trim();
      return resolveQuizVisionEndpoint(
        config,
        serverUrl: saved.isEmpty ? serverUrl : saved,
        sessionToken: sessionToken,
      );
    }
    final cached = await _readDeviceToken();
    if (cached.isNotEmpty) {
      return resolveQuizVisionEndpoint(
        config,
        serverUrl: serverUrl,
        deviceToken: cached,
      );
    }
    return QuizVisionEndpoint.unavailable('未登录且本机无设备令牌（查看配置不会签发）');
  }

  /// 超时兜底：把任意解析流程收敛成「有终点的结果」。
  Future<QuizVisionEndpoint> _bounded(
    Future<QuizVisionEndpoint> Function() task, {
    required String what,
  }) async {
    try {
      return await task().timeout(resolveTimeout);
    } on TimeoutException catch (_) {
      _log('$what超时（${resolveTimeout.inSeconds}s，本机存储无响应）', warn: true);
      return QuizVisionEndpoint.unavailable('$what超时（本机存储无响应），请重试');
    }
  }

  /// [resolve] 的实现体（不做超时包装，超时统一由 [_bounded] 负责）。
  Future<QuizVisionEndpoint> _resolveInner(QuizConfig config) async {
    // 手填过 key 或端点：老直连逻辑原样，不读存储、不签发设备凭证。
    final userConfigured =
        config.apiUrl.trim().isNotEmpty || config.apiKey.trim().isNotEmpty;
    final serverUrl = await _loadServerUrl();
    if (userConfigured) {
      return resolveQuizVisionEndpoint(config, serverUrl: serverUrl);
    }

    // 已登录：Bearer = session token（服务器持真 key 转发）。
    final session = await _loadSession();
    final sessionToken = session?.token.trim() ?? '';
    if (sessionToken.isNotEmpty) {
      final saved = session!.serverUrl.trim();
      return resolveQuizVisionEndpoint(
        config,
        serverUrl: saved.isEmpty ? serverUrl : saved,
        sessionToken: sessionToken,
      );
    }

    // 未登录：本机设备令牌优先；没有就向账号服务器签发一次。
    // 签发失败**不降级**（客户端已无内置 key），如实带原因返回。
    final cached = await _readDeviceToken();
    if (cached.isNotEmpty) {
      return resolveQuizVisionEndpoint(
        config,
        serverUrl: serverUrl,
        deviceToken: cached,
      );
    }

    final deviceId = await _ensureDeviceId();
    final issued = await _client.issue(serverUrl: serverUrl, deviceId: deviceId);
    if (!issued.isSuccess) {
      _log('读屏设备令牌签发失败：${issued.error}', warn: true);
      return QuizVisionEndpoint.unavailable(issued.error);
    }
    final token = issued.token!;
    // 落盘失败不影响本次读屏（本次直接用内存里的新令牌），只留痕。
    try {
      await _store.writeDeviceToken(token);
    } catch (e) {
      _log('读屏设备令牌落盘失败（本次仍用内存令牌）：$e', warn: true);
    }
    return resolveQuizVisionEndpoint(
      config,
      serverUrl: serverUrl,
      deviceToken: token,
    );
  }

  /// 匿名档解析：**跳过登录档**（即使本机有会话令牌）。
  ///
  /// 用途：登录档的会话令牌被服务端判失效（代理 401）时降级重试 —— 读屏不该
  /// 因为"登录过期"而彻底不可用（2026-10-01 真机事故：服务端会话 30 天 TTL 到期，
  /// 登录用户读屏直接死在「凭证已失效」，而匿名档本来就是通的）。
  ///
  /// 手填凭证的用户仍按原样直连（不会把请求改道到平台）。失败不抛，返回 unavailable。
  Future<QuizVisionEndpoint> resolveAnonymous(QuizConfig config) =>
      _bounded(() => _resolveAnonymousInner(config), what: '读屏匿名凭证解析');

  /// [resolveAnonymous] 的实现体（超时统一由 [_bounded] 负责）。
  Future<QuizVisionEndpoint> _resolveAnonymousInner(QuizConfig config) async {
    final userConfigured =
        config.apiUrl.trim().isNotEmpty || config.apiKey.trim().isNotEmpty;
    if (userConfigured) {
      // ⚠️ 2026-12-01 真机 18:13:54 修「No host specified in URI /chat/completions」：
      //
      // 这里原样返回 `resolveQuizVisionEndpoint(config, serverUrl: '')` ——
      // 即**仍然用用户手填的地址**、serverUrl 传空。两个后果：
      //
      //   ① 手填 key 且端点指向别处（如 flr.hpa888.top）时，401 后「降级匿名」
      //      拿到的还是同一个被拒的端点，等于没降级 —— 白烧一次重试窗口。
      //   ② 用户只填了 apiKey 没填 apiUrl 时，`resolveQuizVisionEndpoint`
      //      走 ① 分支（userKey 非空）→ baseUrl 落 defaultVisionApiUrl；
      //      这一步本身没问题。但若走的是 unavailable 路径，baseUrl 为 ''，
      //      调用方拼出 `/chat/completions`（无 host）→ 抛 Invalid argument。
      //
      // 现在语义收紧：**手填凭证的用户，若想降级到平台匿名档，必须真的切到
      // 平台端点**（用户手填地址 ≠ 平台地址，不能混用）。
      // 判据：手填的 baseUrl 本身是否指向平台代理路径。
      final ownBase = config.apiUrl.trim().replaceAll(RegExp(r'/+$'), '');
      final ownLooksLikePlatform =
          ownBase.contains(QuizVisionEndpoint.proxyPathSegment);
      if (!ownLooksLikePlatform) {
        // 手填了**非平台**端点：尊重用户直连，不做平台降级。
        // 但必须让失败原因可读 —— 原来这里返回的 endpoint 若 baseUrl 为空，
        // 用户会看到「No host specified in URI」这种内部异常。
        final ownKey = config.apiKey.trim();
        if (ownKey.isEmpty && ownBase.isEmpty) {
          return const QuizVisionEndpoint.unavailable(
            '读屏凭证已失效，且本机没有可降级的平台匿名档；'
            '请在「设置」里重新填写读屏密钥，或清空后使用平台默认通道',
          );
        }
        _log(
          '读屏降级：手填端点非平台地址（$ownBase），不做平台匿名降级',
          warn: true,
        );
        return QuizVisionEndpoint.unavailable(
          '读屏凭证被拒，且当前使用自填端点（$ownBase）无法自动降级；'
          '请检查该密钥，或在「设置」中清空读屏地址以使用平台默认通道',
        );
      }
      // 指向平台代理路径：可以正常走平台匿名档（Bearer 换设备令牌）。
      // 注意：此时不 return，让流程落到下面「签/取设备令牌」那段。
      // 且下面用的是 `platformConfig`（已清空 apiUrl/apiKey）——
      // 否则 resolveQuizVisionEndpoint 会因 apiUrl 非空继续走 ownKey 分支。
      _log('读屏降级：手填地址指向平台代理路径，走设备令牌档');
    }
    final serverUrl = await _loadServerUrl();
    final cached = await _readDeviceToken();
    // ⚠️ 2026-12-01：降级到平台匿名档时，必须用**清空用户端点/key 的 config**，
    // 否则 `resolveQuizVisionEndpoint` 会因 `config.apiUrl`/`apiKey` 非空
    // 继续走 ① ownKey 分支 —— 降级拿到的还是用户那个被拒的端点，等于没降级。
    // 这正是真机 18:13:54「降级匿名后仍拼出无 host 的 URL」的完整成因。
    final platformConfig = config.copyWith(apiUrl: '', apiKey: '');
    if (cached.isNotEmpty) {
      return resolveQuizVisionEndpoint(
        platformConfig,
        serverUrl: serverUrl,
        deviceToken: cached,
      );
    }
    final deviceId = await _ensureDeviceId();
    final issued = await _client.issue(serverUrl: serverUrl, deviceId: deviceId);
    if (!issued.isSuccess) {
      _log('读屏匿名降级：设备令牌签发失败 ${issued.error}', warn: true);
      return QuizVisionEndpoint.unavailable(issued.error);
    }
    final token = issued.token!;
    try {
      await _store.writeDeviceToken(token);
    } catch (e) {
      _log('读屏匿名降级：设备令牌落盘失败（本次用内存令牌）：$e', warn: true);
    }
    return resolveQuizVisionEndpoint(
      platformConfig,
      serverUrl: serverUrl,
      deviceToken: token,
    );
  }

  /// 设备令牌被服务端拒（代理 401）时调用：清掉本机令牌，
  /// 下次 [resolve] 会自动重新签发（自愈），用户无需重装/重登。
  ///
  /// 只清令牌、保留设备标识：服务端按标识记账与限额，换标识等于换设备。
  Future<void> invalidateDeviceToken() async {
    try {
      await _store.clearDeviceToken();
      _log('读屏设备令牌被拒，已清除本机令牌，下次自动重新签发');
    } catch (e) {
      _log('读屏设备令牌清除失败：$e', warn: true);
    }
  }

  /// 账号服务器地址：读失败回落线上默认地址（不是内置密钥，无凭证风险）。
  Future<String> _loadServerUrl() async {
    try {
      return await _accountStore.loadServerUrl();
    } catch (e) {
      _log('账号服务器地址读取失败，回落默认地址：$e', warn: true);
      return BoxAccountDefaults.serverUrl;
    }
  }

  /// 登录态：读失败按未登录处理（会走设备令牌档，而不是静默停摆）。
  Future<BoxAccountSession?> _loadSession() async {
    try {
      return await _accountStore.loadSession();
    } catch (e) {
      _log('登录态读取失败，按未登录处理：$e', warn: true);
      return null;
    }
  }

  Future<String> _readDeviceToken() async {
    try {
      return (await _store.readDeviceToken())?.trim() ?? '';
    } catch (e) {
      _log('读屏设备令牌读取失败，按未签发处理：$e', warn: true);
      return '';
    }
  }

  /// 设备标识：本机没有就生成一次并落盘（同一台设备复用同一个标识）。
  Future<String> _ensureDeviceId() async {
    try {
      final existing = (await _store.readDeviceId())?.trim() ?? '';
      if (existing.isNotEmpty) return existing;
    } catch (e) {
      _log('设备标识读取失败，重新生成：$e', warn: true);
    }
    final generated = generateQuizDeviceId();
    try {
      await _store.writeDeviceId(generated);
    } catch (e) {
      _log('设备标识落盘失败（本次仍用内存标识）：$e', warn: true);
    }
    return generated;
  }

  void _log(String message, {bool warn = false}) {
    AppLogger.instance.logTo(
      LogChannel.quiz,
      message,
      level: warn ? LogLevel.warn : LogLevel.info,
    );
  }
}

QuizVisionCredentialResolver _active = QuizVisionCredentialResolver();

/// 当前生效的解析器（读屏路径唯一取用点；测试注入优先）。
QuizVisionCredentialResolver get quizVisionCredentialResolver => _active;

/// 测试接缝：不传参恢复默认实现（与 debugSetOpsSecretStore 同形状）。
void debugSetQuizVisionCredentialResolver([
  QuizVisionCredentialResolver? resolver,
]) {
  _active = resolver ?? QuizVisionCredentialResolver();
}

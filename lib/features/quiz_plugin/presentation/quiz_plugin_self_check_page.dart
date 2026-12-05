// 答题助手「自检 & 最近日志」。
//
// 为什么要有这一页（2026-10-01 连续三轮真机事故）：
// 读屏卡住时，用户手机上看不到任何现场信息 —— 我只能靠"服务端零请求"这种侧面证据
// 加反复追问「点 AI 有没有反应」来猜。用户只有手机、读不到日志，所以现场信息必须
// **他自己看得到、能一键复制**。
//
// 这一页只做三件事：
//   1) 把读屏依赖的条件逐条列出来（无障碍服务 / 悬浮窗权限 / 悬浮窗可见 / 凭证模式 / 当前阶段）；
//   2) 提供**截图通道自测**：当场跑一次截图，显示耗时与字节数（卡住时这就是证据）；
//   3) 显示最近日志（内存全量 + 落本机的重要事件），并「复制结论」。
//
// 口径：**绝不显示任何令牌/口令**，只显示凭证"模式"；报告文本同样如此（有单测锁）。
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../design_system/app_tokens.dart';
import '../data/quiz_vision_credentials.dart';
import '../data/quiz_vision_server_config.dart';
import '../domain/quiz_bank.dart';
import '../domain/quiz_bank_quality.dart';
import '../domain/quiz_diag.dart';
import '../domain/quiz_probe.dart';
import '../domain/quiz_vision_timeouts.dart';
import '../domain/quiz_vision_usage.dart';
import 'quiz_plugin_entry.dart';

class QuizPluginSelfCheckPage extends StatefulWidget {
  const QuizPluginSelfCheckPage({super.key});

  /// 拼给用户复制的纯文本结论。
  ///
  /// 做成**纯静态函数**是为了能单测：报告里出现令牌=事故（用户会把它贴到聊天里）。
  static String buildReport({
    required Map<String, String> status,
    required String probe,
    required List<String> recent,
    required List<String> important,
    String? bankQuality,
    String? screenRead,
    String? quizProbe,
    String? quizProbeInput,
  }) {
    final buffer = StringBuffer()
      ..writeln('【答题助手自检】')
      ..writeln('时间：${DateTime.now().toIso8601String().substring(0, 19)}');
    for (final entry in status.entries) {
      buffer.writeln('· ${entry.key}：${entry.value}');
    }
    if (bankQuality != null && bankQuality.isNotEmpty) {
      buffer.writeln('· $bankQuality');
    }
    buffer.writeln('· 截图自测：$probe');
    if (screenRead != null && screenRead.isNotEmpty) {
      // 不含读到的文本正文：屏幕内容可能含个人信息。
      buffer.writeln('· $screenRead');
    }
    if (quizProbe != null && quizProbe.isNotEmpty) {
      // 只放结论行，不放用户输入的题干原文 —— 题干可能含个人/考场信息，
      // 而用户会把整份报告贴进聊天。结论行已足够定位问题。
      buffer.writeln('· $quizProbe');
      if (quizProbeInput != null && quizProbeInput.isNotEmpty) {
        // 只记长度，同样不记原文。
        buffer.writeln('· 试搜输入：${quizProbeInput.length} 字');
      }
    }
    buffer
      ..writeln()
      ..writeln('【最近日志】');
    if (recent.isEmpty) {
      buffer.writeln('（无）');
    } else {
      for (final line in recent) {
        buffer.writeln(line);
      }
    }
    buffer
      ..writeln()
      ..writeln('【重要事件（落本机）】');
    if (important.isEmpty) {
      buffer.writeln('（无）');
    } else {
      for (final line in important) {
        buffer.writeln(line);
      }
    }
    return buffer.toString().trim();
  }

  @override
  State<QuizPluginSelfCheckPage> createState() =>
      _QuizPluginSelfCheckPageState();
}

class _QuizPluginSelfCheckPageState extends State<QuizPluginSelfCheckPage> {
  /// 上一次自检结果（**跨页面实例保留**）。
  ///
  /// 2026-10-01 真机报告暴露：用户先点「截图自测」成功（275ms/157KB），
  /// 退出再进来复制结论时那一格又变回"未测试" —— 让人以为没测过。
  static String? _lastProbe;
  static String? _lastCredentialMode;

  bool _loading = true;

  /// 读屏试搜的输入框与最近一次结论。
  ///
  /// 结论跨页面实例保留（与 `_lastProbe` 同理）：用户试完退出再进来看报告时，
  /// 那一格不该又变回「未测试」，否则他会以为没跑过。
  static QuizProbeOutcome? _lastQuizProbe;
  static String _lastQuizProbeInput = '';
  static QuizScreenReadOutcome? _lastScreenRead;

  /// 完整自证的第一段：只读读屏，不搜题。
  QuizScreenReadOutcome? _screenRead;
  bool _screenReading = false;
  final TextEditingController _probeInputController = TextEditingController();
  QuizProbeOutcome? _quizProbe;
  bool _quizProbing = false;

  /// 只看凭证（不签发）—— 用于拉后台配置。
  final QuizVisionCredentialResolver _resolver = QuizVisionCredentialResolver();
  final QuizVisionServerConfigClient _serverConfigClient =
      QuizVisionServerConfigClient();
  Map<String, String> _status = const {};
  List<String> _recent = const [];
  List<String> _important = const [];
  String _probe =
      _lastProbe ?? '未测试（点上面的「截图自测」当场验一次）';
  bool _probing = false;
  bool _credentialChecking = false;
  QuizBankQualitySummary? _quality;

  @override
  void initState() {
    super.initState();
    _quizProbe = _lastQuizProbe;
    _screenRead = _lastScreenRead;
    _probeInputController.text = _lastQuizProbeInput;
    _load();
  }

  /// 完整自证第一段：只读读屏，判断「无障碍此刻能不能读到前台文字」。
  ///
  /// 读到文本后**顺带**把猜出的题干填进下面的输入框，用户就不用再手打一遍。
  /// 填进去的只是草稿，用户可以改 —— 猜错了也不影响判断读屏是否正常。
  Future<void> _runScreenRead() async {
    setState(() => _screenReading = true);
    final outcome = await QuizPluginEntry.readScreenProbe(bypassRegion: true);
    _lastScreenRead = outcome;
    QuizDiag.log(QuizDiagStage.result, '自检：${outcome.reportLine}');
    if (!mounted) return;
    setState(() {
      _screenRead = outcome;
      _screenReading = false;
      // 只在输入框为空时自动填，避免覆盖用户已经输入的题目。
      if (_probeInputController.text.trim().isEmpty) {
        final guess = outcome.suggestedQuestion;
        if (guess.isNotEmpty) _probeInputController.text = guess;
      }
    });
  }

  @override
  void dispose() {
    _probeInputController.dispose();
    super.dispose();
  }

  /// 用**与真机相同**的引擎配置跑一次搜索，把结论摊开。
  ///
  /// 覆盖「题库有没有这题 / 会不会被护栏拒绝 / 耗时多少」这三类
  /// 最难靠日志区分的情况；无障碍与截图通道由相邻的两张卡片负责。
  Future<void> _runQuizProbe() async {
    final input = _probeInputController.text.trim();
    setState(() => _quizProbing = true);
    QuizProbeOutcome outcome;
    try {
      final engine = await QuizPluginEntry.engineForProbe();
      outcome = await runQuizProbe(engine, input);
    } catch (e) {
      outcome = QuizProbeOutcome(
        verdict: QuizProbeVerdict.invalid,
        headline: '试搜没跑起来',
        detail: '原因：$e',
        engineSource: '—',
        elapsedMs: 0,
        answerCount: 0,
        stemExplosion: false,
      );
    }
    _lastQuizProbe = outcome;
    _lastQuizProbeInput = input;
    QuizDiag.log(QuizDiagStage.result, '自检：${outcome.reportLine}');
    if (!mounted) return;
    setState(() {
      _quizProbe = outcome;
      _quizProbing = false;
    });
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final status = <String, String>{};

    try {
      // App 版本放第一行：报障时「他装的是哪一版」是最关键的一条，以前只能猜
      // （2026-11-19 教训：用户贴了完整自检结论，仍无法确认是否已装上修复版）。
      try {
        final info = await PackageInfo.fromPlatform()
            .timeout(const Duration(seconds: 2));
        status['App 版本'] = '${info.version}+${info.buildNumber}';
      } catch (_) {
        status['App 版本'] = '读取失败';
      }
      // 无障碍那一格在下方用 accessibilityDiagnostics 一次性写全
      // （开关值 / 服务是否真在跑 / API 版本够不够截图），这里不再单写，
      // 免得同一个键被两处覆盖、后写的把「服务没在跑」冲掉。
    } catch (_) {
      status['无障碍服务'] = '检测失败';
    }
    try {
      // 注意：本插件的悬浮窗由无障碍服务用 TYPE_ACCESSIBILITY_OVERLAY 绘制，
      // **不需要** SYSTEM_ALERT_WINDOW，`canDrawOverlays` 为 false 也不影响显示
      // （2026-10-01 真机：这一格显示"未授权"而悬浮窗明明在，会误导诊断）。
      // 判断悬浮窗是否真的能用，以「悬浮窗可见」那一格为准。
      status['系统悬浮窗权限'] = await QuizPluginEntry.hasOverlayPermission()
          ? '已授权'
          : '未授权（本插件不依赖它 —— 悬浮窗走无障碍层，请看下一格「悬浮窗可见」）';
    } catch (_) {
      status['系统悬浮窗权限'] = '检测失败';
    }
    try {
      status['悬浮窗可见'] = await QuizPluginEntry.isOverlayVisible()
          ? '是'
          : '否';
    } catch (_) {
      status['悬浮窗可见'] = '检测失败';
    }
    // 凭证**不在打开页面时**去取：取用会真实消耗一次签发额度（同 IP 每天 5 次），
    // 反复打开自检页反而会把读屏自己顶成 429。改成显式点「检测凭证」。
    status['凭证模式'] =
        _lastCredentialMode ?? '未检测（点下面的「检测凭证」，会真实取用一次）';
    status['当前阶段'] = QuizPluginEntry.visionPhase;
    // 2026-11-29 真机教训：报告里「当前阶段」永远是「准备/空闲」，据此无法
    // 判断上一次点 AI 死在哪一步。这一格是**上一轮结论**，跨点击保留。
    status['上次读屏结果'] = QuizPluginEntry.lastVisionOutcome.isEmpty
        ? '还没跑过读屏'
        : QuizPluginEntry.lastVisionFailure.isEmpty
        ? '成功'
        : '失败 —— ${QuizPluginEntry.lastVisionFailure}';
    // 无障碍「开关」与「服务在跑」分开说：两种故障的处置完全不同
    // （一个去设置里打开，一个是被 ROM 杀掉后台进程要放行自启动/后台运行）。
    try {
      final a11y = await QuizPluginEntry.accessibilityDiagnostics();
      final enabled = a11y['enabled'] == true;
      final running = a11y['running'] == true;
      final apiLevelOk = a11y['apiLevelOk'];
      status['无障碍服务'] = enabled
          ? (running ? '已启用且服务在运行' : '开关已开，但服务进程没在跑'
              '（被系统清理了：放行自启动/后台运行后重开 App）')
          : '未启用 —— 读屏拿不到截图，请到「设置 → 无障碍」开启「答题助手」';
      if (apiLevelOk == false) {
        status['截图能力'] =
            '系统 API ${a11y['apiLevel']} < 30，takeScreenshot 不可用，'
            '这台机器上 AI 读屏无法工作';
      }
    } catch (_) {
      // 诊断通道拿不到时保留上面 isAccessibilityEnabled 的结果，不整页失败。
    }
    // P3-7（2026-11-18）：主动拉后台**生效**配置 —— 后台换过模型后，本地配置页
    // 仍然显示旧值，排查时会被自己的界面骗。
    // ⚠️ 只用本机已有凭证（peek），不签发设备令牌：签发是每 IP 每天 5 次，
    // 反复打开自检页会把它烧完、把读屏自己顶成 429。
    QuizVisionServerConfig? serverConfig;
    try {
      final config = await QuizPluginEntry.loadConfig();
      // ⚠️ 2026-12-05（460）：**这个开关以前在自检页完全不可见**。
      //
      // `_maybeLearnFromCapture` 第一行 `if (!config.learnOnWrong) return;`
      // 是静默的，而它是 `QuizLearnRecorder.record` 全项目唯一调用点 ——
      // 关着 = 自动学习这个功能整个不存在，但界面上没有任何地方显示它，
      // 用户只能看到「新题永远不涨」并归因到 AI 或题库。
      //
      // 实测默认值就是 false（quiz_config.dart:46），所以这是**新装必踩**。
      final learnOn = config.learnOnWrong;
      status['自动学习（答错记录）'] = learnOn
          ? '已开启'
          : '未开启 ⛔ 新题不会入库（设置 → 答题助手 → 答错时自动记录）';
      final endpoint = await _resolver.peek(config);
      serverConfig = await _serverConfigClient.fetch(endpoint);
      status['后台生效模型'] = serverConfig?.describeModel() ?? '查不到（未登录/无设备令牌/网络不通）';
      if (serverConfig?.upstreamBudgetSeconds != null) {
        status['后台超时预算'] = '${serverConfig!.upstreamBudgetSeconds}s'
            '（客户端硬顶 ${QuizVisionTimeouts.engineHard.inSeconds}s）';
      }
    } catch (_) {
      status['后台生效模型'] = '查询失败';
    }
    // B1（2026-10-01）+ P3-4（2026-11-18）：额度。服务端主动查询优先，
    // 查不到再看响应头里捡到的值。
    status['读屏额度'] = serverConfig?.describeQuota() ?? QuizVisionUsage.describe();

    // 题库质量是报障的高频背景：同题干异答案/缺图/新规标记。
    // 加载失败不能把自检页整页带崩，留空即可。
    QuizBankQualitySummary? quality;
    try {
      quality = QuizBankQualitySummary.summarize(
        await QuizBankStorage.loadAll(),
      );
    } catch (_) {}

    final recent = QuizDiag.recent(limit: 20);
    final important = await QuizDiag.important(limit: 20);
    if (!mounted) return;
    setState(() {
      _status = status;
      _recent = recent;
      _important = important;
      _quality = quality;
      _loading = false;
    });
  }

  /// 显式检测凭证（会真实取用一次：已登录用会话、未登录签发匿名设备令牌）。
  Future<void> _probeCredential() async {
    setState(() => _credentialChecking = true);
    String mode;
    try {
      final config = await QuizPluginEntry.loadConfig();
      final endpoint = await quizVisionCredentialResolver.resolve(config);
      mode = endpoint.isUnavailable
          ? '不可用：${endpoint.errorMessage}'
          : '${endpoint.mode.name}${endpoint.viaProxy ? '（平台代理）' : '（直连）'}';
      QuizDiag.log(QuizDiagStage.result, '自检：凭证检测完成', fields: {
        'mode': endpoint.mode.name,
        'proxy': endpoint.viaProxy,
      });
    } catch (_) {
      mode = '解析失败';
    }
    _lastCredentialMode = mode;
    if (!mounted) return;
    setState(() {
      _status = {..._status, '凭证模式': mode};
      _credentialChecking = false;
    });
  }

  Future<void> _probeCapture() async {
    setState(() => _probing = true);
    final watch = Stopwatch()..start();
    Uint8List? bytes;
    try {
      bytes = await QuizPluginEntry.captureRegionScreenshot();
    } catch (_) {
      bytes = null;
    }
    watch.stop();
    final ok = bytes != null && bytes.isNotEmpty;
    final text = ok
        ? '成功：${bytes.length} 字节，耗时 ${watch.elapsedMilliseconds}ms'
        : '失败：${watch.elapsedMilliseconds}ms 内没拿到截图'
              '（截图通道无响应，或无障碍服务被系统关掉了）';
    QuizDiag.log(
      QuizDiagStage.result,
      ok ? '自检：截图通道正常' : '自检：截图通道失败',
      fields: {'ms': watch.elapsedMilliseconds, 'bytes': bytes?.length ?? 0},
    );
    _lastProbe = text;
    if (!mounted) return;
    setState(() {
      _probe = text;
      _probing = false;
    });
  }

  String get _report => QuizPluginSelfCheckPage.buildReport(
    status: _status,
    probe: _probe,
    recent: _recent,
    important: _important,
    bankQuality: _quality?.describe(),
    screenRead: _screenRead?.reportLine,
    quizProbe: _quizProbe?.reportLine,
    quizProbeInput: _lastQuizProbeInput,
  );

  Future<void> _copyReport() async {
    await Clipboard.setData(ClipboardData(text: _report));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制，直接粘贴发给我即可')),
    );
  }

  Future<void> _clearLogs() async {
    await QuizDiag.clearAll();
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已清空本页日志')));
  }

  Widget _card({required String title, required List<Widget> children}) {
    return Card(
      margin: const EdgeInsets.only(bottom: AppTokens.spaceMd),
      child: Padding(
        padding: const EdgeInsets.all(AppTokens.spaceLg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: AppTokens.spaceSm),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _logBox(List<String> lines, String emptyText) {
    if (lines.isEmpty) {
      return Text(emptyText, style: Theme.of(context).textTheme.bodySmall);
    }
    return SelectableText(
      lines.join('\n'),
      style: const TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.5),
    );
  }

  /// 步骤标题：带序号与完成状态，让「卡在哪一步」一眼可见。
  Widget _stepHeader(String step, String label, bool done) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppTokens.spaceXs),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: done
                  ? AppTokens.success.withValues(alpha: 0.12)
                  : AppTokens.surfaceMuted,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              step,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: done ? AppTokens.success : AppTokens.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
            ),
          ),
          if (done) Icon(Icons.check_circle, size: 14, color: AppTokens.success),
        ],
      ),
    );
  }

  /// 读屏探针结论文本框。
  ///
  /// 失败时把原生给的 `detail` 原样显示 —— 它已经写明「哪种原因、该怎么办」，
  /// 在 UI 层再改写一遍只会丢信息。
  Widget _screenReadBox(QuizScreenReadOutcome o) {
    final color = o.ok ? AppTokens.success : AppTokens.danger;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppTokens.spaceMd),
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          color.withValues(alpha: 0.07),
          AppTokens.surface,
        ),
        borderRadius: BorderRadius.circular(AppTokens.radiusXs),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                o.ok ? Icons.check_circle_rounded : Icons.error_rounded,
                size: 18,
                color: color,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  o.headline,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: color,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.spaceXs),
          Text(
            '包名：${o.packageName.isEmpty ? '—' : o.packageName} · '
            '耗时 ${o.elapsedMs}ms · ${o.lines} 行',
            style: TextStyle(fontSize: 11, color: AppTokens.textSecondary),
          ),
          if (o.detail.isNotEmpty) ...[
            const SizedBox(height: AppTokens.spaceXs),
            Text(o.detail, style: const TextStyle(fontSize: 12, height: 1.4)),
          ],
          if (o.ok && o.text.isNotEmpty) ...[
            const SizedBox(height: AppTokens.spaceXs),
            // 读到的原文折叠起来：默认不占屏幕，但能展开核对
            // 「是不是真的读到了题」——这是判断读屏有没有用的直接证据。
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('读到的原文', style: TextStyle(fontSize: 12)),
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(AppTokens.spaceSm),
                    color: AppTokens.surfaceMuted,
                    child: SelectableText(
                      o.text,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 试搜结论：按等级上色，让用户不用读字就能看出「能不能用」。
  ///
  /// 四档颜色对应四种完全不同的下一步动作：
  ///   ok      绿 —— 正常，不必折腾
  ///   refused 橙 —— 库里有这题但护栏拒绝，去看题图 / 去补题图
  ///   miss    红 —— 库里没这题，去加题 / 换搜题方式
  ///   invalid 灰 —— 输入或引擎没就绪，不是产品问题
  Widget _probeResultBox(QuizProbeOutcome o) {
    final (Color color, IconData icon) = switch (o.verdict) {
      QuizProbeVerdict.ok => (AppTokens.success, Icons.check_circle_rounded),
      QuizProbeVerdict.refused => (AppTokens.warning, Icons.shield_rounded),
      QuizProbeVerdict.miss => (AppTokens.danger, Icons.search_off_rounded),
      QuizProbeVerdict.invalid => (AppTokens.textTertiary, Icons.help_rounded),
    };
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppTokens.spaceMd),
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          color.withValues(alpha: 0.07),
          AppTokens.surface,
        ),
        borderRadius: BorderRadius.circular(AppTokens.radiusXs),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: color),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  o.headline,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: color,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.spaceXs),
          SelectableText(
            o.detail,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('答题助手自检'),
        actions: [
          IconButton(
            tooltip: '重新检测',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(AppTokens.spaceLg),
              children: [
                _card(
                  title: '读屏依赖的条件',
                  children: [
                    ..._status.entries.map(
                      (e) => Padding(
                        padding: const EdgeInsets.only(
                          bottom: AppTokens.spaceXs,
                        ),
                        child: Text('· ${e.key}：${e.value}'),
                      ),
                    ),
                    const SizedBox(height: AppTokens.spaceSm),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        onPressed: _credentialChecking
                            ? null
                            : _probeCredential,
                        icon: _credentialChecking
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.key_outlined, size: 18),
                        label: Text(_credentialChecking ? '正在检测…' : '检测凭证'),
                      ),
                    ),
                  ],
                ),
                _card(
                  title: '题库质量（匹配不了时先看这里）',
                  children: [
                    Text(
                      _quality?.describe() ??
                          '题库统计读取失败（不影响读屏，可在题库页查看）',
                    ),
                    const SizedBox(height: AppTokens.spaceXs),
                    const Text(
                      '「会拒绝」= 题干和选项都一样、答案却矛盾，且没有题图，'
                      '只能拒绝作答（这类已自动改为直接问 AI 读屏，不再白等本地匹配）。'
                      '「选项可区分」= 题干相同但选项不同，能正常作答，不是问题。',
                    ),
                  ],
                ),
                _card(
                  title: '完整自证（读屏 → 搜题）',
                  children: [
                    const Text(
                      '分两步，哪一步断了就停在哪一步 —— 不用再靠猜。'
                      '第一步只读屏、不搜题；第二步用与真机相同的配置搜一次。',
                    ),

                    // ── 第一步：只读读屏 ──
                    const SizedBox(height: AppTokens.spaceSm),
                    _stepHeader('第 1 步', '无障碍能不能读到屏幕', _screenRead != null),
                    const Text(
                      '请先切到题目页再回来点（读的是「当前前台 App」的文字）。',
                      style: TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: AppTokens.spaceXs),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton.tonalIcon(
                        onPressed: _screenReading ? null : _runScreenRead,
                        icon: _screenReading
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.visibility_rounded, size: 18),
                        label: Text(_screenReading ? '正在读屏…' : '只读屏（不搜题）'),
                      ),
                    ),
                    if (_screenRead != null) ...[
                      const SizedBox(height: AppTokens.spaceXs),
                      _screenReadBox(_screenRead!),
                    ],

                    const SizedBox(height: AppTokens.spaceMd),
                    Divider(height: 1, color: AppTokens.divider),
                    const SizedBox(height: AppTokens.spaceMd),

                    // ── 第二步：用同一套配置搜一次 ──
                    _stepHeader('第 2 步', '题库能不能答出来', _quizProbe != null),
                    const Text(
                      '上面读到的题干已自动填入下方，也可自己改。',
                      style: TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: AppTokens.spaceXs),
                    TextField(
                      controller: _probeInputController,
                      minLines: 2,
                      maxLines: 4,
                      decoration: const InputDecoration(
                        hintText: '例如：驾驶这种机动车上路行驶属于什么行为?',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: AppTokens.spaceSm),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton.tonalIcon(
                        onPressed: _quizProbing ? null : _runQuizProbe,
                        icon: _quizProbing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.manage_search, size: 18),
                        label: Text(_quizProbing ? '正在搜…' : '搜一次'),
                      ),
                    ),
                    if (_quizProbe != null) ...[
                      const SizedBox(height: AppTokens.spaceXs),
                      _probeResultBox(_quizProbe!),
                    ],
                  ],
                ),
                _card(
                  title: '保活检查（手机上最容易踩的坑）',
                  children: [
                    const Text(
                      '系统会在后台清理「无障碍服务」——vivo / OPPO / 小米 / 华为等机型尤其常见。'
                      '服务被清掉后，点 AI 会表现为“没反应”，而上面第一格会显示“未启用”。',
                    ),
                    const SizedBox(height: AppTokens.spaceXs),
                    const Text(
                      '建议在系统设置里给 Box 放行：① 设置 → 电池 → 后台高耗电/后台耗电管理 → 允许后台运行；'
                      '② 设置 → 应用 → 自启动 → 允许。',
                    ),
                    const SizedBox(height: AppTokens.spaceSm),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        onPressed: () => QuizPluginEntry.requestAccessibility(),
                        icon: const Icon(Icons.accessibility_new, size: 18),
                        label: const Text('去无障碍设置'),
                      ),
                    ),
                  ],
                ),
                _card(
                  title: '截图通道自测',
                  children: [
                    Text(_probe),
                    const SizedBox(height: AppTokens.spaceSm),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton.tonalIcon(
                        onPressed: _probing ? null : _probeCapture,
                        icon: _probing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.screenshot_monitor, size: 18),
                        label: Text(_probing ? '正在截图…' : '截图自测'),
                      ),
                    ),
                  ],
                ),
                _card(
                  title: '最近日志（内存，含所有级别）',
                  children: [_logBox(_recent, '（还没有日志）')],
                ),
                _card(
                  title: '重要事件（落本机，重开 App 也还在）',
                  children: [_logBox(_important, '（没有重要事件）')],
                ),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _copyReport,
                        icon: const Icon(Icons.copy_all, size: 18),
                        label: const Text('复制结论'),
                      ),
                    ),
                    const SizedBox(width: AppTokens.spaceSm),
                    OutlinedButton(
                      onPressed: _clearLogs,
                      child: const Text('清空日志'),
                    ),
                  ],
                ),
                const SizedBox(height: AppTokens.spaceSm),
                Text(
                  '把「复制结论」的内容发给我，就能直接定位卡在哪一步。'
                  '（本页不显示任何令牌/口令）',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
    );
  }
}

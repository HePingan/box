part of './quiz_plugin_entry.dart';

class _AccessibilityStatusCard extends StatefulWidget {
  final Future<void> Function() onRequestAccessibility;

  const _AccessibilityStatusCard({required this.onRequestAccessibility});

  @override
  State<_AccessibilityStatusCard> createState() =>
      _AccessibilityStatusCardState();
}

class _AccessibilityStatusCardState extends State<_AccessibilityStatusCard> {
  bool _enabled = false;
  bool _checking = true;

  /// ⚠️ 2026-11-30 修复：原来这格只看「系统设置里的开关」，不看「服务是否真在跑」。
  ///
  /// 真机现场（1.21.72+429，12:26:39）：自检页大字写着
  ///   「无障碍服务：未启用 —— 读屏拿不到截图，请到设置开启」
  /// 而同一时刻的日志里，无障碍服务正在正常执行 PARSE、截图命令、
  /// 甚至 5 次 captureImageRegionScreenshot 超时回调 —— 服务明显是活的。
  ///
  /// 用户按提示去设置页，看到的开关又是开的，于是彻底卡死：
  /// 他无法理解「设置里开着」和「App 说没开」为什么同时成立，
  /// 也就不会去查真正的故障（截图超时 / 原生回调不到）。
  ///
  /// 现在分开报两个状态：开关（enabled）与服务在跑（running）。
  /// 两者不一致本身就是最有价值的信息 —— 那说明服务被 ROM 杀了。
  bool _running = false;
  bool _overlayView = false;
  bool _apiLevelOk = true;
  int _apiLevel = 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(covariant _AccessibilityStatusCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _refresh();
  }

  Future<void> _refresh() async {
    // 一次拿全：开关状态 + 服务是否真在跑 + 悬浮窗 + API 级别。
    // 老版本原生侧若只回 {'enabled':...}，下面各字段落到安全默认值，不崩。
    final diag = await QuizPluginEntry.accessibilityDiagnostics();
    final enabled = diag['enabled'] == true;
    final running = diag['running'] == true;
    final overlayView = diag['overlayView'] == true;
    final apiLevelOk = diag['apiLevelOk'] != false;
    final apiLevel = (diag['apiLevel'] as num?)?.toInt() ?? 0;
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _running = running;
      _overlayView = overlayView;
      _apiLevelOk = apiLevelOk;
      _apiLevel = apiLevel;
      _checking = false;
    });
  }


  @override
  Widget build(BuildContext context) {
    // 三种状态必须分开说，否则用户会被误导去改错的地方：
    //   · 开关关         → 去设置打开
    //   · 开关开但服务没跑 → 被 ROM 杀了（省电策略/后台清理），需重新开启或加白
    //   · 都正常但 API 低  → 系统版本不够 takeScreenshot，读屏永远拿不到图
    final String label;
    final Color color;
    if (_checking) {
      label = '正在检测无障碍权限...';
      color = Colors.grey;
    } else if (!_enabled) {
      label = '无障碍服务未启用';
      color = AppTokens.danger;
    } else if (!_running) {
      label = '开关是开的，但服务没在运行（可能被系统清理）';
      color = AppTokens.danger;
    } else if (!_apiLevelOk) {
      label = '服务在运行，但系统版本过低（API $_apiLevel，需 30+）无法截图';
      color = AppTokens.danger;
    } else {
      label = '无障碍服务已启用·运行中'
          '${_overlayView ? "·悬浮窗就绪" : ""}';
      color = AppTokens.success;
    }
    final action = _checking
        ? null
        : (_enabled && _running && _apiLevelOk)
        ? null
        : TextButton.icon(
            onPressed: () async {
              await widget.onRequestAccessibility();
              await _refresh();
            },
            icon: const Icon(Icons.open_in_new, size: 16),
            label: Text(_enabled ? '重新开启' : '去开启'),
          );

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        // 未启用时给一层浅红底：原来只有一行灰字 + 弱蓝色文字按钮，
        // 用户很容易直接划过去 —— 而这恰恰是「点了没反应」的头号原因。
        color: _checking
            ? AppTokens.surface
            : _enabled
            ? AppTokens.surface
            : Color.alphaBlend(
                AppTokens.danger.withValues(alpha: 0.06),
                AppTokens.surface,
              ),
        borderRadius: BorderRadius.circular(AppTokens.radiusSm),
        border: Border.all(
          color: _checking || _enabled
              ? AppTokens.divider
              : AppTokens.danger.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          Icon(
            _enabled
                ? Icons.support_agent_rounded
                : Icons.warning_amber_rounded,
            color: color,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                if (!_checking && !_enabled) ...[
                  const SizedBox(height: 2),
                  Text(
                    // 说清「不开会怎样」，而不是只说「未启用」。
                    '不开启时，读屏类搜题（无障碍读屏 / AI 读屏）都无法工作',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTokens.textSecondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          ?action,
        ],
      ),
    );
  }
}

class _QuizConfigSheet extends StatefulWidget {
  final QuizConfig initial;
  final ValueChanged<QuizConfig> onResult;

  const _QuizConfigSheet({required this.initial, required this.onResult});

  @override
  State<_QuizConfigSheet> createState() => _QuizConfigSheetState();
}

class _QuizConfigSheetState extends State<_QuizConfigSheet> {
  late QuizConfig _cfg;
  bool _saving = false;
  String? _remoteDenial;
  late final TextEditingController _ocrEndpointController;

  /// 正在探活 OCR 服务（开关旁边显示转圈）。
  bool _ocrProbing = false;

  /// 额度行（P3-4）：默认显示上次从响应头/服务端拿到的值，点刷新主动查。
  bool _quotaLoading = false;
  String _quotaText = QuizVisionUsage.describe();

  /// 主动查服务端额度。
  ///
  /// ⚠️ 用 `peek` 而不是 `resolve`：签发设备令牌是每 IP 每天 5 次的限额，
  /// 光打开设置页就签发会把读屏自己顶成 429（2026-10-01 踩过）。
  Future<void> _refreshQuota() async {
    setState(() => _quotaLoading = true);
    String text;
    try {
      final endpoint = await QuizVisionCredentialResolver().peek(_cfg);
      final config =
          await QuizVisionServerConfigClient().fetch(endpoint);
      text = config?.describeQuota() ?? QuizVisionUsage.describe();
    } catch (_) {
      text = QuizVisionUsage.describe();
    }
    if (!mounted) return;
    setState(() {
      _quotaText = text;
      _quotaLoading = false;
    });
  }
  late final TextEditingController _ocrTokenController;
  late final TextEditingController _apiUrlController;
  late final TextEditingController _apiKeyController;
  late final TextEditingController _apiModelController;

  /// 当前选中的预置服务商 id（[quizVisionPresets]）。
  ///
  /// ⚠️ 2026-12-01 用户要求「列几个常用的 api 接口，比如 deepseek，
  /// 我只需要填入密钥，然后增加一个获取模型名称，我选择就能直接使用」。
  /// 原来只有三个空输入框，用户得自己知道各家的兼容地址和模型名 ——
  /// 对非技术用户等于不可用。
  String _presetId = 'platform';

  /// 「获取模型」的进行态与结果。
  bool _modelsLoading = false;
  String _modelsError = '';
  List<String> _fetchedModels = const [];

  /// 模型下拉的当前值（可能与 _cfg.apiModel 不同步：用户尚未保存）。
  String? _selectedModel;

  @override
  void initState() {
    super.initState();
    _cfg = widget.initial;
    _ocrEndpointController = TextEditingController(text: _cfg.ocrEndpoint);
    _ocrTokenController = TextEditingController(text: _cfg.ocrToken);
    _apiUrlController = TextEditingController(text: _cfg.apiUrl);
    _apiModelController = TextEditingController(text: _cfg.apiModel);
    _apiKeyController = TextEditingController(text: _cfg.apiKey);
    _presetId = _resolveInitialPreset();
    _selectedModel =
        _cfg.apiModel.trim().isEmpty ? null : _cfg.apiModel.trim();
    _loadRemoteDenial();
  }

  /// 按已保存的地址反查服务商；认不出就落「自定义」。
  String _resolveInitialPreset() {
    final url = _cfg.apiUrl.trim();
    if (url.isEmpty) return 'platform';
    final preset = quizVisionPresetByBaseUrl(url);
    return preset?.id ?? 'custom';
  }

  /// 选择预置服务商：自动落地址、清空模型列表（不同家不通用）。
  void _onPickPreset(String id) {
    final preset = quizVisionPresetById(id);
    setState(() {
      _presetId = preset.id;
      _modelsError = '';
      _fetchedModels = const [];
      _apiUrlController.text = preset.baseUrl;
      _cfg = _cfg.copyWith(apiUrl: preset.baseUrl);
      if (preset.id == 'platform') {
        // 平台通道：地址/Key/模型全部留空，由服务端决定。
        _apiKeyController.clear();
        _apiModelController.clear();
        _cfg = _cfg.copyWith(apiKey: '', apiModel: '');
        _selectedModel = null;
      } else {
        _selectedModel = null;
        _apiModelController.clear();
        _cfg = _cfg.copyWith(apiModel: '');
        // 该家自带兜底模型时，预填第一个**支持识图**的，省得用户空着没法用。
        final fallback = preset.knownModels
            .where((m) => m.supportsImage)
            .map((m) => m.id)
            .toList();
        if (fallback.isNotEmpty) {
          _selectedModel = fallback.first;
          _apiModelController.text = fallback.first;
          _cfg = _cfg.copyWith(apiModel: fallback.first);
        }
      }
    });
  }

  /// 「获取模型」：调 `GET {base}/models`，把结果塞进下拉。
  Future<void> _fetchModels() async {
    final base = _apiUrlController.text.trim();
    final key = _apiKeyController.text.trim();
    setState(() {
      _modelsLoading = true;
      _modelsError = '';
    });
    final result = await QuizModelListClient().fetch(
      baseUrl: base,
      apiKey: key,
    );
    if (!mounted) return;
    setState(() {
      _modelsLoading = false;
      if (result.isSuccess) {
        _fetchedModels = result.models;
        _modelsError = '';
        // 已选的模型若不在列表里（换了服务商），清掉避免保存了不存在的模型。
        if (_selectedModel != null && !result.models.contains(_selectedModel)) {
          _selectedModel = null;
          _apiModelController.clear();
          _cfg = _cfg.copyWith(apiModel: '');
        }
      } else {
        _modelsError = result.error;
        _fetchedModels = const [];
        // 拉不到就用该家的兜底模型（内置表里已知支持识图的那几个）。
        final preset = quizVisionPresetById(_presetId);
        if (preset.knownModels.isNotEmpty) {
          _fetchedModels =
              preset.knownModels.map((m) => m.id).toList(growable: false);
        }
      }
    });
  }

  /// 模型是否可能不支持识图（用于选中后给一句提示）。
  String _modelWarning(String modelId) {
    if (modelId.isEmpty) return '';
    if (looksLikeTextOnlyModel(modelId)) {
      return '⚠️ 该模型是纯文本模型，答题助手要发截图，选它答不了题';
    }
    if (!looksLikeVisionModel(modelId)) {
      // 启发式猜不准 —— 只给轻提示，不阻止。
      return '提示：未能确认该模型支持识图；若识别失败请换带 VL / vision 的模型';
    }
    return '';
  }

  Future<void> _loadRemoteDenial() async {
    final denial = await PluginGate.denial(
      PluginIds.quizAnswer,
      highRisk: false,
    );
    if (mounted) setState(() => _remoteDenial = denial);
  }

  Widget _overlayPresetButton(String label, double width, double height) {
    final selected = _cfg.overlayWidth == width && _cfg.overlayHeight == height;
    return ChoiceChip(
      label: Text(label),
      selected: selected,
      onSelected: (_) {
        setState(
          () =>
              _cfg = _cfg.copyWith(overlayWidth: width, overlayHeight: height),
        );
        QuizPluginEntry.setOverlaySize(width, height);
      },
    );
  }

  /// 当前尺寸是否**完全不等于**任何预设。
  ///
  /// ⚠️ 2026-12-01 用户第三张截图暴露的一个体验坑：
  /// 用户用右下手柄拖过悬浮窗后，`overlayWidth/Height` 变成任意值，
  /// 于是三个预设 Chip **全都不亮** —— 看起来像"预设坏了/没生效"。
  /// 实际上预设是好的，只是当前尺寸确实不是预设值。
  ///
  /// 这种情况补一句「当前：自定义」，让"没亮"有解释。
  bool get _sizeIsCustom {
    const presets = [(280.0, 230.0), (320.0, 300.0), (400.0, 380.0)];
    for (final (w, h) in presets) {
      if (_cfg.overlayWidth == w && _cfg.overlayHeight == h) return false;
    }
    return true;
  }

  /// 主开关打开时，用一句话说明「现在到底靠什么方式搜题」。
  ///
  /// 用户看着主开关是「开」却不出答案时，最常见的原因是他其实只开了
  /// 无障碍读屏、但无障碍服务被 ROM 杀了；或者只开了 OCR 而 OCR 服务
  /// 探活失败。把生效方式直接写在主开关副标题上，比让他去翻三个子开关快。
  String _activeModesLabel() {
    final modes = <String>[
      if (_cfg.accessibilityCapture) '无障碍读屏',
      if (_cfg.ocrSearch) 'OCR 截图',
      if (_cfg.allowExternalApi) 'AI 读屏',
    ];
    if (modes.isEmpty) return '未选择任何搜题方式';
    return modes.join(' + ');
  }

  /// 折叠分区：把平铺的十几项设置收进可展开卡片，默认收起，减少滚动。
  Widget _section(
    BuildContext context, {
    required String title,
    required IconData icon,
    bool initiallyExpanded = false,
    required List<Widget> children,
  }) {
    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: Container(
        margin: const EdgeInsets.only(bottom: AppTokens.spaceSm),
        decoration: BoxDecoration(
          color: AppTokens.surface,
          borderRadius: BorderRadius.circular(AppTokens.radiusSm),
          border: Border.all(color: AppTokens.divider),
        ),
        child: ExpansionTile(
          initiallyExpanded: initiallyExpanded,
          tilePadding: const EdgeInsets.symmetric(horizontal: 14),
          childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          leading: Icon(icon, size: 20, color: AppTokens.textSecondary),
          title: Text(title, style: Theme.of(context).textTheme.titleSmall),
          children: children,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _ocrEndpointController.dispose();
    _ocrTokenController.dispose();
    _apiUrlController.dispose();
    _apiModelController.dispose();
    _apiKeyController.dispose();
    super.dispose();
  }

  /// 打开 OCR 前先探活。
  ///
  /// 真事：默认端点 `ocr.hpa888.top` 是自签证书 + 本机 nginx 无 vhost，
  /// 探活必然失败；以前默认开启 ⇒ 新用户每道题先跑一次必然失败的 OCR。
  /// 现在默认关闭，只有探通了才允许打开——把「配了但不生效」变成「当场告诉你为什么」。
  Future<void> _onToggleOcrSearch(bool v) async {
    if (!v) {
      setState(() => _cfg = _cfg.copyWith(
            ocrSearch: false,
            enabled: _cfg.accessibilityCapture,
          ));
      return;
    }
    final endpoint = _ocrEndpointController.text.trim().isEmpty
        ? _cfg.ocrEndpoint
        : _ocrEndpointController.text.trim();
    setState(() => _ocrProbing = true);
    final reason = await QuizOcrClient.probeHealth(
      endpoint,
      token: _cfg.ocrToken,
    );
    if (!mounted) return;
    setState(() => _ocrProbing = false);
    if (reason != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('OCR 服务不可用，未开启：$reason'),
          duration: const Duration(seconds: 6),
        ),
      );
      return;
    }
    setState(() => _cfg = _cfg.copyWith(ocrSearch: true, enabled: true));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('OCR 服务可用，已开启')),
    );
  }

  @override
  Widget build(BuildContext context) {
    // ⚠️ 这里必须**直接取色板**，不能另写一份硬编码颜色：
    // 旧实现给了 6 个色块而 QuizConfig.themeColors 只有 5 色，导致点第 6 个
    // 永不显示选中态、存进去的 index=5 又被渲染成第 1 个颜色（bug 已修）。
    const colorOptions = QuizConfig.themeColors;

    return SafeArea(
      child: SingleChildScrollView(
        padding:
            MediaQuery.of(context).viewInsets +
            const EdgeInsets.all(AppTokens.spaceXl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶部固定：标题 + 无障碍状态 + 主开关（最常用，不折叠）
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('答题助手设置', style: Theme.of(context).textTheme.titleMedium),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: AppTokens.spaceMd),
            _AccessibilityStatusCard(
              onRequestAccessibility: () =>
                  QuizPluginEntry.requestAccessibility(),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.health_and_safety_outlined, size: 20),
              title: const Text('自检 & 最近日志'),
              subtitle: const Text('读屏卡在哪一步、截图通道通不通，这里能看、能一键复制'),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => QuizPluginSelfCheckPage(),
                ),
              ),
            ),
            const SizedBox(height: AppTokens.spaceSm),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('启用答题助手'),
              subtitle: Text(
                _remoteDenial == null
                    ? (_cfg.enabled
                        ? '已生效：${_activeModesLabel()}'
                        : '关闭时下面各项的设置会保留，但不会工作')
                    : '远程已禁用：$_remoteDenial',
              ),
              value: _cfg.enabled && _remoteDenial == null,
              onChanged: _remoteDenial != null
                  ? null
                  : (v) => setState(
                      () => _cfg = _cfg.copyWith(
                        enabled: v,
                        accessibilityCapture: v
                            ? true
                            : _cfg.accessibilityCapture,
                      ),
                    ),
            ),
            const SizedBox(height: AppTokens.spaceSm),

            // 折叠区 1：题库与搜题方式（默认展开，最核心）
            _section(
              context,
              title: '题库与搜题方式',
              icon: Icons.search_rounded,
              initiallyExpanded: true,
              children: [
                const _CloudQuizBankCard(),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('收到题目自动搜题'),
                  subtitle: Text(
                    _cfg.enabled
                        ? '关闭后仅展示当前捕获内容，手动触发搜题'
                        : '已打开设定，但「启用答题助手」关闭中，暂不生效',
                  ),
                  value: _cfg.autoSearch,
                  onChanged: (v) =>
                      setState(() => _cfg = _cfg.copyWith(autoSearch: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('无障碍读屏搜题'),
                  subtitle: const Text(
                    '由无障碍服务读取屏幕题目文本后搜题（抗屏蔽，推荐）。关闭后改用 OCR 截图搜题。',
                  ),
                  value: _cfg.accessibilityCapture,
                  onChanged: (v) => setState(
                    () => _cfg = _cfg.copyWith(
                      accessibilityCapture: v,
                      enabled: v || _cfg.ocrSearch,
                    ),
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('OCR 截图搜题'),
                  subtitle: const Text(
                    '截屏识别区域→OCR→搜题，不依赖读屏文本。需 Android 11+，对加密/防截屏页面无效。'
                    '默认关闭：开启前会先探活 OCR 服务，探不通不让开（否则每题都会先白跑一次）。',
                  ),
                  value: _cfg.ocrSearch,
                  onChanged: _ocrProbing ? null : _onToggleOcrSearch,
                ),
                if (_ocrProbing)
                  const Padding(
                    padding: EdgeInsets.only(left: 4, bottom: 6),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        SizedBox(width: 8),
                        Text(
                          '正在探活 OCR 服务…',
                          style: TextStyle(fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                if (_cfg.ocrSearch) ...[
                  const SizedBox(height: AppTokens.spaceSm),
                  TextField(
                    decoration: const InputDecoration(
                      labelText: 'OCR 服务地址',
                      hintText: 'https://ocr.hpa888.top',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    controller: _ocrEndpointController,
                    onChanged: (v) => _cfg = _cfg.copyWith(ocrEndpoint: v),
                  ),
                  const SizedBox(height: AppTokens.spaceSm),
                  TextField(
                    decoration: const InputDecoration(
                      labelText: 'OCR Token（可选）',
                      hintText: '留空则免密',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    obscureText: true,
                    controller: _ocrTokenController,
                    onChanged: (v) => _cfg = _cfg.copyWith(ocrToken: v),
                  ),
                ],
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('允许外部网络搜题'),
                  subtitle: const Text(
                    '开启后，本地题库未命中的题会截图交给 AI 读屏作答（含读图题）。'
                    '地址与密钥留空即走平台代理——密钥由服务端保管，客户端不内置。',
                  ),
                  value: _cfg.allowExternalApi,
                  onChanged: (v) =>
                      setState(() => _cfg = _cfg.copyWith(allowExternalApi: v)),
                ),
                if (_cfg.allowExternalApi)
                  Padding(
                    padding: const EdgeInsets.only(top: AppTokens.spaceXs),
                    child: Row(
                      children: [
                        Icon(
                          Icons.check_circle_outline_rounded,
                          size: 16,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '当前走平台代理（密钥在服务端，未登录也可用），填下方自定义地址可覆盖',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      ],
                    ),
                  ),
                // P3-4（2026-11-18）：额度可见 —— 让用户在设置页就能看到「今天还能读几次」，
                // 不必等额度用完才从 429 里猜，也不用进自检页。
                // 数据来自 `GET /api/quiz/vision/config`（有身份才回用量）。
                if (_cfg.allowExternalApi)
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppTokens.spaceXs),
                    child: Row(
                      children: [
                        Icon(
                          Icons.data_usage_rounded,
                          size: 16,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _quotaText,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                        if (_quotaLoading)
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: '刷新额度',
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            onPressed: _refreshQuota,
                          ),
                      ],
                    ),
                  ),
                // 高级项折叠：默认端点可用时，绝大多数用户不需要碰这两项。
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: AppTokens.spaceSm),
                  initiallyExpanded:
                      _cfg.apiUrl.trim().isNotEmpty || _cfg.apiKey.trim().isNotEmpty,
                  title: Text(
                    '自定义 API 通道（高级）',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  subtitle: Text(
                    _presetId == 'platform'
                        ? '当前：平台通道（不用填 Key）'
                        : '当前：${quizVisionPresetById(_presetId).label}',
                  ),
                  children: [
                    // ① 先选服务商 —— 用户只需要这一步 + 填密钥。
                    Text(
                      '选择服务商',
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                    const SizedBox(height: AppTokens.spaceXs),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final p in quizVisionPresets)
                          ChoiceChip(
                            label: Text(p.label),
                            selected: _presetId == p.id,
                            onSelected: _cfg.allowExternalApi
                                ? (_) => _onPickPreset(p.id)
                                : null,
                          ),
                      ],
                    ),
                    if (quizVisionPresetById(_presetId).hint.isNotEmpty) ...[
                      const SizedBox(height: AppTokens.spaceXs),
                      Text(
                        quizVisionPresetById(_presetId).hint,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: _presetId == 'deepseek'
                                  ? AppTokens.amber
                                  : AppTokens.textSecondary,
                            ),
                      ),
                    ],
                    const SizedBox(height: AppTokens.spaceMd),

                    // ② API Key —— 绝大多数服务商只需要填这一项。
                    if (_presetId != 'platform')
                      TextField(
                        enabled: _cfg.allowExternalApi,
                        decoration: InputDecoration(
                          labelText: 'API Key',
                          hintText: quizVisionPresetById(_presetId).keyHint,
                          helperText: '密钥只存在本机，不会上传',
                          border: const OutlineInputBorder(),
                          isDense: true,
                          suffixIcon: quizVisionPresetById(_presetId).docsUrl.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.open_in_new_rounded, size: 18),
                                  tooltip: '去获取 Key',
                                  onPressed: () {
                                    final url = quizVisionPresetById(_presetId).docsUrl;
                                    Clipboard.setData(ClipboardData(text: url));
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(content: Text('已复制获取 Key 的地址：$url')),
                                    );
                                  },
                                )
                              : null,
                        ),
                        obscureText: true,
                        controller: _apiKeyController,
                        onChanged: (v) => _cfg = _cfg.copyWith(apiKey: v),
                      ),
                    if (_presetId != 'platform')
                      const SizedBox(height: AppTokens.spaceMd),

                    // ③ 地址：预置服务商自动填好，仍可改（自建反代等场景）。
                    TextField(
                      enabled: _cfg.allowExternalApi,
                      decoration: const InputDecoration(
                        labelText: 'API 地址',
                        hintText: 'https://flr.hpa888.top/v1',
                        helperText: 'OpenAI 兼容地址（不含 /chat/completions）；'
                            '选上面的服务商会自动填好，一般不用改',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      controller: _apiUrlController,
                      onChanged: (v) {
                        final matched = quizVisionPresetByBaseUrl(v);
                        setState(() {
                          _cfg = _cfg.copyWith(apiUrl: v);
                          // 用户把地址改成了别家，就把选择器同步过去。
                          _presetId = v.trim().isEmpty
                              ? 'platform'
                              : (matched?.id ?? 'custom');
                        });
                      },
                    ),
                    const SizedBox(height: AppTokens.spaceMd),

                    // ④ 模型：获取 → 下拉选择。也可手填。
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '模型',
                            style: Theme.of(context).textTheme.labelMedium,
                          ),
                        ),
                        if (_cfg.allowExternalApi && _presetId != 'platform')
                          TextButton.icon(
                            onPressed: _modelsLoading ? null : _fetchModels,
                            icon: _modelsLoading
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.download_rounded, size: 18),
                            label: Text(_modelsLoading ? '获取中…' : '获取模型'),
                          ),
                      ],
                    ),
                    if (_fetchedModels.isNotEmpty || _selectedModel != null)
                      DropdownButtonFormField<String>(
                        initialValue: _selectedModel,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          labelText: '选择模型',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        items: [
                          for (final m in _fetchedModels)
                            DropdownMenuItem(
                              value: m,
                              child: Text(
                                m,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: looksLikeVisionModel(m) || _presetId == 'platform'
                                      ? null
                                      : AppTokens.textSecondary,
                                ),
                              ),
                            ),
                          // 用户手填了列表外的模型名：也要能显示出来，否则下拉绑不上值。
                          if (_selectedModel != null &&
                              !_fetchedModels.contains(_selectedModel))
                            DropdownMenuItem(
                              value: _selectedModel,
                              child: Text(
                                '${_selectedModel!}（手填）',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: _cfg.allowExternalApi
                            ? (v) {
                                setState(() {
                                  _selectedModel = v;
                                  _apiModelController.text = v ?? '';
                                  _cfg = _cfg.copyWith(apiModel: v ?? '');
                                });
                              }
                            : null,
                      ),
                    if (_modelsError.isNotEmpty) ...[
                      const SizedBox(height: AppTokens.spaceXs),
                      Text(
                        _modelsError,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppTokens.warning,
                            ),
                      ),
                    ],
                    if (_modelWarning(_apiModelController.text).isNotEmpty) ...[
                      const SizedBox(height: AppTokens.spaceXs),
                      Text(
                        _modelWarning(_apiModelController.text),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppTokens.warning,
                            ),
                      ),
                    ],
                    const SizedBox(height: AppTokens.spaceXs),
                    // 手填兜底：某些服务不提供 /models，或用户想填列表外的 id。
                    TextField(
                      enabled: _cfg.allowExternalApi,
                      decoration: const InputDecoration(
                        labelText: '或手动填写模型名',
                        hintText: 'qodercn/qfmodel',
                        helperText: '留空用默认 qodercn/qfmodel；'
                            '走平台代理时此项被服务端覆盖',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      controller: _apiModelController,
                      onChanged: (v) {
                        setState(() {
                          _cfg = _cfg.copyWith(apiModel: v);
                          _selectedModel = v.trim().isEmpty ? null : v.trim();
                        });
                      },
                    ),
                  ],
                ),
              ],
            ),

            // 折叠区 3：自动学习（答错自动入库）
            _section(
              context,
              title: '自动学习',
              icon: Icons.school_rounded,
              children: [
                // ⚠️ 2026-12-01 用户需求：
                //   「答对的题会自动跳到下一道题继续作答，只有答错了会停留到
                //     这道题，然后把这道题正确的题目信息及答案存入本地题库，
                //     如果有相同题目的题就把答案更新帮我覆盖服务端，
                //     如果是新题就追加更新题库」
                //
                // 已确认的策略：**先入本地库 + 弹一次确认，确认后才推服务端**。
                // 所以这个开关默认关 —— 它会写题库、进而推服务端，
                // 用户没主动开之前绝不能自己动数据。
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('答错时自动学习正确答案'),
                  subtitle: const Text(
                    '只在你答错后记（此时 App 会停在本题并显示正确答案）。'
                    '先存本地，确认后才推服务端',
                  ),
                  value: _cfg.learnOnWrong,
                  onChanged: (v) async {
                    setState(() => _cfg = _cfg.copyWith(learnOnWrong: v));
                    await QuizPluginEntry.saveConfig(_cfg);
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            v
                                ? '已开启：答错后自动记录正确答案（存本地，待你确认再上传）'
                                : '已关闭：不再自动学习',
                          ),
                        ),
                      );
                    }
                  },
                ),
                if (_cfg.learnOnWrong) ...[
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('没答错也记（只看答案）'),
                    subtitle: const Text(
                      '读到正确答案就入库，不必等你答错。'
                      '信号比答错弱，建议先观察一阵再开',
                    ),
                    value: _cfg.learnFromAnswerOnly,
                    onChanged: (v) async {
                      setState(
                        () => _cfg = _cfg.copyWith(learnFromAnswerOnly: v),
                      );
                      await QuizPluginEntry.saveConfig(_cfg);
                    },
                  ),
                  const SizedBox(height: AppTokens.spaceXs),
                  // 待确认队列：用户确认后才推服务端
                  _LearnPendingList(
                    onChanged: () => setState(() {}),
                  ),
                ] else
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '开启后：答错的题会把「题干 + 选项 + 正确答案」存进本地题库；'
                      '已有同题会更新答案，新题会追加。都先落本地，你确认后才上传。',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppTokens.textSecondary,
                      ),
                    ),
                  ),
              ],
            ),

            // 折叠区 2：捕获与考试模式
            _section(
              context,
              title: '捕获与考试模式',
              icon: Icons.tune_rounded,
              children: [
                // ⚠️ 2026-12-01 用户反馈「还是答题插件页面这里可以如何精简优化，
                // UI和功能方面」。
                //
                // 原「捕获与考试模式」6 项里 4 项是**技术参数**，而且其中 3 项
                // 调错就直接坏掉搜题：
                //   · 过滤无关文本 —— 关掉后「上一题/下一题/设置」等界面噪声
                //     会被当成题干送进检索；Kotlin 侧 `!filterNoise` 直接跳过
                //     关键词闸门（QuizAccessibilityService:5315）
                //   · 最大捕获行数 —— take(n) 截断题干，调小必然丢题干尾部
                //   · 调试捕获文本 —— 开了会把原始文本塞进悬浮窗，正常答题时
                //     看着像出 bug
                //   · 包名白名单 —— 普通用户不知道自己的驾考 App 包名叫什么
                //
                // 精简口径：**普通用户只留「要什么效果」，技术参数进高级折叠**。
                // 不是删掉 —— 出问题时仍要能调（用户本人是技术型管理员，
                // 曾经就在真机上调过这些）。
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('离开 App 自动进考试模式'),
                  subtitle: const Text('切到驾考 App 时自动缩小为「仅答案」，回到 box 恢复'),
                  value: _cfg.autoExamOnLeaveApp,
                  onChanged: (v) async {
                    setState(() => _cfg = _cfg.copyWith(autoExamOnLeaveApp: v));
                    // 立即落盘并通知原生，悬浮窗马上按新规则重算
                    await QuizPluginEntry.saveConfig(_cfg);
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            v ? '已开启：离开 App 自动进入考试模式' : '已关闭：不再自动进入考试模式',
                          ),
                          duration: const Duration(seconds: 2),
                        ),
                      );
                    }
                  },
                ),
                if (_cfg.autoExamOnLeaveApp) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppTokens.spaceXs),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '考试窗大小',
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                        ),
                        SegmentedButton<String>(
                          style: const ButtonStyle(
                            visualDensity: VisualDensity.compact,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          segments: const [
                            ButtonSegment(value: 'small', label: Text('小')),
                            ButtonSegment(value: 'standard', label: Text('标准')),
                            ButtonSegment(value: 'large', label: Text('大')),
                          ],
                          selected: {_cfg.examOverlaySize},
                          onSelectionChanged: (value) async {
                            final size = value.first;
                            setState(
                              () => _cfg = _cfg.copyWith(examOverlaySize: size),
                            );
                            // 立即落盘并通知原生：当前考试窗立刻换尺寸。
                            await QuizPluginEntry.saveConfig(_cfg);
                          },
                        ),
                      ],
                    ),
                  ),
                  // 原来这里是一段 40 多字的说明 + 一个两行输入框，把区块撑得很高。
                  // 白名单是「知道包名的人才会用」的功能，收进下面的高级区。
                ],
                // 技术参数统一折叠：默认看不到，出问题时才展开。
                _section(
                  context,
                  title: '高级（一般不用改）',
                  icon: Icons.build_outlined,
                  children: [
                    TextFormField(
                      initialValue: _cfg.autoExamPackages,
                      decoration: const InputDecoration(
                        labelText: '考试模式包名白名单',
                        hintText: '留空=所有第三方 App 都算；多个包名用逗号分隔',
                        helperText: '只在「自动考试模式」误判时填。'
                            '填了以后只有这些 App 会触发自动考试模式',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      maxLines: 2,
                      onChanged: (v) => setState(
                        () => _cfg = _cfg.copyWith(autoExamPackages: v),
                      ),
                    ),
                    const SizedBox(height: AppTokens.spaceSm),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('过滤无关文本'),
                      subtitle: const Text(
                        '把「上一题/下一题/设置」这类界面文字剔掉。'
                        '关闭后可能把噪声当题目——除非在排查问题，别关',
                      ),
                      value: _cfg.filterNoise,
                      onChanged: (v) =>
                          setState(() => _cfg = _cfg.copyWith(filterNoise: v)),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text('最大捕获行数'),
                      subtitle: Text(
                        '当前 ${_cfg.maxCaptureLines.clamp(1, 20)} 行：'
                        '无障碍一次最多读几行。调小可能截断长题干',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppTokens.textSecondary,
                            ),
                      ),
                      trailing: SizedBox(
                        width: 120,
                        child: Slider(
                          min: 1,
                          max: 20,
                          divisions: 19,
                          label: '${_cfg.maxCaptureLines} 行',
                          value: _cfg.maxCaptureLines.clamp(1, 20).toDouble(),
                          onChanged: (v) => setState(
                            () => _cfg = _cfg.copyWith(maxCaptureLines: v.round()),
                          ),
                        ),
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('调试：在悬浮窗显示捕获原文'),
                      subtitle: const Text(
                        '排查"读到了什么"时用。正常答题请关掉——'
                        '开着会让悬浮窗显示原始文本，看着像出错',
                      ),
                      value: _cfg.debugCapture,
                      onChanged: (v) =>
                          setState(() => _cfg = _cfg.copyWith(debugCapture: v)),
                    ),
                  ],
                ),
              ],
            ),

            // 折叠区 3：外观与显示
            _section(
              context,
              title: '外观与显示',
              icon: Icons.palette_outlined,
              children: [
                Text('显示模式', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(
                      value: 'accessibility',
                      label: Text('无障碍悬浮'),
                      icon: Icon(Icons.accessibility_new),
                    ),
                    ButtonSegment(
                      value: 'notification',
                      label: Text('通知'),
                      icon: Icon(Icons.notifications),
                    ),
                    ButtonSegment(
                      value: 'manual',
                      label: Text('手动'),
                      icon: Icon(Icons.edit_note),
                    ),
                  ],
                  selected: {_cfg.displayMode},
                  onSelectionChanged: (values) {
                    setState(
                      () => _cfg = _cfg.copyWith(displayMode: values.first),
                    );
                  },
                ),
                const SizedBox(height: 6),
                Text(
                  _displayModeHint(_cfg.displayMode),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: AppTokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppTokens.spaceMd),
                // ⚠️ 2026-12-01 精简（用户第三张截图）：
                //
                // 原来「主题色 5 个色圈」平铺在首屏。但**悬浮窗上长按标题栏
                // 就能直接循环换色**（cycleThemeColor，会 toast「主题色 2/5」），
                // 那才是自然的使用路径 —— 看着窗换色，比在这排色圈里选再回头看效果准。
                //
                // 更要紧的是：这两条路径原来**各存各的**（原生存颜色值、Dart 存索引），
                // 长按换色后进设置页看到的还是旧勾选，一保存颜色就跳回去。
                // 已在 cycleThemeColor 里补了回写，两边同源。
                //
                // 所以这里收进高级：色圈仍可精确指定，但首屏让位给"拖/长按"这些直接操作。
                const SizedBox(height: AppTokens.spaceSm),
                Text('悬浮窗外观', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Icon(Icons.opacity, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Slider(
                        value: _cfg.overlayOpacity,
                        min: 0.3,
                        max: 1.0,
                        divisions: 14,
                        label: '${(_cfg.overlayOpacity * 100).round()}%',
                        onChanged: (v) {
                          setState(
                            () => _cfg = _cfg.copyWith(overlayOpacity: v),
                          );
                          QuizPluginEntry.setOverlayOpacity(v);
                        },
                      ),
                    ),
                    SizedBox(
                      width: 48,
                      child: Text(
                        '${(_cfg.overlayOpacity * 100).round()}%',
                        textAlign: TextAlign.end,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppTokens.spaceSm),
                // ⚠️ 2026-12-01 精简：原来这里是「宽 240~480 滑块 + 高 180~520 滑块
                // + 3 个预设 + 恢复推荐」共 6 个控件做同一件事。
                //
                // 而用户**根本不需要在这里调尺寸** —— 悬浮窗右下角就有拖拽手柄，
                // 边看边拉比看着数字调准得多（上一条反馈刚加的）。
                // 留 3 个预设 + 恢复，覆盖"想快速换个大小"的场景；
                // 精确到像素的滑块收进高级，只在预设都不合适时才用。
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    _overlayPresetButton('紧凑', 280, 230),
                    _overlayPresetButton('标准', 320, 300),
                    _overlayPresetButton('大窗', 400, 380),
                    OutlinedButton.icon(
                      onPressed: () async {
                        await QuizPluginEntry.resetOverlaySize();
                        if (mounted) {
                          setState(
                            () => _cfg = _cfg.copyWith(
                              overlayWidth: 320,
                              overlayHeight: 300,
                            ),
                          );
                        }
                      },
                      icon: const Icon(Icons.restart_alt, size: 16),
                      label: const Text('恢复推荐'),
                    ),
                  ],
                ),
                if (_sizeIsCustom)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '当前：自定义 ${_cfg.overlayWidth.round()}×'
                      '${_cfg.overlayHeight.round()}dp（拖拽出来的尺寸）',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppTokens.textSecondary,
                      ),
                    ),
                  ),
                const SizedBox(height: AppTokens.spaceXs),
                Text(
                  '也可以直接在悬浮窗上拖：按住标题栏移动位置，'
                  '右下手柄拉大拉小。尺寸会记住。',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: AppTokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppTokens.spaceSm),
                _section(
                  context,
                  title: '精细调整（一般不用改）',
                  icon: Icons.tune_rounded,
                  children: [
                    Text('主题色',
                        style: Theme.of(context).textTheme.labelMedium),
                    const SizedBox(height: 8),
                    Text(
                      '也可以直接在悬浮窗上长按标题栏循环换色',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppTokens.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        for (var i = 0; i < colorOptions.length; i++)
                          GestureDetector(
                            onTap: () => setState(
                              () => _cfg = _cfg.copyWith(themeColorIndex: i),
                            ),
                            child: Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color: colorOptions[i],
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: _cfg.themeColorIndex == i
                                      ? AppTokens.textPrimary
                                      : Colors.transparent,
                                  width: 3,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: AppTokens.spaceMd),
                    _OverlayDimensionSlider(
                      icon: Icons.width_normal_rounded,
                      label: '宽度',
                      value: _cfg.overlayWidth.clamp(240, 480),
                      min: 240,
                      max: 480,
                      onChanged: (v) {
                        setState(() => _cfg = _cfg.copyWith(overlayWidth: v));
                        QuizPluginEntry.setOverlaySize(v, _cfg.overlayHeight);
                      },
                    ),
                    _OverlayDimensionSlider(
                      icon: Icons.height_rounded,
                      label: '高度',
                      value: _cfg.overlayHeight.clamp(180, 520),
                      min: 180,
                      max: 520,
                      onChanged: (v) {
                        setState(() => _cfg = _cfg.copyWith(overlayHeight: v));
                        QuizPluginEntry.setOverlaySize(_cfg.overlayWidth, v);
                      },
                    ),
                    Text(
                      '提示：宽高会被「在悬浮窗上拖拽」覆盖 —— '
                      '拖过一次之后以拖出来的为准。',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppTokens.textSecondary,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: AppTokens.spaceMd),

            // 底部固定：操作按钮
            //
            // ⚠️ 2026-12-01 精简：原来三个**等宽**按钮 框选识别 / 框选题图 / 保存，
            // 两个"框选"占掉 2/3 宽度，而它们是一次性设置（装好 App 配一次），
            // 「保存」才是每次进来都要点的。三等分让主操作看起来和次要操作一样重。
            //
            // 现在：保存占满一行（主操作，拇指最容易够到的高度），
            // 两个框选降为下面一行的小按钮 —— 需要时找得到，平时不抢戏。
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _saving
                        ? null
                        : () async {
                            setState(() => _saving = true);
                            await QuizPluginEntry.saveConfig(_cfg);
                            if (_cfg.displayMode == 'notification') {
                              await QuizPluginEntry.requestNotificationPermission();
                            }
                            if (context.mounted) {
                              Navigator.pop(context);
                              widget.onResult(_cfg);
                            }
                          },
                    child: Text(_saving ? '保存中...' : '保存'),
                  ),
                ),
                const SizedBox(height: AppTokens.spaceXs),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _saving
                            ? null
                            : () async {
                                setState(() => _saving = true);
                                await QuizPluginEntry.saveConfig(_cfg);
                                final opened =
                                    await QuizPluginEntry.openRegionSelector();
                                if (context.mounted) {
                                  if (opened) {
                                    // 框选浮层已在目标界面上打开：收起设置，让用户直接拖框保存。
                                    Navigator.pop(context);
                                    widget.onResult(_cfg);
                                  } else {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text('请先开启无障碍服务，再框选识别区域'),
                                      ),
                                    );
                                  }
                                }
                                if (mounted) setState(() => _saving = false);
                              },
                        icon: const Icon(Icons.crop_free_rounded, size: 16),
                        label: const Text('框选题目区域'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _saving
                            ? null
                            : () async {
                                setState(() => _saving = true);
                                await QuizPluginEntry.saveConfig(_cfg);
                                final opened =
                                    await QuizPluginEntry.openImageRegionSelector();
                                if (context.mounted) {
                                  if (opened) {
                                    Navigator.pop(context);
                                    widget.onResult(_cfg);
                                  } else {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text('请先开启无障碍服务，再框选题图区域'),
                                      ),
                                    );
                                  }
                                }
                                if (mounted) setState(() => _saving = false);
                              },
                        icon: const Icon(Icons.image_search_rounded, size: 16),
                        label: const Text('框选题图'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: AppTokens.spaceXl),
          ],
        ),
      ),
    );
  }
}

// ================================================
// 识别区域调节 Page
// ================================================

String _displayModeHint(String mode) {
  switch (mode) {
    case 'accessibility':
      return '推荐。答案显示成系统级悬浮窗，能绕过驾考宝典的悬浮窗屏蔽；'
          '只需开无障碍，不用悬浮窗权限。开不了时自动降级为通知栏。';
    case 'manual':
      return '不自动弹出，只在 App 内手动搜题。';
    default:
      return '用通知栏显示答案，稳定但要去下拉看。适合开不了无障碍时用。';
  }
}

// ---------------------------------------------------------------------------
// 待确认学习队列 — 用户确认后才推服务端
//
// ⚠️ 2026-12-01 用户选定策略：「答错 → 先入本地库 + 弹一次确认，
// 确认后才推服务端」。所以本地写入后进这里排队，绝不自动上传。
// ---------------------------------------------------------------------------

class _LearnPendingList extends StatefulWidget {
  const _LearnPendingList({required this.onChanged});

  final VoidCallback onChanged;

  @override
  State<_LearnPendingList> createState() => _LearnPendingListState();
}

class _LearnPendingListState extends State<_LearnPendingList> {
  List<QuizLearnPendingEntry> _entries = const [];
  bool _loading = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final list = await QuizLearnPendingStore.load();
    if (!mounted) return;
    setState(() {
      _entries = list.where((e) => e.queued).toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      _loading = false;
    });
  }

  Future<void> _pushOne(QuizLearnPendingEntry e) async {
    setState(() => _busy = true);
    try {
      final ok = await QuizPluginEntry.pushLearnedItem(e.questionId);
      // ⚠️ 2026-12-04（458 修 Bug 3）：**失败不能 markPushed**。
      //
      // 旧代码无论成败都调 `markPushed(..., error: ok ? '' : '推送失败，稍后重试')`，
      // 而 `markPushed` 会把 `queued` 置 false ⇒ 这条记录从列表里消失
      // （本列表只显示 `queued == true`）。
      // 用户看到的是"点了一下，题没了"，实际上压根没推上去；
      // 错误信息虽然存进了 `lastError`，但列表筛掉了这条，**永远看不到**。
      //
      // 正确语义：成功才消费队列项；失败保留在队列里，并把错误显示在卡片上。
      if (ok) {
        await QuizLearnPendingStore.markPushed(e.questionId);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已推送到服务端')),
          );
        }
      } else {
        // 只记错误，不动 queued —— 用户能重试，也能看到为什么失败
        await QuizLearnPendingStore.markFailed(
          e.questionId,
          error: '推送失败，可重试',
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('推送失败，已保留在待确认列表，可重试')),
          );
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      await _reload();
      widget.onChanged();
    }
  }

  Future<void> _discardOne(QuizLearnPendingEntry e) async {
    await QuizLearnPendingStore.markPushed(e.questionId, error: '用户丢弃');
    await _reload();
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: LinearProgressIndicator(minHeight: 2),
      );
    }
    if (_entries.isEmpty) {
      return Text(
        '暂无待确认的学习记录',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: AppTokens.textSecondary,
            ),
      );
    }
    final updates = _entries.where((e) => e.isAnswerUpdate).length;
    final news = _entries.length - updates;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 用户要求「新题和改答案分开统计」
        Text(
          '待确认 ${_entries.length} 条：新题 $news ｜ 改答案 $updates',
          style: Theme.of(context).textTheme.labelMedium,
        ),
        const SizedBox(height: 6),
        for (final e in _entries.take(5))
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: AppTokens.surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppTokens.divider),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: e.isAnswerUpdate
                              ? AppTokens.amber.withValues(alpha: 0.15)
                              : AppTokens.violet.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          e.isAnswerUpdate ? '改答案' : '新题',
                          style: Theme.of(context)
                              .textTheme
                              .labelSmall
                              ?.copyWith(
                                color: e.isAnswerUpdate
                                    ? AppTokens.amber
                                    : AppTokens.violet,
                              ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          e.question,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    e.isAnswerUpdate
                        ? '答案：「${e.previousAnswer}」→「${e.correctAnswer}」'
                        : '答案：${e.correctAnswer}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: AppTokens.textSecondary,
                        ),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: _busy ? null : () => _discardOne(e),
                        child: const Text('丢弃'),
                      ),
                      const SizedBox(width: 4),
                      FilledButton.tonal(
                        onPressed: _busy ? null : () => _pushOne(e),
                        child: const Text('确认上传'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        if (_entries.length > 5)
          Text(
            '还有 ${_entries.length - 5} 条…',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: AppTokens.textSecondary,
                ),
          ),
      ],
    );
  }
}

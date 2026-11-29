part of './quiz_plugin_entry.dart';

class _CloudQuizBankCard extends StatefulWidget {
  const _CloudQuizBankCard();

  @override
  State<_CloudQuizBankCard> createState() => _CloudQuizBankCardState();
}

class _CloudQuizBankCardState extends State<_CloudQuizBankCard> {
  final QuizCloudPullCoordinator _pull = QuizCloudPullCoordinator();
  QuizCloudPullStatus? _status;
  bool _busy = false;
  bool _autoEnabled = true;
  String? _progress;

  /// 拉取进度：已完成页数 / 预计总页数（-1 = 未知，进度条退化不确定型）。
  int _pullDone = 0;
  int _pullTotal = -1;

  @override
  void initState() {
    super.initState();
    _refreshStatus();
  }

  @override
  void dispose() {
    _pull.dispose();
    super.dispose();
  }

  Future<void> _refreshStatus() async {
    final status = await _pull.loadStatus();
    final autoEnabled = await QuizCloudAutoSync.instance.isEnabled();
    if (!mounted) return;
    setState(() {
      _status = status;
      _autoEnabled = autoEnabled;
    });
  }

  Future<void> _sync({bool resetCursor = false}) async {
    if (_busy) return;
    if (resetCursor) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('重置并全量重拉？'),
          content: const Text(
            '将清空本地同步游标，按已订阅分类重新拉取云端正式题。\n'
            '不会删除你本地 OCR/手工录入的题。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('开始'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() {
      _busy = true;
      _progress = resetCursor ? '准备全量重拉…' : '准备同步…';
      _pullDone = 0;
      _pullTotal = -1;
    });
    AppLogger.instance.logTo(
      LogChannel.quiz,
      'UI 触发拉取 reset=$resetCursor（题库查看插件）',
    );
    try {
      final result = await _pull.pullAll(
        resetCursor: resetCursor,
        onProgress: (msg) {
          if (!mounted) return;
          setState(() => _progress = msg);
        },
        onPageProgress: (p) {
          if (!mounted) return;
          setState(() {
            _pullDone = p.pagesDone;
            _pullTotal = p.estimatedTotalPages;
          });
        },
      );
      await _refreshStatus();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('云端同步完成：${result.summaryText}')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('云端同步失败：$e')));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _pullDone = 0;
          _pullTotal = -1;
        });
      }
    }
  }

  Future<void> _repairImages() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _progress = '扫描并补全题图…';
    });
    try {
      final result = await _pull.repairImages(
        onProgress: (msg) {
          if (!mounted) return;
          setState(() => _progress = msg);
        },
      );
      await _refreshStatus();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '补图完成：扫描 ${result.scanned} · 成功 ${result.cached} · 失败 ${result.failed}',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('补图失败：$e')));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _manageSubscriptions() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _progress = '加载分类目录…';
    });
    try {
      final catalogs = await _pull.fetchCatalogs();
      final selected = (await _pull.loadSubscribedCategories()).toSet();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _progress = null;
      });
      final result = await showModalBottomSheet<List<String>>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (ctx) {
          return _CloudCategoryPicker(
            catalogs: catalogs,
            initiallySelected: selected,
          );
        },
      );
      if (result == null) return;
      await _pull.saveSubscribedCategories(result);
      await _refreshStatus();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已保存订阅 ${result.length} 个分类')));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _progress = null;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('加载分类失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final localCount = status?.localCount;
    final syncedAt = status?.lastSyncLabel ?? '';
    final summary = status?.lastSummary ?? '';

    // 「一眼能读到的主信息」–「逐次动作明细」–「服务地址」三段分开，
    // 不再把所有字段拼成一行。真机原来的形态是：
    //   2026-11-29 10:05 · 本地 3613 题 · 已订 1 类增量 · 新增 0 ·
    //   补图 0 · 本地 3613 · 驾驶理论题库-20260719
    // 手机上一行塞 7 个字段 ⇒ 只能"扫描"不能"阅读"，且「本地」重复两次。
    final headline = localCount == null ? '读取中…' : '$localCount';
    final headlineUnit = localCount == null ? '' : '题';
    final metaParts = <String>[
      if (syncedAt.isNotEmpty) syncedAt,
      if ((status?.subscribedCategories.length ?? 0) > 0)
        '订阅 ${status!.subscribedCategories.length} 类',
    ];

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ── 标题行：图标 + 名称 + 右侧主操作 ──
            Row(
              children: [
                const Icon(Icons.cloud_download_rounded,
                    color: Colors.indigo, size: 20),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '云端题库',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                FilledButton.tonal(
                  onPressed: _busy ? null : () => _sync(),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  child: Text(_busy ? '同步中' : '更新'),
                ),
              ],
            ),
            const SizedBox(height: AppTokens.spaceMd),

            // ── 主数字行：题数放大，状态与时间退为次要 ──
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  headline,
                  style: TextStyle(
                    fontSize: 26,
                    height: 1.0,
                    fontWeight: FontWeight.w700,
                    color: AppTokens.textPrimary,
                  ),
                ),
                if (headlineUnit.isNotEmpty) ...[
                  const SizedBox(width: 3),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      headlineUnit,
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTokens.textSecondary,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: AppTokens.spaceSm),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      metaParts.isEmpty ? '尚未同步' : metaParts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 11,
                        color: AppTokens.textTertiary,
                      ),
                    ),
                  ),
                ),
              ],
            ),

            // ── 本次动作明细：进行中的文案 / 上次同步摘要 / 无记录 ──
            if (_busy || _progress != null) ...[
              const SizedBox(height: AppTokens.spaceSm),
              LinearProgressIndicator(
                minHeight: 3,
                value: _pullTotal > 0
                    ? (_pullDone / _pullTotal).clamp(0.0, 1.0)
                    : null,
              ),
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        // 进行中的具体动作（准备全量重拉 / 补全题图 / 加载分类目录…）
                        // 原来拼在 subtitle 里，重构后单独一行，避免和题数混在一起。
                        _progress ?? '同步中…',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: AppTokens.textSecondary,
                        ),
                      ),
                    ),
                    if (_pullTotal > 0) ...[
                      const SizedBox(width: 8),
                      Text(
                        '第 $_pullDone/$_pullTotal 页 · '
                        '${((_pullDone / _pullTotal) * 100).clamp(0, 100).toStringAsFixed(0)}%',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppTokens.textSecondary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ] else if (summary.isNotEmpty) ...[
              const SizedBox(height: AppTokens.spaceXs),
              Row(
                children: [
                  Icon(Icons.history_rounded,
                      size: 13, color: AppTokens.textTertiary),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      '上次同步：$summary',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: AppTokens.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ],

            const SizedBox(height: AppTokens.spaceXs),
            Divider(height: 1, color: AppTokens.divider),
            const SizedBox(height: AppTokens.spaceXs),

            // ── 次级动作：三个文字按钮等距分布 ──
            Row(
              children: [
                _cardAction('分类订阅', _busy ? null : _manageSubscriptions),
                _cardAction('仅补图', _busy ? null : _repairImages),
                _cardAction(
                  '全量重拉',
                  _busy ? null : () => _sync(resetCursor: true),
                ),
              ],
            ),

            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('自动更新云端题库',
                  style: TextStyle(fontSize: 13)),
              subtitle: const Text(
                '启动/回前台静默增量，间隔 ≥ 6 小时',
                style: TextStyle(fontSize: 11),
              ),
              value: _autoEnabled,
              onChanged: _busy
                  ? null
                  : (v) async {
                      await QuizCloudAutoSync.instance.setEnabled(v);
                      if (!mounted) return;
                      setState(() => _autoEnabled = v);
                    },
            ),
            Text(
              status == null
                  ? '同步正式发布题到本机，供离线搜题'
                  : '服务：${status.serverUrl}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: AppTokens.textTertiary),
            ),
          ],
        ),
      ),
    );
  }

  /// 卡片内的次级动作：等宽、小号、无多余内边距。
  ///
  /// 原来三个 `TextButton` 挤在 `Wrap` 里，靠左堆叠且各自带 16px 水平内边距，
  /// 在卡片里看起来像「一行没对齐的链接」。改为等分 + 紧凑密度。
  Widget _cardAction(String label, VoidCallback? onPressed) => Expanded(
        child: TextButton(
          onPressed: onPressed,
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(vertical: 2),
            minimumSize: const Size(0, 32),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(label, style: const TextStyle(fontSize: 12)),
        ),
      );
}

class _CloudCategoryPicker extends StatefulWidget {
  const _CloudCategoryPicker({
    required this.catalogs,
    required this.initiallySelected,
  });

  final List<dynamic> catalogs;
  final Set<String> initiallySelected;

  @override
  State<_CloudCategoryPicker> createState() => _CloudCategoryPickerState();
}

class _CloudCategoryPickerState extends State<_CloudCategoryPicker> {
  late final Set<String> _selected;

  @override
  void initState() {
    super.initState();
    _selected = {...widget.initiallySelected};
    if (_selected.isEmpty) {
      for (final raw in widget.catalogs) {
        final id = '${raw.id}'.isNotEmpty ? '${raw.id}' : '${raw.name}';
        if (id.isNotEmpty) _selected.add(id);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final catalogs = widget.catalogs;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('订阅云端分类', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              '只同步勾选的分类。取消订阅不会删除本机已有题目。',
              style: TextStyle(fontSize: 12, color: AppTokens.textSecondary),
            ),
            const SizedBox(height: 8),
            if (catalogs.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: Text('云端暂无分类目录')),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: catalogs.length,
                  itemBuilder: (ctx, i) {
                    final c = catalogs[i];
                    final id = '${c.id}'.isNotEmpty ? '${c.id}' : '${c.name}';
                    final checked = _selected.contains(id);
                    return CheckboxListTile(
                      value: checked,
                      dense: true,
                      title: Text('${c.name}'.isEmpty ? id : '${c.name}'),
                      subtitle: Text('题量 ${c.count}'),
                      onChanged: (v) {
                        setState(() {
                          if (v == true) {
                            _selected.add(id);
                          } else {
                            _selected.remove(id);
                          }
                        });
                      },
                    );
                  },
                ),
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                TextButton(
                  onPressed: () {
                    setState(() {
                      _selected
                        ..clear()
                        ..addAll(
                          catalogs.map(
                            (c) =>
                                '${c.id}'.isNotEmpty ? '${c.id}' : '${c.name}',
                          ),
                        );
                    });
                  },
                  child: const Text('全选'),
                ),
                TextButton(
                  onPressed: () => setState(_selected.clear),
                  child: const Text('清空'),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () =>
                      Navigator.pop(context, _selected.toList()..sort()),
                  child: const Text('保存'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

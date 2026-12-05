import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../../../design_system/app_tokens.dart';

import '../domain/quiz_bank.dart';
import '../domain/quiz_item_issues.dart';
import '../domain/quiz_learn_pending_store.dart';
import '../data/quiz_cloud_pull.dart';
import '../data/quiz_cloud_push.dart';
import '../data/quiz_cloud_sync.dart';
import 'quiz_question_image_store.dart';
import 'quiz_vision_candidates_page.dart';
import 'quiz_ambiguous_groups_page.dart';
import '../../../globals.dart';
import '../../../utils/app_logger.dart';
import '../../../utils/log_channels.dart';

class QuizBankViewPage extends StatefulWidget {
  const QuizBankViewPage({super.key});

  @override
  State<QuizBankViewPage> createState() => _QuizBankViewPageState();
}

class _QuestionImagePreview extends StatelessWidget {
  const _QuestionImagePreview({required this.source});

  final String source;

  @override
  Widget build(BuildContext context) {
    final isRemote =
        source.startsWith('http://') || source.startsWith('https://');
    // ⚠️ 2026-11-29 修复：必须给 errorBuilder。
    //
    // 原实现是裸 `Image.file(File(source))`。题库里的题图路径可能是
    // 「曾经存在、现在没了」的状态 —— 清理缓存、换机、云盘图片还没下载下来
    // 都会造成这种情况。此时 Flutter 会在卡片里画一个红黑错误块，
    // 用户既看不懂也点不动，且整条题目看起来像坏了。
    //
    // 现在降级为一条可读提示，不影响该题其余内容（题干/选项/答案仍可看、可编辑）。
    Widget errorBox(Object error) => Container(
          height: 180,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppTokens.surface,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Text(
              isRemote
                  ? '题图加载失败（网络或链接失效）'
                  : '题图文件已不存在\n（可能被清理缓存删除，可重新选图）',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: AppTokens.textSecondary),
            ),
          ),
        );
    return SizedBox(
      height: 180,
      child: isRemote
          ? Image.network(
              source,
              fit: BoxFit.contain,
              errorBuilder: (_, error, _) => errorBox(error),
            )
          : Image.file(
              File(source),
              fit: BoxFit.contain,
              errorBuilder: (_, error, _) => errorBox(error),
            ),
    );
  }
}

class _QuizBankViewPageState extends State<QuizBankViewPage>
    with RouteAware {
  List<QuizBankItem> _items = const [];
  List<QuizBankItem> _filtered = const [];
  final TextEditingController _searchController = TextEditingController();
  final QuizCloudPullCoordinator _cloudPull = QuizCloudPullCoordinator();
  final QuizCloudPushCoordinator _cloudPush = QuizCloudPushCoordinator();
  final QuizSubmissionReconciler _reconciler = QuizSubmissionReconciler();
  final Set<String> _selectedIds = <String>{};
  bool _selectMode = false;
  bool _busy = false;
  String? _cloudStatusText;

  /// 拉取进度（真实数据，用于确定型进度条）：
  /// [0] 已完成页数，[1] 预计总页数。总页数未知时为 -1 → 退化为不确定型。
  int _pullDone = 0;
  int _pullTotal = -1;
  String? _coverageHint;
  String _originFilter = 'all'; // all | cloud | local | unpushed | pending

  /// 自动学习产生、尚未推送的题 id 集合。
  ///
  /// ⚠️ 2026-12-04（456）：用户诉求「把自动学习的题放入题库查看插件」。
  ///
  /// 待确认的题**本来就在题库里** —— `QuizLearnPendingStore.add()` 之前
  /// `QuizBankStorage.upsertItem()` 已经把题写进本地库（见
  /// `QuizLearnRecorder._recordCore` 的 newQuestion 分支）。
  /// 所以这里不需要额外拉取题目内容，只要这个 id 集合就能筛出来。
  ///
  /// 之前题库页完全没有这个维度，用户只能去「自动学习」设置页看待确认，
  /// 两者数据源不同、数量也对不上（服务端 pending ≠ 本地待确认）。
  Set<String> _pendingIds = const {};
  String _categoryFilter = ''; // empty = all
  /// 问题筛查（P1）：'' = 不筛；否则只显示有该类问题的题。
  /// 值：'outOfRange' | 'missingImage' | 'answerConflict' | 'emptyAnswer'
  String _issueFilter = '';

  /// id → 问题集合（无问题的题不在里面）。_load 后算一次，
  /// 筛选和角标都读它，避免每次重建列表都重算全库。
  Map<String, Set<QuizItemIssue>> _issues = const {};

  @override
  void initState() {
    super.initState();
    _load().then((_) => _autoReconcileSubmissions());
    _searchController.addListener(_applyFilter);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is PageRoute) {
      appRouteObserver.subscribe(this, route);
    }
  }

  @override
  void dispose() {
    appRouteObserver.unsubscribe(this);
    _searchController.dispose();
    _cloudPull.dispose();
    _cloudPush.dispose();
    _reconciler.dispose();
    super.dispose();
  }

  @override
  void didPopNext() {
    // 从录入页面/其他页面返回时，自动刷新题库列表
    _load();
  }

  Future<void> _load() async {
    await QuizBankCache.instance.reload();
    final items = QuizBankCache.instance.items;
    final status = await _cloudPull.loadStatus();
    // ⚠️ 2026-12-04（456）：同时读待确认队列，供「待确认」筛选器用。
    // 失败不能影响题库页（它只是个附加维度）：异常时保持空集合。
    // ⚠️ 2026-12-04（458 修）：只算 `queued == true`，与设置页口径一致。
    //
    // 456 写的是读全部记录 —— 但 `markPushed()` 只把 `queued` 置 false，
    // **记录本身还留在队列里**（设计上保留供 UI 显示"刚推上去了"）。
    // 于是题库页角标把已推送/已丢弃的也算进去，出现
    // 「题库页 15 / 设置页 2」这种对不上的数字。
    //
    // 用户报障原话是"还是两道" —— 两个地方数字不一致，他根本无法判断效果。
    Set<String> pendingIds = const {};
    try {
      // ⚠️ 2026-12-04（458 修）：顺手清理过期记录。
      //
      // `prune()` 早就定义好了，但**从来没人调用** —— 队列只增不减，
      // 直到撞上 `maxEntries = 300` 才开始静默丢最旧的。
      // 而 `markPushed()` 保留记录的注释写的是"供 UI 显示刚推上去了"，
      // 却没设过期时间，等于永久留存。
      //
      // 放这里而不是单独定时任务：题库页是用户最常打开的地方，
      // 打开即清理，代价只有一次 SharedPreferences 读写。
      // 失败不影响主流程（prune 内部已 try/catch）。
      await QuizLearnPendingStore.prune();
      final pending = await QuizLearnPendingStore.load();
      pendingIds = pending
          .where((e) => e.queued)
          .map((e) => e.questionId)
          .toSet();
    } catch (_) {
      pendingIds = const {};
    }
    if (!mounted) return;
    setState(() {
      _items = items;
      _pendingIds = pendingIds;
      _selectedIds.removeWhere((id) => !items.any((e) => e.id == id));
      // 问题筛查数据：全库算一次，筛选/角标/空状态文案都读它。
      _issues = analyzeQuizIssues(items);
      _cloudStatusText =
          '云端：${status.lastSyncLabel} · ${status.lastSummary.isEmpty ? "点右上角云图标更新" : status.lastSummary}';
      _applyFilter();
    });
    // 覆盖率自检：同步中断会让「已同步」与「搜不到」同时成立，
    // 持久化一行缺口提示，避免用户以为功能坏了（不阻塞首屏，失败静默）。
    unawaited(_refreshCoverageHint());
  }

  /// 本地题数 vs 云端目录；不足时把缺口追加到常驻状态行。
  Future<void> _refreshCoverageHint() async {
    try {
      final catalogs = await _cloudPull.fetchCatalogSnapshot();
      final localCount = _items.length;
      final coverage = QuizBankCoverage.evaluate(
        localCount: localCount,
        catalogs: catalogs,
      );
      if (!mounted) return;
      if (!coverage.isComplete) {
        setState(() {
          _coverageHint = '⚠ ${coverage.summaryText}';
        });
        return;
      }
      // 覆盖率对得上，但仍可能有一轮被中断/达页数上限的同步没走完
      // （题库过万时单轮拉不完）。此时续传轨仍在，须常驻提示而非弹一次。
      final pending = await _cloudPull.hasIncompleteSync();
      if (!mounted) return;
      setState(() {
        _coverageHint = pending
            ? '⚠ 上次同步未拉完，本地题库可能不完整，请点右上角云图标继续补齐'
            : null;
      });
    } catch (_) {
      // 未登录/离线：不打扰用户，也不覆盖已有提示。
    }
  }

  /// 进入页面时静默对账「审核中」的本地投稿，避免永远停留在审核中。
  Future<void> _autoReconcileSubmissions() async {
    if (!_items.any(
      (e) => !e.isCloud && e.syncStatus == QuizSyncStatus.pendingReview,
    )) {
      return;
    }
    try {
      final result = await _reconciler.reconcile();
      if (!mounted || result.updated == 0) return;
      await _load();
    } catch (_) {
      // 静默失败：未登录/离线时不打扰用户，手动「刷新审核」会给出明确提示。
    }
  }

  /// 手动刷新自己投稿的审核状态（登录态绑定，服务端按 token 过滤）。
  Future<void> _refreshReviewStatus() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await _reconciler.reconcile();
      await _load();
      if (!mounted) return;
      final approved = result.decisions
          .where((e) => e.syncStatus == QuizSyncStatus.published)
          .length;
      final merged = result.decisions
          .where((e) => e.syncStatus == QuizSyncStatus.merged)
          .length;
      final rejected = result.decisions
          .where((e) => e.syncStatus == QuizSyncStatus.rejected)
          .length;
      final detail = result.updated == 0
          ? '云端投稿 ${result.checked} 条，本地状态已是最新'
          : [
              if (approved > 0) '已上云 $approved',
              if (merged > 0) '云端已有 $merged',
              if (rejected > 0) '被驳回 $rejected',
            ].join(' · ');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('审核状态已刷新：$detail'),
          duration: const Duration(seconds: 4),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('刷新审核状态失败：$e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _applyFilter() {
    final q = _searchController.text.trim().toLowerCase();
    var filtered = _items;
    if (_originFilter == 'cloud') {
      filtered = filtered.where((e) => e.isCloud).toList();
    } else if (_originFilter == 'local') {
      filtered = filtered.where((e) => !e.isCloud).toList();
    } else if (_originFilter == 'unpushed') {
      filtered = filtered.where((e) => e.isUnpushedLocal).toList();
    } else if (_originFilter == 'pending') {
      // 自动学习产生、待用户确认的题（2026-12-04 / 456）
      filtered = filtered.where((e) => _pendingIds.contains(e.id)).toList();
    }
    if (_categoryFilter.isNotEmpty) {
      filtered = filtered
          .where((e) => e.category.trim() == _categoryFilter)
          .toList();
    }
    // 问题筛查：只看命中该类问题的题
    if (_issueFilter.isNotEmpty) {
      final want = QuizItemIssue.values.firstWhere(
        (e) => e.name == _issueFilter,
        orElse: () => QuizItemIssue.outOfRange,
      );
      filtered = filtered
          .where((e) => (_issues[e.id] ?? const <QuizItemIssue>{}).contains(want))
          .toList();
    }
    if (q.isNotEmpty) {
      filtered = filtered.where((e) {
        return e.question.toLowerCase().contains(q) ||
            e.options.any((o) => o.toLowerCase().contains(q)) ||
            e.correctAnswer.toLowerCase().contains(q) ||
            e.category.toLowerCase().contains(q) ||
            e.source.toLowerCase().contains(q) ||
            QuizSyncStatus.label(e.syncStatus).contains(q);
      }).toList();
    }
    setState(() => _filtered = filtered);
  }

  List<String> get _categories {
    final set = <String>{};
    for (final item in _items) {
      final c = item.category.trim();
      if (c.isNotEmpty) set.add(c);
    }
    final list = set.toList()..sort();
    return list;
  }

  /// 各类问题在**全库**的命中条数（不是当前筛选结果）。
  /// 只返回 > 0 的，UI 据此决定显示哪些 chip。
  Map<QuizItemIssue, int> _issueCounts() {
    final counts = <QuizItemIssue, int>{};
    for (final set in _issues.values) {
      for (final issue in set) {
        counts[issue] = (counts[issue] ?? 0) + 1;
      }
    }
    return counts;
  }

  List<QuizBankItem> get _pushTargets {
    if (_selectMode && _selectedIds.isNotEmpty) {
      return _items.where((e) => _selectedIds.contains(e.id)).toList();
    }
    if (_originFilter == 'unpushed') {
      return _filtered.where((e) => e.canPushToCloud).toList();
    }
    return _filtered.where((e) => e.isUnpushedLocal).toList();
  }

  void _toggleSelectMode() {
    setState(() {
      _selectMode = !_selectMode;
      if (!_selectMode) _selectedIds.clear();
    });
  }

  void _toggleSelected(QuizBankItem item) {
    setState(() {
      if (_selectedIds.contains(item.id)) {
        _selectedIds.remove(item.id);
      } else {
        _selectedIds.add(item.id);
      }
    });
  }

  void _selectAllFilteredPushable() {
    setState(() {
      for (final item in _filtered.where((e) => e.canPushToCloud)) {
        _selectedIds.add(item.id);
      }
    });
  }

  String _optionsText(QuizBankItem item) {
    final prefix = item.type == QuizQuestionType.trueFalse
        ? ['正确', '错误']
        : ['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H'];
    final buffer = StringBuffer();
    for (var i = 0; i < item.options.length; i++) {
      final p = i < prefix.length ? prefix[i] : '${i + 1}';
      // 经投影判定对号：字母形答案（如 'B'）也能正确命中选项。
      final mark = QuizAnswerProjection.isCorrectOption(item, i) ? '  ✓' : '';
      buffer.writeln('$p. ${item.options[i]}$mark');
    }
    return buffer.toString().trimRight();
  }

  String _itemToCopy(QuizBankItem item) {
    final buffer = StringBuffer();
    buffer.writeln('【题目】${item.question}');
    if (item.options.isNotEmpty) {
      buffer.writeln('【选项】');
      buffer.writeln(_optionsText(item));
    }
    final resolvedAnswer = QuizAnswerProjection.resolve(item);
    buffer.writeln(
      resolvedAnswer.needsRepair
          ? '【答案】${item.correctAnswer}（待补：对不上选项）'
          : '【答案】${resolvedAnswer.answer}',
    );
    if (item.analysis != null && item.analysis!.isNotEmpty) {
      buffer.writeln('【解析】${item.analysis}');
    }
    return buffer.toString().trimRight();
  }

  Color _syncStatusColor(String status) {
    switch (status) {
      case QuizSyncStatus.pendingReview:
        return Colors.orange.shade700;
      case QuizSyncStatus.published:
        return Colors.indigo.shade700;
      case QuizSyncStatus.rejected:
        return Colors.red.shade700;
      case QuizSyncStatus.merged:
        return Colors.teal.shade700;
      default:
        return Colors.green.shade700;
    }
  }

  Color _syncStatusBg(String status) {
    switch (status) {
      case QuizSyncStatus.pendingReview:
        return Colors.orange.withValues(alpha: 0.12);
      case QuizSyncStatus.published:
        return Colors.indigo.withValues(alpha: 0.12);
      case QuizSyncStatus.rejected:
        return Colors.red.withValues(alpha: 0.12);
      case QuizSyncStatus.merged:
        return Colors.teal.withValues(alpha: 0.12);
      default:
        return Colors.green.withValues(alpha: 0.12);
    }
  }

  Future<void> _copyAll() async {
    if (_filtered.isEmpty) return;
    final buffer = StringBuffer();
    for (final item in _filtered) {
      buffer.writeln(_itemToCopy(item));
      buffer.writeln('--------------------------------');
      buffer.writeln('');
    }
    await Clipboard.setData(ClipboardData(text: buffer.toString().trimRight()));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已复制 ${_filtered.length} 条到剪贴板')));
  }

  /// 打开「AI 命中候选」列表：读屏命中的题在此可查看截图/补充选项后投稿/删除。
  ///
  /// 用户 2026-09-13 拍板：A 档（选项不足/低置信/未登录）不自动提交，但**保留
  /// 截图与识别信息**，由用户后续手动补充。本页面就是那个「手动补充」的入口。
  Future<void> _openVisionCandidates() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => QuizVisionCandidatesPage(),
      ),
    );
    if (!mounted) return;
    await _load();
  }

  Future<void> _openAmbiguousGroups() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const QuizAmbiguousGroupsPage()),
    );
    if (!mounted) return;
    await _load();
  }

  Future<void> _pushToCloud({QuizBankItem? single}) async {
    if (_busy) return;
    final targets = single != null
        ? <QuizBankItem>[single]
        : _pushTargets.where((e) => e.canPushToCloud).toList();
    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有可推送的本地题（可先筛选「未推送」或勾选题目）')),
      );
      return;
    }

    final session = await _cloudPush.loadSession();
    if (!mounted) return;
    if (session == null || session.token.trim().isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('未登录：请先在账号页登录后再推送云端')));
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(single == null ? '推送云端审核？' : '推送该题到云端？'),
        content: Text(
          '将投稿 ${targets.length} 道本地题到云端待审核队列。\n'
          '不会直接发布；管理员通过后其他设备「更新」才能拉到。\n'
          '空答案 / 选项不足的题会校验失败，不会投稿。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('推送'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() => _busy = true);
    try {
      final result = await _cloudPush.pushItems(
        targets,
        onProgress: (msg) {
          if (!mounted) return;
          setState(() => _cloudStatusText = msg);
        },
      );
      await _load();
      if (!mounted) return;
      setState(() {
        _selectMode = false;
        _selectedIds.clear();
      });
      final detail = result.errors.isEmpty
          ? result.summaryText
          : '${result.summaryText}\n${result.errors.take(3).join('\n')}';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('推送完成：$detail'),
          duration: const Duration(seconds: 5),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('推送失败：$e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deduplicate() async {
    if (_busy || _items.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('整理重复题？'),
        content: const Text('将按“题干 + 选项集合”识别重复题。重复时优先保留答案、解析更完整的记录；此操作无法撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('开始整理'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => _busy = true);
    try {
      final scanned = _items.length;
      final result = await QuizBankStorage.deduplicateAll();
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.removed == 0
                ? '未发现重复题，题库共 $scanned 条'
                : '去重完成：扫描 $scanned 条，发现 ${result.duplicateGroups} 组重复，删除 ${result.removed} 条，保留 ${result.items.length} 条',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('去重失败：$e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(QuizBankItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除该题？'),
        content: Text(
          item.question,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final before = await QuizBankStorage.loadAll();
    final after = await QuizBankStorage.deleteById(item.id);
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          after.length < before.length ? '已删除' : '题目已不存在，未做改动',
        ),
      ),
    );
  }

  Future<void> _edit(QuizBankItem item) async {
    final result = await showModalBottomSheet<QuizBankItem>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => _QuizBankEditSheet(item: item),
    );
    if (result == null || _busy) return;
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      // 云端镜像是只读快照：编辑必须另存为本地题，不能篡改其云端归属。
      // ⚠️ 2026-11-29 修复：**必须传 correctAnswer**。
      //
      // 这里原来调 `UniqueQuizKeyGenerator.key(question, options:, image*)`，
      // 漏了 `correctAnswer`。而真正入库/判重用的 `keyFromItem(item)`
      // 是**包含答案**的（见 quiz_bank.dart:510）。
      //
      // 后果链（已在 175 实测复现）：
      //   编辑页算的 id  quiz_0039d1d2a05e
      //   判重用的 id    quiz_00466b266b7e      ← 永远不等
      //   → replaceItem() 内部又会用 keyFromItem 重算并存库，
      //     于是「编辑保存」实际存进去的 id 与这里算的 newId 无关；
      //   → 更糟的是 importItems() 拿 keyFromItem 得到的集合去比 item.id，
      //     任何被编辑过的题（id 已与现算不符）都会在下次「合并导入」时
      //     被当成新题**重复插入**。
      //   用户实测现象：手机本地 3623 条 / 服务端 3616 条，多出的正是这类残留。
      //
      // 另一个隐蔽后果：不传答案时同一题干+选项的两道**答案相反**的题
      // 会算出同一个 id，互相覆盖 —— 而题库本来就允许「同题干不同答案」并存。
      final newId = UniqueQuizKeyGenerator.key(
        result.question,
        options: result.options,
        correctAnswer: result.correctAnswer,
        imageSha256: result.imageSha256,
        imagePerceptualHash: result.imagePerceptualHash,
      );
      final revised = item.isCloud
          ? result.copyWith(
              id: newId,
              createdAt: item.createdAt ?? result.createdAt,
              origin: 'local',
              source: '云端题库（本地修改）',
            )
          : result.copyWith(
              id: newId,
              createdAt: item.createdAt ?? result.createdAt,
              origin: item.origin,
            );
      // 本地编辑的内容已不同于此前投稿的版本，必须作为新修订重新投稿。
      final updated = revised.asLocalRevision();
      if (item.isCloud) {
        await QuizBankStorage.insertIfAbsent(updated);
      } else {
        await QuizBankStorage.replaceItem(item.id, updated);
      }
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            item.isCloud ? '已另存为本地修改副本，显示为未推送' : '已保存修改，已标记为未推送，可重新上传云端',
          ),
        ),
      );
    } catch (e) {
      // 写库失败必须让用户看见，否则「try/finally 无 catch」会把异常
      // 直接抛到 Flutter error screen，用户只觉得 App 闪了一下。
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pullCloud({bool resetCursor = false}) async {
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
      _pullDone = 0;
      _pullTotal = -1;
    });
    AppLogger.instance.logTo(
      LogChannel.quiz,
      'UI 触发拉取 reset=$resetCursor（题库管理页）',
    );
    try {
      final result = await _cloudPull.pullAll(
        resetCursor: resetCursor,
        onProgress: (msg) {
          if (!mounted) return;
          setState(() => _cloudStatusText = msg);
        },
        onPageProgress: (p) {
          if (!mounted) return;
          setState(() {
            _pullDone = p.pagesDone;
            _pullTotal = p.estimatedTotalPages;
          });
        },
      );
      await _load();
      // 拉取正式题库的同时对账自己投稿的审核结果，避免本地长期停留「审核中」。
      await _autoReconcileSubmissions();
      if (!mounted) return;
      // 同步已完成：覆盖率提示由 _load → _refreshCoverageHint 重新判定，
      // 先清掉旧缺口，避免同步成功后仍显示上一轮的告警。
      setState(() => _coverageHint = null);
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
          _pullDone = 0;
          _pullTotal = -1;
        });
      }
    }
  }

  Future<void> _repairCloudImages() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await _cloudPull.repairImages(
        onProgress: (msg) {
          if (!mounted) return;
          setState(() => _cloudStatusText = msg);
        },
      );
      await _load();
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
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _manageCloudSubscriptions() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final catalogs = await _cloudPull.fetchCatalogs();
      final selected = (await _cloudPull.loadSubscribedCategories()).toSet();
      if (!mounted) return;
      setState(() => _busy = false);
      final result = await showModalBottomSheet<List<String>>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (ctx) => _CloudSubscriptionSheet(
          catalogs: catalogs,
          initiallySelected: selected,
        ),
      );
      if (result == null) return;
      await _cloudPull.saveSubscribedCategories(result);
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已保存订阅 ${result.length} 个分类')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('加载分类失败：$e')));
      setState(() => _busy = false);
    }
  }

  Future<void> _exportJson() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final json = await QuizBankStorage.exportJsonString();
      final dir = await getTemporaryDirectory();
      final name =
          'quiz_bank_${DateTime.now().toIso8601String().replaceAll(':', '-').split('.').first}.json';
      final file = File('${dir.path}/$name');
      await file.writeAsString(json, encoding: utf8);
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'application/json')],
          subject: '题库导出 $name',
          text: '共 ${_items.length} 题',
        ),
      );
      // 分享出去的是接收方的副本，临时目录里这份留着只会在下次导出前一直占着
      // （题库 JSON 可以有几十 MB）。删失败不影响「已导出」这件事。
      try {
        if (await file.exists()) await file.delete();
      } on FileSystemException {
        // 占用中就算了，下次导出会写新文件（名字带时间戳，不会与旧文件同名）。
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('导出失败：$e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importJson() async {
    if (_busy) return;
    final mode = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入题库 JSON'),
        content: const Text(
          '系统会按「题干 + 选项集合」自动识别重复（选项顺序不同仍算同题）。\n'
          '同题重复时保留文件中最后一条，避免重复录入；同题干但选项不同会保留为不同题。\n\n'
          '合并：已有同题不写入，仅追加新题\n'
          '替换：先去重，再原子替换整库',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'merge'),
            child: const Text('合并导入'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'replace'),
            child: const Text('替换导入', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (mode == null) return;

    final f = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['json', 'txt'],
    );
    if (f == null) return;
    String raw;
    if (f.path != null) {
      raw = await File(f.path!).readAsString();
    } else {
      final bytes = await f.readAsBytes();
      raw = utf8.decode(bytes);
    }

    setState(() => _busy = true);
    try {
      final result = await QuizBankStorage.importFromJsonString(
        raw,
        merge: mode == 'merge',
      );
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已${mode == 'merge' ? '合并' : '替换'}导入 ${result.imported} 条'
            '（新增 ${result.added}，已存在不写入 ${result.skipped}），'
            '题库共 ${result.total} 条',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('导入失败：$e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pushableCount = _pushTargets.where((e) => e.canPushToCloud).length;
    final pendingReviewCount = _items
        .where(
          (e) => !e.isCloud && e.syncStatus == QuizSyncStatus.pendingReview,
        )
        .length;
    return Scaffold(
      appBar: AppBar(
        // 窄屏：标题可收缩，避免与 actions 抢宽导致图标叠/裁切。
        title: Text(
          _selectMode
              ? '已选 ${_selectedIds.length}'
              : '题库 ${_filtered.length}/${_items.length}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        // 只保留 2～3 个主操作；导出/导入/去重等进「更多」。
        actions: [
          if (_selectMode) ...[
            IconButton(
              onPressed: _busy ? null : _selectAllFilteredPushable,
              icon: const Icon(Icons.select_all_rounded),
              tooltip: '全选可推送',
            ),
            IconButton(
              onPressed: _busy ? null : () => _pushToCloud(),
              icon: const Icon(Icons.cloud_upload_rounded),
              tooltip: '推送已选',
            ),
            IconButton(
              onPressed: _busy ? null : _toggleSelectMode,
              icon: const Icon(Icons.close_rounded),
              tooltip: '退出多选',
            ),
          ] else ...[
            IconButton(
              onPressed: _busy ? null : _toggleSelectMode,
              icon: const Icon(Icons.checklist_rtl_rounded),
              tooltip: '多选推送',
            ),
            IconButton(
              onPressed: _busy ? null : () => _pushToCloud(),
              icon: const Icon(Icons.cloud_upload_rounded),
              tooltip: '推送未上云本地题',
            ),
            PopupMenuButton<String>(
              tooltip: '更多',
              enabled: !_busy,
              onSelected: (value) {
                switch (value) {
                  case 'pull':
                    _pullCloud();
                    break;
                  case 'export':
                    _exportJson();
                    break;
                  case 'import':
                    _importJson();
                    break;
                  case 'dedupe':
                    _deduplicate();
                    break;
                  case 'copy':
                    _copyAll();
                    break;
                  case 'refresh':
                    _load();
                    break;
                  case 'visionCandidates':
                    _openVisionCandidates();
                    break;
                  case 'ambiguous':
                    _openAmbiguousGroups();
                    break;
                }
              },
              itemBuilder: (ctx) => [
                const PopupMenuItem(
                  value: 'pull',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.cloud_download_rounded),
                    title: Text('更新云端题库'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: 'export',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.upload_file_rounded),
                    title: Text('导出 JSON'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: 'import',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.download_rounded),
                    title: Text('导入 JSON'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                PopupMenuItem(
                  value: 'dedupe',
                  enabled: _items.isNotEmpty,
                  child: const ListTile(
                    dense: true,
                    leading: Icon(Icons.cleaning_services_rounded),
                    title: Text('去重整理'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: 'copy',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.copy_all_rounded),
                    title: Text('复制全部（当前筛选）'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: 'refresh',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.refresh_rounded),
                    title: Text('刷新'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: 'ambiguous',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.help_outline_rounded),
                    title: Text('歧义题批量补标'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
                const PopupMenuItem(
                  value: 'visionCandidates',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.auto_awesome_rounded),
                    title: Text('AI 命中候选'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
      body: Column(
        children: [
          if (_busy) ...[
            // 确定型进度条：页数已知时显示真实比例 + 「第 N/M 页」，
            // 未知时退化为不确定型（不再是只能干等的空转条）。
            LinearProgressIndicator(
              minHeight: 3,
              value: _pullTotal > 0
                  ? (_pullDone / _pullTotal).clamp(0.0, 1.0)
                  : null,
            ),
            if (_pullTotal > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Row(
                  children: [
                    Text(
                      _pullTotal > 0
                          ? '拉取进度：第 $_pullDone/$_pullTotal 页'
                          : '',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppTokens.textSecondary,
                      ),
                    ),
                    const Spacer(),
                    if (_pullTotal > 0)
                      Text(
                        '${((_pullDone / _pullTotal) * 100).clamp(0, 100).toStringAsFixed(0)}%',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppTokens.textSecondary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                  ],
                ),
              ),
          ],
          if (_cloudStatusText != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.cloud_outlined,
                        size: 16,
                        color: AppTokens.textSecondary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _cloudStatusText!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: AppTokens.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_coverageHint != null) ...[
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            _coverageHint!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFFB25E00),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 0,
                    children: [
                      TextButton(
                        onPressed: _busy ? null : () => _pullCloud(),
                        child: const Text('更新'),
                      ),
                      TextButton(
                        onPressed: _busy ? null : () => _pushToCloud(),
                        child: Text(
                          _selectMode
                              ? '推送已选(${_selectedIds.length})'
                              : '推送云端($pushableCount)',
                        ),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _refreshReviewStatus,
                        child: Text(
                          pendingReviewCount > 0
                              ? '刷新审核($pendingReviewCount)'
                              : '刷新审核',
                        ),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _manageCloudSubscriptions,
                        child: const Text('分类'),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _repairCloudImages,
                        child: const Text('仅补图'),
                      ),
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () => _pullCloud(resetCursor: true),
                        child: const Text('全量重拉'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _searchController,
              decoration: const InputDecoration(
                labelText: '搜索题目 / 选项 / 答案 / 分类',
                prefixIcon: Icon(Icons.search_rounded),
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  FilterChip(
                    label: const Text('全部'),
                    selected: _originFilter == 'all',
                    onSelected: (_) {
                      setState(() => _originFilter = 'all');
                      _applyFilter();
                    },
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    label: const Text('云端'),
                    selected: _originFilter == 'cloud',
                    onSelected: (_) {
                      setState(() => _originFilter = 'cloud');
                      _applyFilter();
                    },
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    label: const Text('本地'),
                    selected: _originFilter == 'local',
                    onSelected: (_) {
                      setState(() => _originFilter = 'local');
                      _applyFilter();
                    },
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    label: const Text('未推送'),
                    selected: _originFilter == 'unpushed',
                    onSelected: (_) {
                      setState(() => _originFilter = 'unpushed');
                      _applyFilter();
                    },
                  ),
                  const SizedBox(width: 6),
                  // ⚠️ 2026-12-04（456）：自动学习的题在这里可见。
                  //
                  // 用户诉求原话：「把自动学习的题放入题库查看插件」。
                  // 带上数量角标 —— 待确认是否在增长，一眼就能看出来，
                  // 不必再去「自动学习」设置页数卡片。
                  FilterChip(
                    label: Text(
                      _pendingIds.isEmpty
                          ? '待确认'
                          : '待确认 ${_pendingIds.length}',
                    ),
                    selected: _originFilter == 'pending',
                    onSelected: (_) {
                      setState(() => _originFilter = 'pending');
                      _applyFilter();
                    },
                  ),
                  if (_categories.isNotEmpty) ...[
                    const SizedBox(width: 10),
                    DropdownButton<String>(
                      value: _categoryFilter,
                      underline: const SizedBox.shrink(),
                      hint: const Text('分类'),
                      items: [
                        const DropdownMenuItem(value: '', child: Text('全部分类')),
                        ..._categories.map(
                          (c) => DropdownMenuItem(value: c, child: Text(c)),
                        ),
                      ],
                      onChanged: (v) {
                        setState(() => _categoryFilter = v ?? '');
                        _applyFilter();
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
          // ── 问题筛查（P1）────────────────────────────────────────
          // 自检页只给数字（「答案越界 22」「会拒绝 35 组」），用户看完
          // 不知道该改哪一条。这一行把问题变成可点的筛选项，
          // 点一下就能看到具体是哪些题。只显示计数 > 0 的类别，
          // 全库干净时整行不出现 —— 不给用户看没用的按钮。
          Builder(
            builder: (context) {
              final counts = _issueCounts();
              if (counts.isEmpty) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      Icon(
                        Icons.report_problem_outlined,
                        size: 16,
                        color: AppTokens.textSecondary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '问题筛查',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppTokens.textSecondary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      for (final issue in QuizItemIssue.values)
                        if ((counts[issue] ?? 0) > 0) ...[
                          FilterChip(
                            label: Text('${issue.label} ${counts[issue]}'),
                            selected: _issueFilter == issue.name,
                            visualDensity: VisualDensity.compact,
                            onSelected: (sel) {
                              setState(
                                () => _issueFilter = sel ? issue.name : '',
                              );
                              _applyFilter();
                            },
                          ),
                          const SizedBox(width: 6),
                        ],
                      if (_issueFilter.isNotEmpty)
                        TextButton(
                          onPressed: () {
                            setState(() => _issueFilter = '');
                            _applyFilter();
                          },
                          child: const Text('清除'),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
          Expanded(
            child: _filtered.isEmpty
                ? const Center(child: Text('暂无题目，去录入页添加'))
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                    itemCount: _filtered.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (ctx, i) {
                      final item = _filtered[i];
                      final selected = _selectedIds.contains(item.id);
                      final statusLabel = item.isCloud
                          ? '云端'
                          : QuizSyncStatus.label(item.syncStatus);
                      final statusColor = item.isCloud
                          ? Colors.indigo.shade700
                          : _syncStatusColor(item.syncStatus);
                      final statusBg = item.isCloud
                          ? Colors.indigo.withValues(alpha: 0.12)
                          : _syncStatusBg(item.syncStatus);
                      return Card(
                        margin: const EdgeInsets.symmetric(vertical: 6),
                        color: selected ? Colors.blue.withValues(alpha: 0.12) : null,
                        child: InkWell(
                          onLongPress: () {
                            if (!_selectMode) {
                              setState(() {
                                _selectMode = true;
                                _selectedIds.add(item.id);
                              });
                            }
                          },
                          onTap: _selectMode
                              ? () => _toggleSelected(item)
                              : null,
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (_selectMode) ...[
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          right: 8,
                                          top: 2,
                                        ),
                                        child: Icon(
                                          selected
                                              ? Icons.check_box_rounded
                                              : Icons
                                                    .check_box_outline_blank_rounded,
                                          size: 22,
                                          color: selected
                                              ? Colors.blue
                                              : AppTokens.textTertiary,
                                        ),
                                      ),
                                    ],
                                    Expanded(
                                      child: Text(
                                        item.question,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                          fontSize: 14,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      margin: const EdgeInsets.only(left: 8),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color:
                                            item.type ==
                                                QuizQuestionType.trueFalse
                                            ? Colors.orange.withValues(alpha: 0.12)
                                            : Colors.blue.withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        item.type == QuizQuestionType.trueFalse
                                            ? '判断'
                                            : '单选',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color:
                                              item.type ==
                                                  QuizQuestionType.trueFalse
                                              ? Colors.orange.shade700
                                              : Colors.blue.shade700,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: statusBg,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        statusLabel,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: statusColor,
                                        ),
                                      ),
                                    ),
                                    // 问题标记：让用户在列表里一眼看出这条题有什么毛病，
                                    // 不用先点进详情。点标记等同于点该题的问题筛选项。
                                    for (final issue in (_issues[item.id] ??
                                        const <QuizItemIssue>{})) ...[
                                      const SizedBox(width: 6),
                                      GestureDetector(
                                        onTap: () {
                                          setState(
                                            () => _issueFilter = issue.name,
                                          );
                                          _applyFilter();
                                        },
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Colors.amber.shade100,
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            issue.label,
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: Colors.brown.shade800,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                if ((item.imageUrl ?? '')
                                    .trim()
                                    .isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  _QuestionImagePreview(source: item.imageUrl!),
                                ],
                                if (item.category.trim().isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    '分类：${item.category}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: AppTokens.textSecondary,
                                    ),
                                  ),
                                ],
                                if ((item.lastSubmitError ?? '')
                                    .trim()
                                    .isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    '推送：${item.lastSubmitError}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: Colors.red.shade700,
                                    ),
                                  ),
                                ],
                                if (item.options.isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  ...item.options.asMap().entries.map((entry) {
                                    final o = entry.value;
                                    final isCorrect =
                                        QuizAnswerProjection.isCorrectOption(
                                          item,
                                          entry.key,
                                        );
                                    return Padding(
                                      padding: const EdgeInsets.only(bottom: 4),
                                      child: Row(
                                        children: [
                                          Icon(
                                            isCorrect
                                                ? Icons.check_circle_rounded
                                                : Icons.circle_outlined,
                                            size: 16,
                                            color: isCorrect
                                                ? Colors.green
                                                : Colors.grey,
                                          ),
                                          const SizedBox(width: 6),
                                          Expanded(
                                            child: Text(
                                              o,
                                              style: TextStyle(
                                                color: isCorrect
                                                    ? Colors.green.shade700
                                                    : null,
                                                fontWeight: isCorrect
                                                    ? FontWeight.w600
                                                    : null,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                  }),
                                ],
                                if (item.analysis != null &&
                                    item.analysis!.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    '解析：${item.analysis}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: AppTokens.textSecondary,
                                    ),
                                  ),
                                ],
                                if (!_selectMode) ...[
                                  const SizedBox(height: 8),
                                  Wrap(
                                    alignment: WrapAlignment.end,
                                    spacing: 0,
                                    children: [
                                      if (item.canPushToCloud)
                                        TextButton.icon(
                                          onPressed: _busy
                                              ? null
                                              : () =>
                                                    _pushToCloud(single: item),
                                          icon: const Icon(
                                            Icons.cloud_upload_rounded,
                                            size: 16,
                                          ),
                                          label: const Text('推送'),
                                        ),
                                      TextButton.icon(
                                        onPressed: () => _edit(item),
                                        icon: const Icon(
                                          Icons.edit_rounded,
                                          size: 16,
                                        ),
                                        label: const Text('编辑'),
                                      ),
                                      TextButton.icon(
                                        onPressed: () => Clipboard.setData(
                                          ClipboardData(
                                            text: _itemToCopy(item),
                                          ),
                                        ),
                                        icon: const Icon(
                                          Icons.copy_rounded,
                                          size: 16,
                                        ),
                                        label: const Text('复制'),
                                      ),
                                      TextButton.icon(
                                        onPressed: () => _delete(item),
                                        icon: const Icon(
                                          Icons.delete_outline_rounded,
                                          size: 16,
                                        ),
                                        label: const Text(
                                          '删除',
                                          style: TextStyle(color: Colors.red),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _QuizBankEditSheet extends StatefulWidget {
  const _QuizBankEditSheet({required this.item});

  final QuizBankItem item;

  @override
  State<_QuizBankEditSheet> createState() => _QuizBankEditSheetState();
}

class _QuizBankEditSheetState extends State<_QuizBankEditSheet> {
  late final TextEditingController _q;
  late final TextEditingController _analysis;
  late final List<TextEditingController> _opts;
  late QuizQuestionType _type;
  int? _correctIndex;
  QuizQuestionImage? _questionImage;
  bool _imageBusy = false;
  bool _isNewRule = false;

  @override
  void initState() {
    super.initState();
    final item = widget.item;
    _q = TextEditingController(text: item.question);
    _analysis = TextEditingController(text: item.analysis ?? '');
    _type = item.type;
    _isNewRule = item.isNewRule;
    final opts = List<String>.from(item.options);
    while (opts.length < 2) {
      opts.add('');
    }
    _opts = opts.map((e) => TextEditingController(text: e)).toList();
    final resolved = QuizAnswerProjection.resolve(item);
    _correctIndex = resolved.needsRepair ? null : resolved.matchedIndex;
  }

  @override
  void dispose() {
    _q.dispose();
    _analysis.dispose();
    for (final c in _opts) {
      c.dispose();
    }
    super.dispose();
  }

  void _setOptionCount(int n) {
    n = n.clamp(2, 8);
    while (_opts.length < n) {
      _opts.add(TextEditingController());
    }
    while (_opts.length > n) {
      _opts.removeLast().dispose();
    }
    if (_correctIndex != null && _correctIndex! >= n) _correctIndex = null;
    setState(() {});
  }

  Future<void> _pickQuestionImage() async {
    if (_imageBusy) return;
    setState(() => _imageBusy = true);
    try {
      final image = await QuizQuestionImageStore.pickAndPersist();
      if (image != null && mounted) setState(() => _questionImage = image);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('读取题图失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _imageBusy = false);
    }
  }

  void _submit() {
    final question = _q.text.trim();
    if (question.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('题目不能为空')));
      return;
    }
    final correctIndex = _correctIndex;
    final optionEntries = _opts
        .asMap()
        .entries
        .where((entry) => entry.value.text.trim().isNotEmpty)
        .toList();
    final options = optionEntries
        .map((entry) => entry.value.text.trim())
        .toList();
    if (options.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请至少填写一个选项')));
      return;
    }
    if (correctIndex == null ||
        !optionEntries.any((entry) => entry.key == correctIndex)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请选择正确答案')));
      return;
    }
    final correct = optionEntries
        .firstWhere((entry) => entry.key == correctIndex)
        .value
        .text
        .trim();
    final analysis = _analysis.text.trim();
    final result = QuizBankItem(
      id: widget.item.id,
      question: question,
      type: _type,
      options: options,
      correctAnswer: correct,
      analysis: analysis.isEmpty ? null : analysis,
      source: widget.item.source,
      createdAt: widget.item.createdAt,
      imageUrl: _questionImage?.path ?? widget.item.imageUrl,
      imageSha256: _questionImage?.sha256 ?? widget.item.imageSha256,
      imagePerceptualHash:
          _questionImage?.perceptualHash ?? widget.item.imagePerceptualHash,
      imageRegionHash:
          _questionImage?.regionHash ?? widget.item.imageRegionHash,
      category: widget.item.category,
      origin: widget.item.origin,
      syncStatus: widget.item.syncStatus,
      lastSubmitAt: widget.item.lastSubmitAt,
      lastSubmitError: widget.item.lastSubmitError,
      remoteSubmissionId: widget.item.remoteSubmissionId,
      isNewRule: _isNewRule,
    );
    // ⚠️ 2026-11-29 修复：换过题图后，必须用**新图**的四个字段覆盖，
    // 包括 sha256 与两个 hash。旧实现虽然走了 withQuestionImage，
    // 但上面 `QuizBankItem(...)` 构造时已把 imageSha256 等填成了旧值，
    // 一旦 withQuestionImage 的字段与构造参数有出入（例如某字段为 null
    // 就退回旧值），新旧 hash 会混在一份记录里 —— 于是匹配器拿旧指纹
    // 去比对一张新图，同图不同版本被当成两题。
    final edited = _questionImage == null
        ? result
        : result.withQuestionImage(
            imageUrl: _questionImage!.path,
            imageSha256: _questionImage!.sha256,
            imagePerceptualHash: _questionImage!.perceptualHash,
            imageRegionHash: _questionImage!.regionHash,
          );
    // 自检：换图后四个字段必须都来自新图。否则宁可报错也不写脏数据。
    if (_questionImage != null) {
      final img = _questionImage!;
      final consistent = edited.imageUrl == img.path &&
          edited.imageSha256 == img.sha256 &&
          edited.imagePerceptualHash == img.perceptualHash &&
          edited.imageRegionHash == img.regionHash;
      if (!consistent) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('题图指纹写入不一致，已取消保存（避免新旧指纹混用导致搜题错乱）'),
            ),
          );
        }
        return;
      }
    }
    Navigator.pop(context, edited);
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + bottom),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '编辑题目',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            SegmentedButton<QuizQuestionType>(
              segments: const [
                ButtonSegment(
                  value: QuizQuestionType.singleChoice,
                  label: Text('单选'),
                ),
                ButtonSegment(
                  value: QuizQuestionType.trueFalse,
                  label: Text('判断'),
                ),
              ],
              selected: {_type},
              onSelectionChanged: (s) {
                setState(() {
                  final wasTrueFalse = _type == QuizQuestionType.trueFalse;
                  _type = s.first;
                  if (_type == QuizQuestionType.trueFalse) {
                    _setOptionCount(2);
                    if (_opts[0].text.isEmpty) _opts[0].text = '正确';
                    if (_opts[1].text.isEmpty) _opts[1].text = '错误';
                    // ⚠️ 2026-11-29 补：切到判断题时选项被换成 正确/错误，
                    // 原来选中的下标可能指向被清空/改写的选项 ——
                    // 再点保存就会把「正确」当成用户确认的答案存下去。
                    // 这里清空选择，强制用户重新点一次。
                    if (!wasTrueFalse) _correctIndex = null;
                  }
                });
              },
            ),
            const SizedBox(height: 8),
            CheckboxListTile(
              value: _isNewRule,
              onChanged: (v) => setState(() => _isNewRule = v ?? false),
              title: const Text('新规题（旧题可手动补标）'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _q,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: '题目',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _imageBusy ? null : _pickQuestionImage,
              icon: _imageBusy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      _questionImage != null || widget.item.imageUrl != null
                          ? Icons.image_outlined
                          : Icons.add_photo_alternate_outlined,
                    ),
              label: Text(
                _questionImage != null
                    ? '已更换题图 · 点击再选'
                    : (widget.item.imageUrl?.isNotEmpty == true
                          ? '已有题图 · 点击更换'
                          : '上传题目图片'),
              ),
            ),
            if (widget.item.imagePerceptualHash?.isNotEmpty == true ||
                _questionImage != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  _questionImage != null
                      ? '新题图将用于同题不同图消歧。'
                      : '已具备图像指纹，答题助手会优先按题图匹配。',
                  style: TextStyle(fontSize: 11, color: AppTokens.textSecondary),
                ),
              ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Text('选项'),
                const Spacer(),
                IconButton(
                  onPressed: () => _setOptionCount(_opts.length - 1),
                  icon: const Icon(Icons.remove_circle_outline),
                  tooltip: '减少选项',
                ),
                Text('${_opts.length}'),
                IconButton(
                  onPressed: () => _setOptionCount(_opts.length + 1),
                  icon: const Icon(Icons.add_circle_outline),
                  tooltip: '增加选项',
                ),
              ],
            ),
            RadioGroup<int>(
              groupValue: _correctIndex,
              onChanged: (v) => setState(() => _correctIndex = v),
              child: Column(
                children: [
                  for (var i = 0; i < _opts.length; i++) ...[
                    Row(
                      children: [
                        Radio<int>(value: i),
                        Expanded(
                          child: TextField(
                            controller: _opts[i],
                            decoration: InputDecoration(
                              labelText:
                                  '${String.fromCharCode(0x41 + (i % 26))}. 选项（点左选正确答案）',
                              border: const OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                ],
              ),
            ),
            TextField(
              controller: _analysis,
              maxLines: 2,
              decoration: const InputDecoration(
                labelText: '解析（可选）',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _submit, child: const Text('保存修改')),
          ],
        ),
      ),
    );
  }
}

class _CloudSubscriptionSheet extends StatefulWidget {
  const _CloudSubscriptionSheet({
    required this.catalogs,
    required this.initiallySelected,
  });

  final List<QuizCloudCatalog> catalogs;
  final Set<String> initiallySelected;

  @override
  State<_CloudSubscriptionSheet> createState() =>
      _CloudSubscriptionSheetState();
}

class _CloudSubscriptionSheetState extends State<_CloudSubscriptionSheet> {
  late final Set<String> _selected;

  @override
  void initState() {
    super.initState();
    _selected = {...widget.initiallySelected};
    if (_selected.isEmpty) {
      for (final c in widget.catalogs) {
        final id = c.id.isNotEmpty ? c.id : c.name;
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
                    final id = c.id.isNotEmpty ? c.id : c.name;
                    final checked = _selected.contains(id);
                    return CheckboxListTile(
                      value: checked,
                      dense: true,
                      title: Text(c.name.isEmpty ? id : c.name),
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
                          catalogs.map((c) => c.id.isNotEmpty ? c.id : c.name),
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

import 'quiz_bank.dart';

/// 本地题库质量的只读摘要，给自检页和报障文本用。
///
/// 背景（2026-11-22）：用户报「答题助手题目匹配 bug 很多」，实测题库 3616 题里
/// 134 组同题干不同答案、图形题几乎没图 —— 这些是**数据形态**问题，不是匹配算法
/// 能通过调阈值解决的。以前要我手工跑脚本才能看到，现在用户自己就能在自检页看到。
///
/// ## 2026-11-29 口径修正（重要）
///
/// 原实现只按「题干」分组统计同题干异答案，真机报出「133 组 / 663 题」。
/// 这个数字**严重偏高并误导用户**：题干相同的题只要**选项集不同**，
/// 匹配器就能凭选项区分，根本不是问题，也不会触发任何拒绝。
///
/// 按服务端题库（3525 published）复算两种口径：
///   · 只按题干分组：        116 组 / 616 题   ← 原实现报的这类数字
///   · 题干 + 选项集相同：     40 组 /  86 条   ← 真正会被拒绝的
/// 差额 76 组 / 530 题全是「选项能区分」，属于正常数据。
///
/// 现在两个口径分开报：
///   · [riskGroups]      = 题干+选项集都相同且答案互斥 → 会触发拒绝，该修数据
///   · [stemOnlyGroups]  = 仅题干相同、尚能凭选项区分    → 不是问题，仅告知
///
/// 让用户看到「会拒绝 40 组」而不是「133 组」，不会被吓得去补一批
/// 本来能正常作答的题。
class QuizBankQualitySummary {
  const QuizBankQualitySummary({
    required this.total,
    required this.riskGroups,
    required this.riskItems,
    required this.stemOnlyGroups,
    required this.stemOnlyItems,
    required this.withImage,
    required this.withRegionHash,
    required this.newRule,
    required this.answerOutOfRange,
    this.riskGroupsWithoutImage = 0,
  });

  final int total;

  /// **会触发拒绝**的组数：题干 + 选项集完全相同，答案却互斥。
  final int riskGroups;

  /// 上述组涉及的题目条数。
  final int riskItems;

  /// 仅题干相同、选项集有差异 —— 能凭选项区分，**不是问题**。
  final int stemOnlyGroups;
  final int stemOnlyItems;

  final int withImage;
  final int withRegionHash;
  final int newRule;
  final int answerOutOfRange;

  /// 有风险（会拒绝）的组里，其中无题图证据的组数。
  ///
  /// 当前实现下它与 [riskGroups] 相等：带任何题图证据的组都不计入风险
  /// （匹配器能凭 dHash 区分）。保留这个字段是为了让 `describe()` 能把
  /// 「总风险」与「其中无图」分开表述 —— 将来若允许"有图但仍拒绝"的
  /// 情况存在，UI 不必改口径。
  final int riskGroupsWithoutImage;

  /// 题库规范化的统一口径：题干或选项都走同一个清洗函数，
  /// 保证「分组键」与匹配器判据一致（否则统计出来的组数没有意义）。
  static String _norm(String? s) =>
      QuizBankTextNormalizer.cleanForMatch(s ?? '');

  /// 公开的题干归一化（供引擎做「是否同一题干」判定）。
  ///
  /// 与内部分组键用的是**同一个**清洗函数，避免各写一套导致口径漂移 ——
  /// 2026-11-29 真机事故就是「引擎用的判据」与「统计用的判据」不一致
  /// 导致误报「2 种互斥答案」。
  static String normalizeStem(String? question) => _norm(question);

  /// 题干 + 排序后选项集的分组键。
  ///
  /// 用 `\u0000` / `\u0001` 作分隔符：题干里不可能出现控制字符，
  /// 避免「题干末尾恰好带选项首字」这类拼接歧义。
  static String _keyOf(QuizBankItem item) {
    final optKey = item.options.map(_norm).toList()..sort();
    return '${_norm(item.question)}\u0000${optKey.join('\u0001')}';
  }

  static QuizBankQualitySummary summarize(List<QuizBankItem> items) {
    final byStem = <String, List<QuizBankItem>>{};
    final byKey = <String, List<QuizBankItem>>{};

    var withImage = 0;
    var withRegionHash = 0;
    var newRule = 0;
    var answerOutOfRange = 0;

    for (final item in items) {
      final stem = _norm(item.question);
      if (stem.isNotEmpty) {
        (byStem[stem] ??= []).add(item);
        (byKey[_keyOf(item)] ??= []).add(item);
      }
      final hasImg = (item.imageUrl ?? '').trim().isNotEmpty ||
          (item.imagePerceptualHash ?? '').trim().isNotEmpty;
      if (hasImg) withImage++;
      if ((item.imageRegionHash ?? '').trim().isNotEmpty) withRegionHash++;
      if (item.isNewRule) newRule++;
      // ⚠️ 2026-11-29 修复：口径必须与**展示层**一致，否则统计出来的
      // 「答案越界」是假告警。
      //
      // 原实现用精确字符串比较 `options.any((o) => o.trim() == answer)`，
      // 不认字母答案、不认空白归一。而题库页展示答案走的是
      // `QuizAnswerProjection.resolve()` —— 它能：
      //   · 把字母 'A'/'C' 投影成第 1/3 个选项的原文
      //   · 容忍答案两侧空白、全角半角
      //
      // 实测（同一批 4 条题）：
      //   统计层 answerOutOfRange = 2
      //   展示层 needsRepair      = 0 条
      // 也就是用户在自检页看到「答案越界 22」跑去题库页逐条核对，
      // 会发现每条都显示得好好的 —— 白折腾。
      //
      // 现在统一用 QuizAnswerProjection 判：它说 needsRepair 才算真越界。
      final answer = item.correctAnswer.trim();
      if (answer.isNotEmpty && QuizAnswerProjection.needsRepair(item)) {
        answerOutOfRange++;
      }
    }

    // ── 会触发拒绝：题干 + 选项集都相同，答案互斥 ──
    //
    // 注意：带题图证据的组**不算风险** —— 匹配器能凭 dHash 区分，
    // 用户也能对照题图作答。这类组只会在「无题图」时才真正被拒绝。
    var riskGroups = 0;
    var riskItems = 0;
    var riskNoImage = 0;
    for (final group in byKey.values) {
      if (group.length < 2) continue;
      if (group.map((e) => e.correctAnswer.trim()).toSet().length <= 1) continue;
      final anyImage = group.any((e) =>
          (e.imageUrl ?? '').trim().isNotEmpty ||
          (e.imagePerceptualHash ?? '').trim().isNotEmpty ||
          (e.imageRegionHash ?? '').trim().isNotEmpty);
      if (anyImage) continue;
      riskGroups++;
      riskItems += group.length;
      riskNoImage++;
    }

    // ── 仅题干相同：答案互斥但选项集不同，能凭选项区分，不是问题 ──
    var stemOnlyGroups = 0;
    var stemOnlyItems = 0;
    for (final group in byStem.values) {
      if (group.length < 2) continue;
      if (group.map((e) => e.correctAnswer.trim()).toSet().length <= 1) continue;
      // 该题干若已整体计入 risk（所有子集都会拒绝），就不再重复计 stemOnly。
      // 判据：题干下是否**存在**能区分答案的不同选项集 ——
      // 存在就说明至少有一部分题能正常作答，值得单独告知。
      final riskyKeys = <String>{};
      for (final item in group) {
        final k = _keyOf(item);
        final peers = byKey[k] ?? const <QuizBankItem>[];
        if (peers.map((e) => e.correctAnswer.trim()).toSet().length > 1) {
          riskyKeys.add(k);
        }
      }
      final allKeys = group.map(_keyOf).toSet();
      // 只要还有「不构成风险」的选项集，就算能区分。
      if (allKeys.length > riskyKeys.length) {
        stemOnlyGroups++;
        stemOnlyItems += group.length;
      }
    }

    return QuizBankQualitySummary(
      total: items.length,
      riskGroups: riskGroups,
      riskItems: riskItems,
      stemOnlyGroups: stemOnlyGroups,
      stemOnlyItems: stemOnlyItems,
      withImage: withImage,
      withRegionHash: withRegionHash,
      newRule: newRule,
      answerOutOfRange: answerOutOfRange,
      riskGroupsWithoutImage: riskNoImage,
    );
  }

  /// 一行式摘要，直接进「复制结论」。
  ///
  /// 措辞刻意区分「会拒绝」与「能区分」：前者才是要修的数据，
  /// 后者只是告知。旧版把两者合称「同题干异答案 133 组」，
  /// 让用户以为半个题库都是坏的。
  String describe() =>
      '题库 $total 题｜会拒绝 $riskGroups 组/$riskItems 条'
      '｜同题干但选项可区分 $stemOnlyGroups 组/$stemOnlyItems 题'
      '｜带题图 $withImage（区域指纹 $withRegionHash）'
      '｜新规标记 $newRule｜答案越界 $answerOutOfRange';
}

/// 「这题必须看图才能答」的判断题干指纹集合。
///
/// ## 为什么需要它（2026-11-29）
///
/// 真机日志：一道题（图中路段不允许掉头。）本地题库拒绝作答后，要等
/// **7.3 秒** AI 读屏返回。这 7 秒里用户看到的只是「检索中」。
///
/// 但那 36 组 / 78 条无题图的风险题**是确定会拒绝的**（数据形态固定，
/// 不会因为这次运气好就能从文字分辨）。每次都在本地白跑一遍、白等一遍，
/// 纯属浪费。
///
/// 把这些题干记账后，下次命中就直接走 AI 读屏，省掉本地那一段。
///
/// ## 为什么不硬编码那 24 个题干
///
/// 题库会增删，硬编码必然过期。改为**运行时从题库算**：凡满足
/// 「题干 + 选项集完全相同、答案互斥、无任何题图证据」的题干，就是看图题。
/// 这样题库更新后自动跟着变。
///
/// ## 误伤边界
///
/// 只认「选项集也逐字相同」的情况。选项不同的同题干题（那 76 组 / 530 题）
/// 能凭选项区分，**不能**被误判成看图题 —— 否则会白白把正常题推给 AI，
/// 既慢又费额度。
class QuizVisualOnlyStems {
  QuizVisualOnlyStems._(this._stems);

  /// 从题库快照算出所有「必靠看图」的题干指纹。
  factory QuizVisualOnlyStems.fromItems(List<QuizBankItem> items) {
    final byKey = <String, List<QuizBankItem>>{};
    for (final item in items) {
      final stem = QuizBankQualitySummary._norm(item.question);
      if (stem.isEmpty) continue;
      (byKey[QuizBankQualitySummary._keyOf(item)] ??= []).add(item);
    }
    final stems = <String>{};
    for (final group in byKey.values) {
      if (group.length < 2) continue;
      if (group.map((e) => e.correctAnswer.trim()).toSet().length <= 1) {
        continue;
      }
      // 有任何题图证据（URL 或 dHash）就不算 —— 匹配器能凭图区分。
      final anyImage = group.any((e) =>
          (e.imageUrl ?? '').trim().isNotEmpty ||
          (e.imagePerceptualHash ?? '').trim().isNotEmpty ||
          (e.imageRegionHash ?? '').trim().isNotEmpty);
      if (anyImage) continue;
      stems.add(QuizBankQualitySummary._norm(group.first.question));
    }
    return QuizVisualOnlyStems._(stems);
  }

  final Set<String> _stems;

  int get length => _stems.length;

  /// 这个题干是否已知「必须看图才能答」。
  bool contains(String question) {
    if (_stems.isEmpty) return false;
    final stem = QuizBankQualitySummary._norm(question);
    return stem.isNotEmpty && _stems.contains(stem);
  }

  /// 供自检/日志展示。
  List<String> get debugSamples => _stems.take(10).toList();
}

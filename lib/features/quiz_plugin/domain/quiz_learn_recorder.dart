/// 「答错自动入库」的落库层。
///
/// ⚠️ 2026-12-01 用户需求：
///   「答对的题会自动跳到下一道题继续作答，只有答错了会停留到这道题，
///     然后把这道题正确的题目信息及答案存入本地题库，如果有相同题目的题
///     就把答案更新帮我覆盖服务端，如果是新题就追加更新题库」
///
/// 用户选定的策略（clarify 已确认）：
///   ① 答错 → 先入本地库 + 弹一次确认，确认后才推服务端
///   ② 「看到正确答案就入库」（含没作答的题）和「仅答错的题入库」两种都要，
///      **但新题和改答案要分开统计**
///   ③ 题图：整张存 + 框选区域都支持，优先整张
///
/// 本文件只做**本地库**这一步（不碰网络），所以能离线工作、可单测。
/// 推送单独一层（[QuizLearnPushQueue]），确认后才动。
///
/// ## 为什么「同题异答案」不能一律覆盖
///
/// 题库里既有硬约束（历史踩过坑）：**同题干不同答案允许并存**，
/// 去重时必须保留。原因：
///   · 图片题题干都是「这个标志是何含义？」，答案各不相同 —— 强行覆盖会毁掉一整批
///   · 新规题同题干新旧答案并存
///
/// 所以只有「题干**且**选项集合都一致」时才算「同一道题，可以改答案」；
/// 仅题干相同 → 记为新变体（variant），不覆盖任何已有记录。
library;

import './quiz_answer_readback.dart';
import './quiz_bank.dart';

/// 一次学习入库的分类。
enum QuizLearnKind {
  /// 题库里没有这道题 → 追加。
  newQuestion,

  /// 题库里有同题、但答案不同 → 改答案。
  answerUpdated,

  /// 题库里已有同题同答案 → 无需写入（可能是我们刚记过，或本来就对）。
  alreadyKnown,

  /// 数据不足以入库（题干/选项/答案缺失，或题干与题库多条冲突）。
  skipped,
}

class QuizLearnOutcome {
  const QuizLearnOutcome({
    required this.kind,
    required this.reason,
    this.item,
    this.previousAnswer = '',
    this.conflictingIds = const [],
  });

  final QuizLearnKind kind;

  /// 人类可读的原因，直接进日志/自检页。
  final String reason;

  /// 写入后的题库条目（newQuestion / answerUpdated 时有值）。
  final QuizBankItem? item;

  /// 改答案前的旧答案（answerUpdated 时用于展示与回滚提示）。
  final String previousAnswer;

  /// 若题干命中多条且答案互斥，这里列出候选 id（此时不写库）。
  final List<String> conflictingIds;

  bool get wrote => item != null;

  String get label {
    switch (kind) {
      case QuizLearnKind.newQuestion:
        return '新题';
      case QuizLearnKind.answerUpdated:
        return '改答案';
      case QuizLearnKind.alreadyKnown:
        return '已有';
      case QuizLearnKind.skipped:
        return '跳过';
    }
  }
}

/// 把一次「读到的题 + 判定结果」转成题库写入。
class QuizLearnRecorder {
  QuizLearnRecorder._();

  /// 把「答案」规范化成**选项正文**。
  ///
  /// ⚠️ 2026-12-02 真机缺陷：驾考宝典解析区的「答案」是**字母**（`答案 D`），
  /// 而题库里存的是正文（`硬路肩允许行驶起点`）。若原样把 `D` 当答案：
  ///   · `opts.firstWhere(_sameOption(o, 'D'))` 恒为空
  ///   · 落到"答案「D」不在卷面选项里，疑似跨题串答案，不入库"
  ///   ⇒ 学习链路对**字母答案形态**完全失效（真机上这种最普遍）。
  ///
  /// 映射规则：纯字母（A-H，可带 `A.`/`A、`/`A：` 前缀）→ 取对应位置选项正文。
  /// 映射不到（越界/空选项）就返回空串，由调用方按"不入库"处理，**不猜**。
  ///
  /// ⚠️ 2026-12-03 真机缺陷（用户截图）：待确认卡片显示 `答案：『D』 → 『D』`，
  /// 也就是**入库的"正文"仍是一个字母**。调用方以为映射成功了，
  /// 但题库里存的是脏数据 —— 下次读题永远对不上。
  ///
  /// 根因：本函数只保证"返回了某个选项"，**没保证那个选项是正文**。
  /// 有两条路径会漏：
  ///   ① `options[i]` 本身就是 `"D"`（题图题/选项渲染成图形的 App，
  ///      无障碍只采到字母徽标、采不到选项文字）；
  ///   ② 选项只有 1 项且恰好等于答案字母时，第 103 行的 `_sameOption` 直接命中。
  ///
  /// 现在统一在出口把关：**结果若仍是纯字母，一律返回空串**（=不入库）。
  /// 宁可少量题目不入库，也不能往题库里灌"答案是 D"这种脏数据。
  static final _pureLetter = RegExp(r'^[A-Ha-h]\s*[.．、:：)）]?\s*$');

  static String resolveAnswerText(String raw, List<String> options) {
    final v = raw.trim();
    if (v.isEmpty) return '';
    // 已经是正文且能对上选项 → 直接用（文本形态答案走这里）
    for (final o in options) {
      if (o.trim().isNotEmpty && _sameOption(o, v)) {
        final hit = o.trim();
        // 选项自己就是字母（没采到正文）→ 不算映射成功
        return _pureLetter.hasMatch(hit) ? '' : hit;
      }
    }
    // 字母形态 → 映射到选项正文
    final m = RegExp(r'^([A-Ha-h])\s*[.．、:：)）]?\s*$').firstMatch(v) ??
        RegExp(r'^([A-Ha-h])\s*[.．、:：)）]').firstMatch(v);
    if (m != null) {
      final idx = m.group(1)!.toUpperCase().codeUnitAt(0) - 65;
      if (idx >= 0 && idx < options.length) {
        final opt = options[idx].trim();
        if (opt.isEmpty) return '';
        // ⚠️ 关键防线：选项正文还是字母 ⇒ 说明只采到徽标、没采到文字。
        // 此时返回 opt 会让调用方以为成功，把 "D" 当正文写进题库。
        return _pureLetter.hasMatch(opt) ? '' : opt;
      }
    }
    return '';
  }

  /// 题干归一（与 [QuizBankTextNormalizer.cleanForMatch] 口径一致）。
  static String _stemKey(String q) =>
      QuizBankTextNormalizer.cleanForMatch(q);

  /// 选项集合归一（排序后拼接）—— 用于判断"同一道题"。
  static String _optionsKey(List<String> options) {
    final norm = options
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((e) => e.isNotEmpty)
        .toList()
      ..sort();
    return norm.join('|');
  }

  /// 判断两个题库条目是否"同一道题"。
  ///
  /// 条件：题干归一相同 **且** 选项集合归一相同。
  ///
  /// 只用题干相同是不够的：图片题的题干全是「这个标志是何含义？」，
  /// 覆盖会把一整批图片题的答案写成同一个。
  static bool isSameQuestion(
    QuizBankItem a, {
    required String stemKey,
    required String optionsKey,
  }) {
    return _stemKey(a.question) == stemKey &&
        _optionsKey(a.options) == optionsKey;
  }

  /// 记录一道题的正确答案到本地题库。
  ///
  /// [readback] 提供「正确答案」；[verdict] 决定是否允许入库：
  ///   · `wrong`  → 用户答错，正是要记的场景
  ///   · `correct` → 默认不入库；但开了 [allowWhenNotWrong] 时**只收新题**
  ///     （见下方 2026-12-03 补丁）
  ///   · `unknown` → 由 [allowWhenNotWrong] 决定（"看到正确答案就入库"）
  ///
  /// 返回 [QuizLearnOutcome]，调用方据此决定是否进确认队列。
  static Future<QuizLearnOutcome> record({
    required String question,
    required List<String> options,
    required QuizAnswerReadback readback,
    required String questionType,
    bool allowWhenNotWrong = false,
    String? imagePath,
    String? imageSha256,
    String? imagePerceptualHash,
    String? imageRegionHash,
    String analysis = '',
    String source = '答错自动录入',
  }) async {
    // ---------- 1) 前置校验：数据不完整一律不入库 ----------
    final stem = question.trim();
    final rawAnswer = readback.correctText.trim();
    if (stem.isEmpty) {
      return const QuizLearnOutcome(
        kind: QuizLearnKind.skipped,
        reason: '题干为空，不入库',
      );
    }
    if (rawAnswer.isEmpty) {
      // ⚠️ 2026-12-03：答对且「没读到答案栏」时，卷面上的「您选了 X」本身就是答案。
      //
      // 真机卷面（用户 2026-12-03 20:00 截图）底部是「答案 B 您选」——
      // 「答案」与「B」之间**没有冒号**，而且后面还跟着「您选」。
      // 原来 `_answerLine` 要求 `答案[:：]内容`，于是这一行整个被漏掉，
      // 日志里 `answer=(空)`，学习链路判不出答案直接跳过。
      //
      // 兜底：判对错已成立（isKnown）且读到「您选了哪个」时，用所选那个。
      // 只在 **correct** 时兜底 —— 答错时「您选的」恰恰是错的，绝不能用。
      final byChoice = readback.verdict == QuizAnswerVerdict.correct
          ? readback.chosenText.trim()
          : '';
      if (byChoice.isEmpty) {
        return const QuizLearnOutcome(
          kind: QuizLearnKind.skipped,
          reason: '没读到「答案：」行，无法确定正确答案，不入库',
        );
      }
      // 用所选正文继续后续流程（下面 resolveAnswerText 会再校验它是不是选项之一）
      return _recordCore(
        stem: stem,
        options: options,
        rawAnswer: byChoice,
        readback: readback,
        questionType: questionType,
        allowWhenNotWrong: allowWhenNotWrong,
        imagePath: imagePath,
        imageSha256: imageSha256,
        imagePerceptualHash: imagePerceptualHash,
        imageRegionHash: imageRegionHash,
        analysis: analysis,
        source: source,
      );
    }
    return _recordCore(
      stem: stem,
      options: options,
      rawAnswer: rawAnswer,
      readback: readback,
      questionType: questionType,
      allowWhenNotWrong: allowWhenNotWrong,
      imagePath: imagePath,
      imageSha256: imageSha256,
      imagePerceptualHash: imagePerceptualHash,
      imageRegionHash: imageRegionHash,
      analysis: analysis,
      source: source,
    );
  }

  static Future<QuizLearnOutcome> _recordCore({
    required String stem,
    required List<String> options,
    required String rawAnswer,
    required QuizAnswerReadback readback,
    required String questionType,
    required bool allowWhenNotWrong,
    String? imagePath,
    String? imageSha256,
    String? imagePerceptualHash,
    String? imageRegionHash,
    required String analysis,
    required String source,
  }) async {
    // 选项不足 2 项：选择题无法定位答案，判断题必须有 2 项
    final opts = options.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (opts.length < 2) {
      return QuizLearnOutcome(
        kind: QuizLearnKind.skipped,
        reason: '选项只有 ${opts.length} 项，不入库（可能采集不全）',
      );
    }
    // 判定门槛：非答错场景需要显式允许
    //
    // ⚠️ 顺序很重要（有源码契约测试守着）：判定必须在**答案落位之前**。
    // 否则一道"没答错但答案恰好是字母越界"的题，会先被报成"跨题串答案"，
    // 日志把人往错误方向带。
    if (!readback.isWrong && !allowWhenNotWrong) {
      return QuizLearnOutcome(
        kind: QuizLearnKind.skipped,
        reason: '判定=${readback.verdict.name}，未答错且未开启"见答案即入库"',
      );
    }
    // ⚠️ 字母答案必须映射成正文再落库，否则：
    //   ① `_sameOption(o, 'D')` 恒为空 → 被判"跨题串答案"拒绝入库
    //   ② 即使侥幸入库，题库里存个「D」是脏数据，下次读题永远对不上
    final ans = resolveAnswerText(rawAnswer, opts);
    if (ans.isEmpty) {
      return QuizLearnOutcome(
        kind: QuizLearnKind.skipped,
        reason: '答案「$rawAnswer」无法映射到卷面选项，不入库',
      );
    }
    // 答案必须能对上某个选项，否则是脏数据（用户截图里那种跨题串答案）
    final matchedOption = opts.firstWhere(
      (o) => _sameOption(o, ans),
      orElse: () => '',
    );
    if (matchedOption.isEmpty) {
      return QuizLearnOutcome(
        kind: QuizLearnKind.skipped,
        reason: '答案「$ans」不在卷面选项里，疑似跨题串答案，不入库',
      );
    }

    // ---------- 2) 找题库里是否已有这道题 ----------
    final all = await QuizBankStorage.loadAll();
    final stemKey = _stemKey(stem);
    final optionsKey = _optionsKey(opts);
    final same = all
        .where((it) => isSameQuestion(it, stemKey: stemKey, optionsKey: optionsKey))
        .toList();

    if (same.isEmpty) {
      // ---------- 新题 ----------
      final item = QuizBankItem(
        id: '',
        question: stem,
        type: questionType == 'true_false'
            ? QuizQuestionType.trueFalse
            : QuizQuestionType.singleChoice,
        options: opts,
        correctAnswer: matchedOption,
        analysis: analysis.trim().isEmpty ? null : analysis.trim(),
        source: source,
        createdAt: DateTime.now(),
        imageUrl: imagePath,
        imageSha256: imageSha256,
        imagePerceptualHash: imagePerceptualHash,
        imageRegionHash: imageRegionHash,
      );
      final saved = await QuizBankStorage.upsertItem(item);
      // upsertItem 返回全量；按身份键找回刚写的那条
      final written = saved.firstWhere(
        (it) => isSameQuestion(it, stemKey: stemKey, optionsKey: optionsKey),
        orElse: () => item,
      );
      return QuizLearnOutcome(
        kind: QuizLearnKind.newQuestion,
        reason: '题库无此题，已追加',
        item: written,
      );
    }

    if (same.length > 1) {
      // 同题多答案是合法数据（图片题/新规题），不能猜哪个对
      final distinct = same
          .map((e) => QuizBankTextNormalizer.normalizeOption(e.correctAnswer))
          .toSet();
      if (distinct.length > 1) {
        return QuizLearnOutcome(
          kind: QuizLearnKind.skipped,
          reason: '题干+选项命中 ${same.length} 条且答案互斥，不猜、不入库',
          conflictingIds: same.map((e) => e.id).toList(),
        );
      }
    }

    // ---------- 已有同题 ----------
    final existing = same.first;

    // ⚠️ 2026-12-03 新增：**答对 + 题库已有此题 ⇒ 直接跳过，不进待确认队列**。
    //
    // 用户 2026-12-03 20:00 反馈：「像这种就算做对了，但是是新题也会自动录入题库吗？」
    // 并确认要「答对时只在题库确实没有这题时才入待确认队列」。
    //
    // 设计理由：
    //   ① 答对的信号本来比答错弱 —— 正确答案只能靠"您选的就是对的"反推，
    //      一旦手滑点错或页面延迟，就会把错答案当正确答案写进去；
    //   ② 题库已有同题时，这次"学习"没有任何新增信息，只会让待确认列表
    //      堆满已经会的题，用户每次都得清一遍。
    //
    // 所以：答对场景的价值**只在于补题库缺口**（新题），不在于"再确认一遍已知题"。
    // 答错场景不受影响 —— 那时 LearNKind.answerUpdated 是真正有价值的信号
    // （题库答案错了需要改），仍照常进队列。
    if (!readback.isWrong) {
      return QuizLearnOutcome(
        kind: QuizLearnKind.alreadyKnown,
        reason: '答对且题库已有此题，不重复收录（答对只补新题）',
        item: existing,
        previousAnswer: existing.correctAnswer,
      );
    }

    final oldNorm =
        QuizBankTextNormalizer.normalizeOption(existing.correctAnswer);
    final newNorm = QuizBankTextNormalizer.normalizeOption(matchedOption);
    if (oldNorm == newNorm) {
      return QuizLearnOutcome(
        kind: QuizLearnKind.alreadyKnown,
        reason: '题库已有同题同答案，无需写入',
        item: existing,
        previousAnswer: existing.correctAnswer,
      );
    }

    // ---------- 改答案 ----------
    // ⚠️ 必须显式置回 local_only：改过的答案还没推送，不能让它在 UI 上
    // 继续显示「已上云」——那会让用户以为服务端已经是新答案。
    //
    // 同时补图：已有题往往没图（题库「带题图 42」），这次既然截到了，
    // 就顺手补上，不必等下次。只在原记录没图时补，不覆盖已有图。
    final hasImage = (existing.imageUrl ?? '').trim().isNotEmpty;
    final patched = existing.copyWith(
      correctAnswer: matchedOption,
      analysis: analysis.trim().isEmpty ? existing.analysis : analysis.trim(),
      source: source,
      syncStatus: QuizSyncStatus.localOnly,
      clearLastSubmitError: true,
      clearRemoteSubmissionId: true,
      imageUrl: hasImage ? null : imagePath,
      imageSha256: hasImage ? null : imageSha256,
      imagePerceptualHash: hasImage ? null : imagePerceptualHash,
      imageRegionHash: hasImage ? null : imageRegionHash,
    );
    final saved = await QuizBankStorage.upsertItem(patched);
    final written = saved.firstWhere(
      (it) => it.id == existing.id,
      orElse: () => patched,
    );
    return QuizLearnOutcome(
      kind: QuizLearnKind.answerUpdated,
      reason: '题库答案「${existing.correctAnswer}」→「$matchedOption」',
      item: written,
      previousAnswer: existing.correctAnswer,
    );
  }

  static bool _sameOption(String a, String b) {
    final na = QuizBankTextNormalizer.normalizeOption(a);
    final nb = QuizBankTextNormalizer.normalizeOption(b);
    if (na.isEmpty || nb.isEmpty) return false;
    return na == nb || na.contains(nb) || nb.contains(na);
  }
}

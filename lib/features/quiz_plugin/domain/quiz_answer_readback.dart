/// 从读屏/OCR 文本里抽出「用户本题选了什么」以及「本题对不对」。
///
/// ⚠️ 2026-12-01 用户提出「答错自动入库」功能时才建这个文件。
///
/// 背景事实（用户确认）：
///   · 驾考 App **只有作答完成后**才显示「答案：xxx」解析区
///   · 答对 → 自动跳到下一题；答错 → 停在这题
///   · 因此「看到答案行」≈「已作答」，但**不等于知道对错**
///
/// 现有代码把「您选择 B」当**噪声丢掉**（`ocr_quiz_parser.dart` 的
/// `_noiseLines` 里就有 `'您选择'`），从未用于判定作答。而「答对/答错」
/// 是自动入库的前提 —— 判错方向就会把错答案写进题库，越用越错。
///
/// 判定优先级（强 → 弱）：
///   1. 文本里有「您选择 X」+「答案：Y」→ 直接比对（最可靠）
///   2. 有「回答正确 / 回答错误」字样 → 直接采用
///   3. 都没有 → 返回 unknown，**绝不猜**
///
/// 第 3 条是硬约束：宁可让这道题不入库，也不能把「猜出来的对错」当依据。
library;

/// 一次作答的判定结果。
enum QuizAnswerVerdict {
  /// 明确答对。
  correct,

  /// 明确答错。
  wrong,

  /// 无法判定（没读到「您选择」，也没有「回答正确/错误」字样）。
  ///
  /// 调用方必须把它当「不满足入库条件」处理，不能当 correct。
  unknown,
}

class QuizAnswerReadback {
  const QuizAnswerReadback({
    required this.verdict,
    this.chosenLetter,
    this.chosenText = '',
    this.correctText = '',
    this.evidence = '',
  });

  const QuizAnswerReadback.unknown()
      : verdict = QuizAnswerVerdict.unknown,
        chosenLetter = null,
        chosenText = '',
        correctText = '',
        evidence = '';

  final QuizAnswerVerdict verdict;

  /// 用户选择的字母（A/B/C/D），读不到为 null。
  final String? chosenLetter;

  /// 用户选择的选项正文（若能从卷面选项里解析出来）。
  final String chosenText;

  /// App 显示的正确答案正文（来自「答案：xxx」行）。
  final String correctText;

  /// 判定依据的原文片段，写日志用（便于事后复核判定是否可信）。
  final String evidence;

  bool get isCorrect => verdict == QuizAnswerVerdict.correct;
  bool get isWrong => verdict == QuizAnswerVerdict.wrong;
  bool get isKnown => verdict != QuizAnswerVerdict.unknown;
}

class QuizAnswerReadbackParser {
  QuizAnswerReadbackParser._();

  /// 「您选择 B」/「你的选择是B」/「已选择 C」/「我的选择：D」/「您选 C」
  ///
  /// 注意：必须允许「您选择」「你选择」「已选择」「我的选择」多种写法，
  /// 不同驾考 App 文案不一样。字母限定 A-H。
  ///
  /// ⚠️ 2026-12-02 真机缺陷：驾考宝典的实际文案是「**您选 C 未命中**」，
  /// 是「选」不是「选择」。原来只写 `选择` 导致：
  ///   correctText 能取到「答案 D」，但 chosenLetter 恒为 null
  ///   ⇒ evidence=`no-verdict` ⇒ verdict=unknown ⇒ 永远不入库。
  /// 真机 18:41 现场 4 次捕获全是 unknown，根因就在这里。
  ///
  /// 把「选择」的「择」做成可选（`选择?`），两种写法一起认。
  /// 「是|了|为」必须保留 —— 删掉会破坏「你的选择是C」（既有测试抓到）。
  static final _chosenLetter = RegExp(
    r'(?:您|你|已|我的)?\s*选(?:择)?\s*(?:了|是|为)?\s*[:：]?\s*'
    r'([A-Ha-h])'
    r'(?![A-Za-z0-9\u4e00-\u9fa5])',
  );

  /// 「您选择：停车等待」这种给出正文而非字母的形态。
  static final _chosenText = RegExp(
    r'(?:您|你|已|我的)\s*选(?:择)?\s*(?:了|是|为)?\s*[:：]\s*'
    r'([^\s，。；;、]{1,30})',
  );

  /// 「回答正确」/「回答错误」/「答对了」/「答错了」/「回答不正确」
  ///
  /// ⚠️ 「不正确」必须显式列出：「回答不正确」里含「正确」子串，
  /// 只按子串匹配会把它判成答对 —— 这正是本文件测试抓到的第一个缺陷。
  static final _verdictCorrect = RegExp(r'回答正确|答对|答案正确|√|✔');
  static final _verdictWrong =
      RegExp(r'回答错误|回答不正确|答错|答案错误|答案不正确|×|✘|✗');

  /// 「答案：xxx」/「答案 B 您选」行。
  ///
  /// ⚠️ 2026-12-03 真机修正：原正则 `答案[:：]内容` 要求**必须有冒号**。
  /// 但真机卷面（用户 20:00 截图）底部是「**答案 B 您选**」——
  /// 「答案」与「B」之间没有冒号，后面还跟着「您选」。
  /// 结果这一行整个被漏掉，日志 `answer=(空)`，学习链路判不出答案直接跳过，
  /// 补图/收纳新题全都被连累。
  ///
  /// 新口径：
  ///   · 冒号可有可无（`[:：]?`）；
  ///   · 「答案」后可以是字母（B）或正文；
  ///   · 结尾的「您选/已选/我选」等**作答标记**要剥掉，它不属于答案正文。
  static final _answerLine = RegExp(
    r'^\s*(?:正确答案|参考答案|答案)\s*[:：]?\s*(.+)$',
  );

  /// 答案行尾部的作答标记（「B 您选」「您选择 B」这类，不属于答案内容）。
  ///
  /// ⚠️ 2026-12-03：这个正则连改两版才对，两次都栽在"看起来能用"上：
  ///   · 第一版每段都写成可选 `(?:您|你|我)?(?:选择|已选|...)?`，
  ///     正则可以匹配**空串** ⇒ `replaceAll` 等于没动（真机真读出「B 您选」）；
  ///   · 第二版要求必须命中实词，但词表里只有「选择/已选/选了/作答」，
  ///     而真机是「您**选**」—— 单个"选"字不在表里 ⇒ 仍匹配失败。
  /// 现在把"选"补进词表，且长词排前面避免被短词截断。
  /// ⚠️ 2026-12-05：旧版整条正则只用 `$`（行尾）锚定，只能剥**尾部**的作答标记。
  /// 真机卷面是「答案 A 您选择 C」—— 作答标记在**中间**，字母 C 后面还有尾巴，
  /// 于是 `A 您选择 C` 原封不动成了 `correctText`，脏串一路流到下游。
  ///
  /// 修法：中间态的那一支把**作答字母本身也一起剥掉**（`\s*[A-Ha-h]\b`，
  /// 不再是 lookahead）。因为「您选择 C」整段都是作答信息，C 属于用户的选择，
  /// 绝不能留在答案段里 —— 留着就得靠下游「取首字母」猜，猜错就是事故。
  /// 剥干净后 `答案 A 您选择 C` → `答案 A`，答案段只剩 A，无需任何猜测。
  static final _choiceMarkerTail = RegExp(
    r'\s*[（(]?\s*(?:您|你|我)\s*(?:选择|已选择|已选|选了|选的|作答|选|答)\s*[:：]?\s*[A-Ha-h]\b\s*[）)]?'
    r'|\s*[（(]?\s*(?:已选择|已选|选了|作答)\s*[:：]?\s*[A-Ha-h]\b\s*[）)]?'
    r'|\s*[（(]?\s*(?:您|你|我)\s*(?:选择|已选择|已选|选了|选的|作答|选|答)\s*[:：]?\s*[）)]?\s*$'
    r'|\s*[（(]?\s*(?:已选择|已选|选了|作答)\s*[:：]?\s*[）)]?\s*$',
  );

  /// 「答案：20元以上200元以下 解析：…」拆出答案正文。
  static final _analysisSplit =
      RegExp(r'\s*(?:解析|说明|详解|技巧)\s*[:：]?\s*');

  /// 从整段捕获文本里读出作答与对错。
  ///
  /// [options] 是本次卷面选项正文（顺序 = A/B/C/D），用于把
  /// 「您选择 B」翻译成正文、以及把「答案：xxx」和选项做归一对比。
  static QuizAnswerReadback parse(
    String rawText, {
    List<String> options = const [],
  }) {
    if (rawText.trim().isEmpty) return const QuizAnswerReadback.unknown();

    // ---------- 1) 先取「答案：xxx」（正确答案） ----------
    var correctText = '';
    for (final line in rawText.split('\n')) {
      final m = _answerLine.firstMatch(line.trim());
      if (m != null) {
        var v = m.group(1)!.trim();
        // 去掉行尾的解析部分
        v = v.split(_analysisSplit).first.trim();
        // ⚠️ 2026-12-03：剥掉尾部作答标记。
        // 真机「答案 B 您选」直接捕获成「B 您选」，若不剥，
        // `_extractAnswerLetter` 的 `^([A-Ha-h])(?![A-Za-z])` 虽然仍能取到 B，
        // 但 `resolveAnswerText` 会拿到「B 您选」这种脏串，映射不干净。
        v = v.replaceAll(_choiceMarkerTail, '').trim();
        correctText = v;
        if (correctText.isNotEmpty) break;
      }
    }

    // ---------- 2) 取用户选了什么 ----------
    String? chosenLetter;
    var chosenText = '';
    // ⚠️ 2026-12-02：改用「全部匹配 + 逐个排除答案标签」。
    // 原来只取 firstMatch，一旦首个匹配是「答案：C」这种标签行，
    // 排除后就不再往下找，导致后面真正的「您选 D」被漏掉。
    for (final lm in _chosenLetter.allMatches(rawText)) {
      final letter = lm.group(1)!.toUpperCase();
      // 「答案：A」也会被 _chosenLetter 匹配（模式里含「选」）。
      // 只有当匹配点前后出现真实的"选择/作答"语义时才接受。
      final around = rawText.substring(
        (lm.start - 6).clamp(0, rawText.length),
        lm.end.clamp(0, rawText.length),
      );
      final looksLikeAnswerLabel = around.contains('正确答案') ||
          (around.contains('答案') && !RegExp(r'您|你|我的|已').hasMatch(around));
      if (looksLikeAnswerLabel) continue;
      chosenLetter = letter;
      final idx = letter.codeUnitAt(0) - 'A'.codeUnitAt(0);
      if (idx >= 0 && idx < options.length) {
        chosenText = options[idx].trim();
      }
      break;
    }
    if (chosenLetter == null) {
      final tm = _chosenText.firstMatch(rawText);
      if (tm != null && !tm.group(1)!.contains('答案')) {
        chosenText = tm.group(1)!.trim();
      }
    }

    // ---------- 3) 明确的对错字样（最直接） ----------
    // 先判「错误」再判「正确」：中文里「回答不正确」含「正确」子串，
    // 顺序反了会把答错判成答对。
    final hasWrong = _verdictWrong.hasMatch(rawText);
    final hasCorrect = _verdictCorrect.hasMatch(rawText);
    if (hasWrong) {
      return QuizAnswerReadback(
        verdict: QuizAnswerVerdict.wrong,
        chosenLetter: chosenLetter,
        chosenText: chosenText,
        correctText: correctText,
        evidence: 'answer-mark:wrong',
      );
    }
    if (hasCorrect && !hasWrong) {
      return QuizAnswerReadback(
        verdict: QuizAnswerVerdict.correct,
        chosenLetter: chosenLetter,
        chosenText: chosenText,
        correctText: correctText,
        evidence: 'answer-mark:correct',
      );
    }

    // ---------- 4) 比对「选了什么」与「正确答案」 ----------
    if (correctText.isNotEmpty) {
      // 4-预判. 歧义拦截（⚠️ 2026-12-05 新增）。
      //
      // 卷面判分行真实样貌是「答案 A 您选择 C」：这里同时含有 A 与 C 两个字母。
      // 单看 `_extractAnswerLetter` 取首个字母 ⇒ A（对的），但如果正则没剥干净
      // （旧版 `_choiceMarkerTail` 只锚 $，中间态漏剥），串里就同时留着两个字母，
      // 下游任何「取最后一个字母」的实现都会取到 C —— 那是用户选的，不是答案。
      // 判据很简单：**同一段答案文本里出现 ≥2 个互不相同的字母，就别猜。**
      // 无法判定对错时绝不写入题库（见项目长期约束）。
      final letters = _answerLettersIn(correctText);
      if (letters.length > 1) {
        return QuizAnswerReadback(
          verdict: QuizAnswerVerdict.unknown,
          chosenLetter: chosenLetter,
          chosenText: chosenText,
          correctText: correctText,
          evidence: 'ambiguous-letters:$letters',
        );
      }

      // 4a. 卷面答案是字母（「答案：B」）+ 我们有作答字母
      final ansLetter = _extractAnswerLetter(correctText);
      if (ansLetter != null && chosenLetter != null) {
        final same = ansLetter == chosenLetter;
        return QuizAnswerReadback(
          verdict: same ? QuizAnswerVerdict.correct : QuizAnswerVerdict.wrong,
          chosenLetter: chosenLetter,
          chosenText: chosenText,
          correctText: correctText,
          evidence: 'letter:$chosenLetter vs $ansLetter',
        );
      }
      // 4b. 文本比对
      if (chosenText.isNotEmpty) {
        final same = _sameOptionText(chosenText, correctText);
        return QuizAnswerReadback(
          verdict: same ? QuizAnswerVerdict.correct : QuizAnswerVerdict.wrong,
          chosenLetter: chosenLetter,
          chosenText: chosenText,
          correctText: correctText,
          evidence: 'text:$chosenText vs $correctText',
        );
      }
    }

    // ---------- 5) 判不出来就是判不出来 ----------
    return QuizAnswerReadback(
      verdict: QuizAnswerVerdict.unknown,
      chosenLetter: chosenLetter,
      chosenText: chosenText,
      correctText: correctText,
      evidence: 'no-verdict'
          '${chosenLetter == null ? '' : ' chosen=$chosenLetter'}'
          '${correctText.isEmpty ? '' : ' ans=$correctText'}',
    );
  }

  /// 「B」/「B. xxx」/「选B」里的字母。
  static String? _extractAnswerLetter(String s) {
    final m = RegExp(r'^\s*([A-Ha-h])(?![A-Za-z])').firstMatch(s);
    return m?.group(1)?.toUpperCase();
  }

  /// 抽出一段文本里出现的全部**不同**选项字母（大写、去重、保序）。
  ///
  /// 只认「独立的 A-H 字母」：前后都不能紧贴其他英文字母，避免把
  /// 「ABS」「Confidence」这种词里的字母误当选项。
  ///
  /// ⚠️ 前置判据必须用 `(?<![A-Za-z])` 而**不能**用 `\b`：中文与字母都属于
  /// `\w`，「答案B」里 B 前面没有单词边界，用 `\b` 会把这种卷面常见写法整段漏检。
  static String _answerLettersIn(String s) {
    final out = <String>[];
    for (final m
        in RegExp(r'(?<![A-Za-z])([A-Ha-h])(?![A-Za-z])').allMatches(s)) {
      final c = m.group(1)!.toUpperCase();
      if (!out.contains(c)) out.add(c);
    }
    return out.join();
  }

  /// 两个选项正文是否指同一个选项。
  ///
  /// 归一化口径与 `QuizBankTextNormalizer.normalizeOption` 保持一致的思路：
  /// 去空白、去标点、统一全半角符号；额外容忍「200-500元 / 200元以上500元以下」
  /// 这种区间写法的差异（题库与卷面常不同写法）。
  static bool _sameOptionText(String a, String b) {
    final na = _norm(a);
    final nb = _norm(b);
    if (na.isEmpty || nb.isEmpty) return false;
    if (na == nb) return true;
    if (na.contains(nb) || nb.contains(na)) return true;
    // 区间数值等价：「200-500」≡「200以上500以下」
    return _numericRange(na) != null &&
        _numericRange(na) == _numericRange(nb);
  }

  static String _norm(String s) => s
      .replaceAll(RegExp(r'\s+'), '')
      .replaceAll('，', '')
      .replaceAll(',', '')
      .replaceAll('。', '')
      .replaceAll('．', '.')
      .replaceAll('－', '-')
      .replaceAll('—', '-')
      .replaceAll('～', '-')
      .replaceAll('~', '-');

  /// 「200-500元」「200元以上500元以下」「20~200」→ (20, 200)
  static (num, num)? _numericRange(String s) {
    final m = RegExp(r'(\d+(?:\.\d+)?)\D{0,4}(\d+(?:\.\d+)?)').firstMatch(s);
    if (m == null) return null;
    final a = num.tryParse(m.group(1)!);
    final b = num.tryParse(m.group(2)!);
    if (a == null || b == null) return null;
    return (a < b ? a : b, a < b ? b : a);
  }
}

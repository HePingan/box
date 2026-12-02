import 'quiz_diag.dart';

/// 从 OCR 全文解析题干 / 选项 / 答案（适配驾考宝典等常见 UI）。
///
/// 支持题型（用户截图样式）：
/// 1. 单选 + 配图 + A/B/C/D 文字选项（如「违法行为」）
/// 2. 判断纯文字：A 正确 / B 错误
/// 3. 判断 + 配图
/// 4. 单选 + 多图选项：A 图1 / B 图4 …
class OcrQuizParseResult {
  const OcrQuizParseResult({
    this.question = '',
    this.options = const [],
    this.correctAnswer = '',
    this.analysis = '',
    this.rawText = '',
    this.questionType = 'single_choice',
    this.isNewRule = false,
  });

  final String question;
  final List<String> options;
  final String correctAnswer;
  final String analysis;
  final String rawText;

  /// single_choice | true_false
  final String questionType;

  /// 卷面带「新规题」标签：同题干新旧答案并存时据此消歧。
  final bool isNewRule;
}

class _QaSplit {
  const _QaSplit({required this.question, required this.options});
  final String question;
  final List<String> options;
}

class OcrQuizParser {
  OcrQuizParser._();

  /// 选项行：A. xxx / A、xxx / A 正确；排除 C1/B2 准驾车型代号
  static final _optLine = RegExp(
    r'^\s*([A-DＡ-Ｄ])(?!\d)(?:\s*[.、．:：)）]\s*|\s+)(.+?)\s*$',
  );

  static final _answerLine = RegExp(r'^\s*(答案|正确答案|参考答案)\s*[:：]?\s*(.+)$');

  static final _answerInline = RegExp(
    r'(?:答案|正确答案)\s*[:：]?\s*([A-DＡ-Ｄ正确错误对错]+)',
  );

  /// 进入解析/技巧区
  static final _analysisStart = RegExp(
    r'^\s*(解析|说明|详解|题目解析|本题技巧|本题口诀|技巧|试题详解|相关法规)',
  );

  static final _tfOnly = RegExp(r'^\s*(正确|错误|对|错)\s*$');
  static final _imageOpt = RegExp(r'^图\s*[1-4１２３４]$');

  static final _noiseExact = <String>{
    '答题',
    '背题',
    '视频',
    '设置',
    '读题',
    '收藏',
    '速记',
    '点我讲题',
    '有问题',
    '单选',
    '判断',
    '多选',
    'new',
    'NEW',
    '驾考宝典',
    '查看完整技巧',
    '查看完整技巧>',
    '查看完整技巧>>',
    // 计时练习模式顶部导航栏的纯标签（无数字时单独成行）。
    '倒计时',
    '剩余时间',
    '答题时长',
    '用时',
    // ⚠️ 2026-11-30 补：真机单行 OCR 里题干和选项挤成一句时，
    // 尾部会带上「您选择…」这类交互提示。它不在噪声表里就会被当成
    // 第 5 个选项吞进去（真机实测 options 里多出一条「您选择」），
    // 于是 oScore 被这个假选项拉低，明明命中的题也判不够格。
    '您选择',
    '请选择',
    '我的选择',
    '已选择',
  };

  /// 导航栏时间噪点：「倒计时40:10」「剩余时间 01:23」「用时 1:23:45」。
  ///
  /// 真实现象（2026-09-12 用户截图）：题库 App 顶部导航栏的「倒计时39:50」
  /// 被 OCR 一起抓取，混进悬浮窗「题目」框首行。间歇性出现——只在计时练习
  /// 模式下才显示该行。
  ///
  /// 设计取舍（为什么带前缀而不是裸 `^\d{1,3}:\d{2}$`）：
  /// 裸时间正则会误伤题干正文里的时间（如「记分周期12:00」类表述），
  /// 故必须要求「倒计时/剩余时间/用时/答题时长」等导航栏前缀词才判定为噪点。
  /// 宁可漏掉无前缀的孤立时间行，也不能删掉题干里的真实内容。
  static final _noiseTimeWithLabel = RegExp(
    r'^\s*(倒计时|剩余时间|答题时长|用时)\s*[:：]?\s*\d{1,3}(?::\d{2}){1,2}\s*$',
  );

  /// 顶部导航栏整行：「← 倒计时33:43 设置」这类「返回箭头 + 倒计时 + 右侧图标名」。
  ///
  /// 与 [_noiseTimeWithLabel] 的区别：那是「该行只有倒计时」，这是「倒计时
  /// 夹在导航栏其他 chrome 词中间」。两个正则都要求出现倒计时前缀词，因此
  /// 同样不会误伤正文里的时间。
  static final _noiseTimeInline = RegExp(
    r'^[\s←→<>＜＞\-—–]*(倒计时|剩余时间|答题时长|用时)\s*[:：]?\s*'
    r'\d{1,3}(?::\d{2}){1,2}\s*[\s|｜•·]*(设置|答题|背题|读题|收藏|速记|分享|客服|反馈|更多)?\s*[←→<>＜＞\-—–\s]*$',
  );

  /// 状态栏「裸时间」：`18:41` / `9:05` / `18:41 5G`。
  ///
  /// ⚠️ 2026-12-02 「答错自动学习」改用整屏采集后引入的噪声。
  /// 整屏会读到 top 状态栏，其中 `18:41` 在题干之前，被当成题干片段：
  ///   题干 = "41\n这个标志是何含义？"  ← 实际现场
  /// 入库后这道题的题干就永久带了个 "41"，检索再也对不上。
  ///
  /// 只匹配**整行就是时间**（可带网络/电量尾巴），且**必须带两位分钟**：
  ///   · 不误伤题干里的时间（「18:41发生事故」这类题干不属于整行匹配）
  ///   · 不误伤「2:1」这种比例（分钟必须两位）
  static final _noiseStatusBarTime = RegExp(
    r'^\s*\d{1,2}\s*[:：]\s*\d{2}\s*'
    r'(?:(?:\d+(?:\.\d+)?\s*[KMG]B/s)|5G|4G|3G|WIFI|WiFi|[\d]{1,3}%|🔋|📶)*\s*$',
  );

  static final _noiseContains = <RegExp>[
    RegExp(r'适用于\d+道题'),
    RegExp(r'^\d+/\d+$'),
    RegExp(r'^\d{3,5}$'),
    RegExp(r'KB/s|5G|4G'),
    RegExp(r'查看完整'),
    RegExp(r'点我讲'),
    RegExp(r'有问题'),
    RegExp(r'^[-—–\s]+$'),
    // 答题页/首页进度条文案：「做题进度 41/100题 继续答题」。
    // 真机 1.18.10 (233) 报告：这行曾被当成题干检索（fp=做题进度41/100题继续答题）。
    // 必须**锚定**「做题进度」+数字/题，避免误杀含「进度」「答题」的真题干。
    RegExp(r'^做题进度\s*\d+\s*/\s*\d+\s*题'),
    RegExp(r'^做题进度\s*\d+\s*/\s*\d+\s*题?\s*继续答题$'),
    RegExp(r'^继续答题$'),
  ];

  static OcrQuizParseResult parse(String raw) {
    final text = raw.replaceAll('\r\n', '\n').trim();
    if (text.isEmpty) {
      return OcrQuizParseResult(rawText: raw);
    }

    final normalized = text
        // OCR/无障碍常把「·」当逻辑项分隔符（分隔题干与选项、选项之间）；先切成行。
        .replaceAll(RegExp(r'[·•・]'), '\n')
        .replaceAllMapped(
          // 无障碍树有时把选项字母和正文拆成相邻节点：A\n选项 → A. 选项。
          RegExp(
            r'^\s*([A-DＡ-Ｄ])\s*\n\s*(?!答案|正确答案)([^\n]+)$',
            multiLine: true,
          ),
          (m) => '${m.group(1)}. ${m.group(2)}',
        )
        .replaceAllMapped(
          RegExp(r'(答案|正确答案)\s*([A-DＡ-Ｄ])\b'),
          (m) => '${m.group(1)}：${m.group(2)}',
        )
        .replaceAllMapped(
          RegExp(r'([A-DＡ-Ｄ])(?!\d)\s*(正确|错误)(?=\s*[B-DＢ-Ｄ]|$)'),
          (m) => '${m.group(1)}. ${m.group(2)}',
        );

    final lines = normalized
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .where((e) => !_isNoiseLine(e))
        .toList();

    final options = <String>[];
    final questionParts = <String>[];
    String answer = '';
    String analysis = '';
    var inAnalysis = false;
    var sawOption = false;

    for (final line in lines) {
      // 答案
      final ans = _answerLine.firstMatch(line);
      if (ans != null) {
        final answerAndAnalysis = ans.group(2)!.trim();
        // OCR 常把「答案：C 解析：……」合并为同一行；先截答案，再保留解析。
        final split = answerAndAnalysis.split(
          RegExp(r'\s*(?:解析|说明|详解|技巧)\s*[:：]?\s*'),
        );
        answer = split.first.trim();
        if (split.length > 1) {
          analysis = split.skip(1).join(' ').trim();
        }
        // 答案出现后，后续默认进解析区（驾考 UI：答案栏下面是技巧）
        inAnalysis = true;
        continue;
      }
      final ansInline = _answerInline.firstMatch(line);
      if (ansInline != null && answer.isEmpty) {
        answer = ansInline.group(1)!.trim();
        inAnalysis = true;
        continue;
      }

      // 解析 / 技巧区
      if (_analysisStart.hasMatch(line)) {
        inAnalysis = true;
        final body = line
            .replaceFirst(_analysisStart, '')
            .replaceFirst(RegExp(r'^[:：\s]+'), '')
            .trim();
        if (body.isNotEmpty && analysis.length < 400) {
          analysis = analysis.isEmpty ? body : '$analysis\n$body';
        }
        continue;
      }
      if (inAnalysis) {
        if (analysis.length < 400 && !_isNoiseLine(line)) {
          analysis = analysis.isEmpty ? line : '$analysis\n$line';
        }
        continue;
      }

      // 同行多选项
      final multi = _splitInlineOptions(line);
      if (multi.length >= 2) {
        options.addAll(multi);
        sawOption = true;
        continue;
      }

      final opt = _optLine.firstMatch(line);
      if (opt != null) {
        final body = _cleanOptionBody(opt.group(2)!);
        if (body.isNotEmpty) {
          options.add(body);
          sawOption = true;
        }
        continue;
      }

      if (_tfOnly.hasMatch(line)) {
        if (!options.contains(line.trim())) options.add(line.trim());
        sawOption = true;
        continue;
      }

      final imgLine = line.replaceAll(' ', '');
      if (_imageOpt.hasMatch(imgLine)) {
        if (!options.contains(imgLine)) options.add(imgLine);
        sawOption = true;
        continue;
      }

      if (sawOption && answer.isEmpty && RegExp(r'^[A-DＡ-Ｄ]$').hasMatch(line)) {
        answer = line;
        inAnalysis = true;
        continue;
      }

      // 题干：仅选项出现前收集。
      // 用 isAnalysisChrome（含解析页区块标记）而非旧的 _looksLikeChrome：
      // 后者漏掉「视频讲解/相关问题」等，导致解析页帧会被解析成假题干。
      if (!sawOption && !isAnalysisChrome(line)) {
        questionParts.add(line);
      }
    }

    var question = _cleanQuestion(questionParts.join('\n').trim());

    // 驾考无字母选项兜底（如「违规行为/违章行为/违法行为/犯罪行为」）
    if (options.isEmpty) {
      final split = _splitQa(lines);
      if (split != null) {
        question = split.question;
        options.addAll(split.options);
      }
    }

    final isTrueFalse = _detectTrueFalse(question, options, normalized);
    var finalOptions = options;
    if (isTrueFalse) {
      finalOptions = _normalizeTrueFalseOptions(options);
    } else if (finalOptions.isEmpty) {
      if (normalized.contains('图1') ||
          normalized.contains('图 1') ||
          RegExp(r'以下哪种|下列哪|哪一种|哪幅').hasMatch(question)) {
        finalOptions = ['图1', '图2', '图3', '图4'];
      }
    }
    finalOptions = _uniqueKeepOrder(finalOptions);

    final mapped = _mapAnswerToOption(answer, finalOptions, isTrueFalse);

    // 识别阶段现场：报障时最常问「字到底认对没有」。
    // 记原始行数/去噪后行数，是为了区分两种失败：
    //   行数正常但题干空 → 正则没吃到（解析器问题）
    //   行数异常少       → 读屏/OCR 本身没拿到字（采集问题）
    QuizDiag.log(
      QuizDiagStage.parse,
      'parsed',
      fields: {
        'rawLines': text.split('\n').length,
        'lines': lines.length,
        'type': isTrueFalse ? 'true_false' : 'single_choice',
        'qLen': question.length,
        'opts': finalOptions.length,
        'answer': mapped.isEmpty ? '(空)' : mapped,
        'sawOpt': sawOption,
        'q': '"${QuizDiag.snip(question)}"',
      },
      level: (question.isEmpty || finalOptions.isEmpty)
          ? LogLevel.warn
          : LogLevel.info,
    );
    if (question.isEmpty) {
      QuizDiag.warn(
        QuizDiagStage.parse,
        '题干为空：题库必然查不到，属解析器/采集问题',
        fields: {'text': '"${QuizDiag.snip(text)}"'},
      );
    }

    return OcrQuizParseResult(
      question: question,
      options: finalOptions,
      correctAnswer: mapped,
      analysis: analysis.trim(),
      rawText: text,
      questionType: isTrueFalse ? 'true_false' : 'single_choice',
      isNewRule: text.contains('新规题'),
    );
  }

  static bool _isNoiseLine(String line) {
    final t = line.trim();
    if (t.isEmpty) return true;
    if (_noiseExact.contains(t)) return true;
    if (_noiseExact.contains(t.toLowerCase())) return true;
    for (final re in _noiseContains) {
      if (re.hasMatch(t)) return true;
    }
    // 导航栏时间噪点：「倒计时40:10」等（带前缀词，避免误伤题干里的时间）。
    if (_noiseTimeWithLabel.hasMatch(t)) return true;
    if (_noiseTimeInline.hasMatch(t)) return true;
    // ⚠️ 2026-12-02 整屏采集引入的状态栏噪点：裸时间「18:41」「18:41 5G」
    // 不拦会让题干变成 "41\n这个标志是何含义？"，入库后永久污染题干。
    if (_noiseStatusBarTime.hasMatch(t)) return true;
    if (RegExp(r'收藏').hasMatch(t) && t.length < 12) return true;
    return false;
  }

  /// 解析/技巧页的区块标记（题意外的页面结构文字）。
  ///
  /// 真机 1.18.9 (232) 日志（2026-09-12T21:19:20~21:19:28）暴露：
  /// 用户答完题后 App 跳到解析页，采集抓到该帧 → 解析器正确判出题干为空，
  /// 但**上游兜底逻辑**（`quiz_plugin_entry._questionFingerprint`）为拿到
  /// 非空搜索键，取「第一个非选项行」→ 拿到 `本题技巧`
  /// → `fp=本题技巧` 拿去做全量检索，必然不中且污染节流状态。
  ///
  /// 这里把「哪些行属于解析页结构」收敛成**单一事实源**，供兜底逻辑复用，
  /// 避免各处再自发一套关键词表（历史缺陷：同类清单散落多处）。
  static final _analysisChrome = RegExp(
    r'(本题技巧|本题口诀|试题详解|题目解析|答案解析|视频讲解|相关问题|'
    r'相关法规|答题技巧|记忆技巧|答案解析|查看解析|技巧解析)',
  );

  /// 题型标签行（题目上方的小标签）。
  ///
  /// ⚠️ 2026-12-02 整屏采集引入：真机屏幕题目上方有「单选 / 新规题」小标签，
  /// 被 `!sawOption && !isAnalysisChrome(line)` 收进题干，结果：
  ///   题干 = "新规题\n这个标志是何含义？"
  /// 入库后题干多一行标签，永远无法命中已有题，还会不断堆积脏记录。
  ///
  /// 只匹配**整行**是标签，题干里出现「新规」二字不受影响。
  static final _typeTagLine = RegExp(
    r'^\s*(单选|多选|判断|判断对错|新规题|新规|旧规题|旧规|'
    r'常错题|易错题|难题|重点题|VIP|精选题|模拟题|章节练习)\s*$',
  );

  /// 该行是否为「解析页结构文字」而非题目正文。
  /// 供兜底搜索键构造使用：若整帧只剩这类文字，说明屏幕上没有题干，
  /// 应放弃本次检索，**绝不能**拿它当题干去搜。
  ///
  /// 注意：这里只判**结构性**标记（噪声行 / 整行就是区块标题 / 行首是解析区块标记）。
  /// **不得**用裸子串 `contains('技巧')` 之类的判定 —— 真机 1.18.10 (233) 回归证明
  /// 那会误杀「正确使用灯光的技巧是什么？」这类**正常题干**（题干里含「技巧」二字）。
  static bool isAnalysisChrome(String line) {
    final t = line.trim();
    if (t.isEmpty) return true;
    if (_isNoiseLine(t)) return true;
    // 题型标签整行（「单选」「新规题」）不是题干 —— 整屏采集才看得到
    if (_typeTagLine.hasMatch(t)) return true;
    // 整行只是区块标题（如「视频讲解」「相关问题」「收藏」）
    if (_analysisChrome.hasMatch(t) &&
        _analysisChrome.firstMatch(t)!.group(0)!.length >= t.replaceAll(RegExp(r'[\s\W]'), '').length) {
      return true;
    }
    // 行首是解析区块起始标记（如「- 试题详解」「本题技巧」「解析：」）
    if (_analysisStart.hasMatch(t)) return true;
    return false;
  }

  /// 整帧是否「没有任何可用题干候选」。
  ///
  /// 返回 true 时调用方应放弃检索（宁可不搜，也不要发假题干）。
  ///
  /// 关键语义（真机 1.18.10 (233) 报告修正）：**解析区块一旦开始，其后所有内容
  /// 都是解析正文**，不可能是题干。仅逐行判断关键词是不够的 —— 解析正文本身
  /// （如「红三角是危险报警闪光灯，人为.」）不含任何关键词，会被误判成候选。
  static bool hasNoQuestionCandidate(String raw) {
    final parsed = parse(raw);
    if (parsed.question.trim().isNotEmpty) return false;
    var inAnalysis = false;
    for (final line in raw.split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      // 解析区块开始 → 其后全部是解析正文（含分析结论），不再有题干候选
      if (_analysisStart.hasMatch(t) || _analysisChrome.hasMatch(t)) {
        inAnalysis = true;
        continue;
      }
      if (inAnalysis) continue;
      if (isAnalysisChrome(t)) continue;
      if (RegExp(r'^[A-HＡ-Ｈ][.、．:：)]').hasMatch(t)) continue;
      return false; // 解析区之前存在非结构行 → 仍有题干候选
    }
    return true;
  }

  /// 从原始整帧里取「第一个解析区之前、且不是结构行/选项行」的行，
  /// 作为兜底题干候选。解析区一旦开始，其后内容一律不取。
  ///
  /// 单一事实源：把「解析区边界」语义集中在这里，避免调用方各自实现一套
  /// （历史缺陷：同类清单散落多处；1.18.10 (233) 就是因为兜底没复用该边界
  /// 而把解析正文「红三角是危险报警闪光灯，人为.」当成题干去搜）。
  static String firstQuestionCandidateLine(String raw) {
    var inAnalysis = false;
    for (final line in raw.split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      if (_analysisStart.hasMatch(t) || _analysisChrome.hasMatch(t)) {
        inAnalysis = true;
        continue;
      }
      if (inAnalysis) continue;
      if (isAnalysisChrome(t)) continue;
      if (RegExp(r'^[A-HＡ-Ｈ][.、．:：)]').hasMatch(t)) continue;
      return t;
    }
    return '';
  }

  static String _cleanOptionBody(String body) {
    var b = body.trim();
    b = b.replaceAll(RegExp(r'答案\s*[A-DＡ-Ｄ].*$'), '').trim();
    b = b.replaceFirst(RegExp(r'^[A-DＡ-Ｄ](?!\d)\s*[.、．:：)）\s]+'), '');
    return b.trim();
  }

  static String _cleanQuestion(String q) {
    var question = q;
    // ⚠️ 2026-12-02 既有缺陷：剥题目编号时把时间也剥了。
    //
    // 原规则 `^\s*\d+\s*[.、．:：]\s*` 对 `18:41发生交通事故…` 会把 `18:`
    // 当题号吃掉，留下 `41发生交通事故…` —— 题干头两个字永久丢失。
    // 这类题干入库后与正确题干对不上，永远命中不了，还会堆积脏记录。
    //
    // 收紧：编号只认 **1~3 位数字 + 明确的点/顿号/右括号**，
    // 且后面不能紧跟数字（`18:41` 的 `41` 是数字 → 不是编号）。
    // 冒号只在「后面不是数字」时才算编号（`1：题干` 常见，`18:41` 不是）。
    question = question.replaceFirst(
      RegExp(r'^\s*\d{1,3}\s*[.、．)）]\s*'),
      '',
    );
    question = question.replaceFirst(
      RegExp(r'^\s*\d{1,3}\s*[:：]\s*(?=\D)'),
      '',
    );
    question = question.replaceFirst(RegExp(r'^(单选|判断|多选)\s*'), '');
    question = question.replaceAll(RegExp(r'读题'), '');
    question = question.replaceAll('驾考宝典', '');
    // 去噪点符号（OCR 误识的 · × 等装饰符）
    question = question.replaceAll(RegExp(r'[·•×xX＊*]+'), '').trim();
    question = question
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && !_isNoiseLine(e))
        .join('\n')
        .trim();
    return question;
  }

  static bool _detectTrueFalse(
    String question,
    List<String> options,
    String fullText,
  ) {
    if (options.length == 2) {
      final a = options[0];
      final b = options[1];
      bool tf(String s) =>
          s.contains('正确') || s == '对' || s.contains('错误') || s == '错';
      if (tf(a) && tf(b)) return true;
    }
    if (fullText.contains('判断') && options.length <= 2) {
      if (options.isEmpty) return true;
      if (options.every(
        (o) => o.contains('正确') || o.contains('错误') || o == '对' || o == '错',
      )) {
        return true;
      }
    }
    // ⚠️ 2026-11-29 真机事故：选项没解析出来时，整类判断题被误判成单选题。
    //
    // 现场日志（17:46:37 起连续 10 次）：
    //   PARSE parsed rawLines=3 lines=3 type=single_choice qLen=35 opts=0
    //         sawOpt=false q="夜间在道路上会车时，应在距离 对向来车150米内将远光灯改为近光 灯。"
    // 屏幕明明是判断题（A 正确 / B 错误），但这一帧 OCR 没读到选项，
    // `options.isEmpty` 且 fullText 里也**没有**「判断」二字 ——
    // 因为「判断」被 `_noiseExact` 当噪音行丢掉了，解析器看不到题型标签。
    //
    // 后果：题干被当单选题去匹配，选项集为空 → 选项分 0 →
    // 频繁「未命中」+ 反复重试，用户看到悬浮窗一直空着。
    //
    // 补救判据：题干以句号结尾、且没有任何选项 —— 驾考里这种形态
    // 绝大多数是判断题（选择题干多以「？」或「（ ）」结尾）。
    // 只在**完全没读到一个选项**时生效，不会影响正常单选题。
    if (options.isEmpty) {
      final stem = question.trim();
      final endsWithPeriod = stem.endsWith('。') || stem.endsWith('.');
      final looksChoice = RegExp(r'[？?]|（\s*）|\(\s*\)|以下哪种|下列哪|哪一种|哪幅')
          .hasMatch(stem);
      if (endsWithPeriod && !looksChoice) return true;
    }
    return false;
  }

  static List<String> _normalizeTrueFalseOptions(List<String> options) {
    return const ['正确', '错误'];
  }

  static List<String> _uniqueKeepOrder(List<String> list) {
    final seen = <String>{};
    final out = <String>[];
    for (final e in list) {
      final k = e.trim();
      if (k.isEmpty || seen.contains(k)) continue;
      seen.add(k);
      out.add(k);
    }
    return out;
  }

  static List<String> _splitInlineOptions(String line) {
    final matches = RegExp(
      r'([A-DＡ-Ｄ])(?!\d)\s*[.、．:：)）\s]\s*([^A-DＡ-Ｄ]+?)(?=(?:\s*[A-DＡ-Ｄ](?!\d)\s*[.、．:：)）\s])|$)',
    ).allMatches(line);
    if (matches.length < 2) return const [];
    return matches
        .map((m) => _cleanOptionBody(m.group(2)!))
        .where((e) => e.isNotEmpty)
        .toList();
  }

  /// 无字母选项的单行长度上限。
  ///
  /// 驾考法规题的选项经常是完整长句，例如
  /// 「连续驾驶中型以上载客汽车、危险物品运输车超过4小时未停车休息的」（31 字）。
  /// 上限过低会在遇到长选项时提前 break，导致整组选项判死后退回题干。
  static const int _maxBareOptionChars = 60;

  /// 单行「题干 + 多个选项」切分（无障碍节点常把整题并成一行）。
  ///
  /// 形态（真机）：`题干？（空格）选项1 选项2 选项3 选项4 您选择…`
  ///
  /// 策略：找到题干结束位置（问号/填空标记），其后按空格切成若干段，
  /// 至少 2 段、每段不超过 [_maxBareOptionChars] 才认。宁可返回 null
  /// 也不能把题干本身切碎 —— 切错了会把题目找错，比找不到更糟。
  static _QaSplit? _splitSingleLineQa(String line) {
    final text = line.trim();
    if (text.isEmpty) return null;

    // 题干结束点：优先问号；其次填空标记 ___/（）之后
    var cut = -1;
    for (final ch in ['？', '?']) {
      final i = text.indexOf(ch);
      if (i > 0 && (cut < 0 || i < cut)) cut = i;
    }
    if (cut < 0) {
      // 填空式：「……在___上安装防滑链等安全措施？」
      // 没有问号时退到「____」后的第一个空格
      final blank = RegExp(r'_{2,}').firstMatch(text);
      if (blank != null) {
        final sp = text.indexOf(' ', blank.end);
        if (sp > 0) cut = sp - 1;
      }
    }
    if (cut < 0 || cut >= text.length - 1) return null;

    final head = text.substring(0, cut + 1).trim();
    final rest = text.substring(cut + 1).trim();
    if (head.isEmpty || rest.isEmpty) return null;
    // 题干必须够像一句话，避免把「A 正确 B 错误」这种误判成题干
    if (head.length < 8) return null;

    final parts = rest
        .split(RegExp(r'\s+'))
        .map((e) => _cleanOptionNoise(e.trim()))
        .where((e) => e.isNotEmpty)
        .toList();
    // 去掉尾部噪声（「您选择…」「本题答案」等）
    while (parts.isNotEmpty && _isNoiseLine(parts.last)) {
      parts.removeLast();
    }
    if (parts.length < 2 || parts.length > 6) return null;
    // 每段都得像选项：不过长、不含冒号、不是字母前缀形态
    for (final p in parts) {
      if (p.length > _maxBareOptionChars ||
          p.contains('：') ||
          p.contains(':') ||
          RegExp(r'^[A-DＡ-Ｄ][.、．:：]').hasMatch(p) ||
          RegExp(r'答案|解析|技巧').hasMatch(p)) {
        return null;
      }
    }
    return _QaSplit(question: _cleanQuestion(head), options: parts);
  }

  /// 识别「题干 + 紧接着 2~5 个无字母前缀的选项」结构。
  /// 典型：驾考宝典「xx 属于什么行为?」后接「违规行为/违章行为/违法行为/犯罪行为」。
  /// 返回 null 表示未命中。
  static _QaSplit? _splitQa(List<String> lines) {
    // ⚠️ 2026-11-30 修复：单行全挤形态（`length == 1`）以前直接被下面
    // `if (lines.length < 3) return null;` 拒绝，选项全丢。
    //
    // 真机证据（1.21.72+429，12:25:43/46）：
    //   PARSE rawLines=8 lines=8 type=single_choice qLen=103 opts=0 sawOpt=false
    //     q="机动车在山区冰雪覆盖的道路上行驶，应当采取在___上安装防滑链等安全措施？
    //        被动轮 驱动轮 驱动轮和被动轮 备胎 您选择…"
    //   PARSE ... qLen=98 opts=0 sawOpt=false
    //     q="临时入境的机动车驾驶人在一个记分周期内记分满12分的，会受到什么处罚？
    //        扣留机动车 注销临时机动车驾驶许可 吊销机动车驾…"
    //
    // 无障碍节点常把整道题的可见文本并成一行返回（题干 + 选项之间只有空格），
    // 这时 `lines` 只有 1 条，`_splitQa` 直接 return null，随后
    // `_splitInlineOptions`（只认 A./B. 前缀）也匹配不到 → opts=0。
    // 搜索引擎拿不到选项，oScore 恒为 0，最终「不出题」。
    if (lines.length == 1) {
      final single = _splitSingleLineQa(lines.first);
      if (single != null) return single;
    }
    if (lines.length < 3) return null;
    // 找第一行程式：含问号/选择题尾词，且后面有 ≥2 短选项
    for (var i = 0; i < lines.length - 1; i++) {
      final head = lines[i];
      final isQuestionLike =
          head.contains('?') ||
          head.contains('？') ||
          // 填空式题干：OCR 常丢问号，「（）」是强题干信号。
          head.contains('（）') ||
          head.contains('()') ||
          RegExp(
            r'(属于|是什么|哪些|哪种|哪个|如何|为什么|错误的是|正确的是|以下|表示|含义|行为是|的是)',
          ).hasMatch(head);
      if (!isQuestionLike) continue;
      final opts = <String>[];
      for (var j = i + 1; j < lines.length && opts.length < 6; j++) {
        final t = lines[j].trim();
        // 选项：不过长、无冒号、非噪声
        if (t.isEmpty ||
            t.length > _maxBareOptionChars ||
            t.contains('：') ||
            t.contains(':') ||
            _isNoiseLine(t) ||
            RegExp(r'^[A-DＡ-Ｄ][.、．:：]').hasMatch(t) ||
            RegExp(r'答案|解析|技巧').hasMatch(t)) {
          break;
        }
        opts.add(_cleanOptionNoise(t));
      }
      // OCR 常把同屏并排的选项黏进一行（如「未立即排除故障未将车停到路边」）；
      // 若多数选项共享首字，按首字二次切分。
      //
      // 切分是启发式的，可能把正常选项（如「驾驶与准驾车型不符的…」）切碎，
      // 所以切分结果不合法时必须退回未切分的原始选项，
      // 不能让一次失败的切分把整组选项判死、全部退回题干。
      final expanded = _splitGluedSiblings(opts);
      if (expanded.length >= 2 && expanded.length <= 5) {
        return _QaSplit(question: _cleanQuestion(head), options: expanded);
      }
      if (opts.length >= 2 && opts.length <= 5) {
        return _QaSplit(question: _cleanQuestion(head), options: opts);
      }
    }
    return null;
  }

  /// 圈码/序号标记：①-⑳、㈠-㈩、带点数字等。
  ///
  /// 排序题的选项本身就是这些标记的序列（如「②①③④」），
  /// 它们在选项内部反复出现是正常内容，不能当成黏连边界。
  static bool _isEnumMarker(String ch) {
    if (ch.isEmpty) return false;
    final code = ch.codeUnitAt(0);
    // ①-⑳ (U+2460-U+2473)、⑴-⒇ (U+2474-U+2487)、⒈-⒛ (U+2488-U+249B)
    if (code >= 0x2460 && code <= 0x249B) return true;
    // ㈠-㈩ (U+3220-U+3229)
    if (code >= 0x3220 && code <= 0x3229) return true;
    // ㊀-㊉ (U+3280-U+3289)
    if (code >= 0x3280 && code <= 0x3289) return true;
    return false;
  }

  /// 兄弟选项共享首字时，拆开被 OCR 黏连的选项。
  /// 例：首字均为「未」→「未立即排除故障未将车停到路边」拆成两项。
  /// 仅在 ≥2 个选项共享同一首字时启用，避免误切普通文本。
  static List<String> _splitGluedSiblings(List<String> opts) {
    if (opts.length < 2) return opts;
    // 黏连的表现一定是「选项条数偏少」——两条被挤进同一行，才会少一条。
    // 已经收到 4 条（驾考单选的标准条数）时不可能还有黏连，
    // 此时切分只会误伤正文里复用了共享首字的选项，例如
    // 「代替实际机动车驾驶人接受…」被内部的「驾」劈成两段。
    if (opts.length >= 4) return opts;

    // 统计首字频次，取出现 ≥2 次的首字作为切分标记。
    // 序号/圈码字符除外：它们是选项内部的排序标记，不是黏连边界。
    final firstCharCount = <String, int>{};
    for (final o in opts) {
      if (o.isEmpty) continue;
      final c = o.substring(0, 1);
      if (_isEnumMarker(c)) continue;
      firstCharCount[c] = (firstCharCount[c] ?? 0) + 1;
    }
    final delim = firstCharCount.entries
        .where((e) => e.value >= 2)
        .fold<MapEntry<String, int>?>(
          null,
          (best, e) => best == null || e.value > best.value ? e : best,
        )
        ?.key;
    if (delim == null) return opts;
    final out = <String>[];
    for (final o in opts) {
      // 只切「以 delim 开头且内部又出现 delim」的行。
      //
      // 兄弟选项共享首字才会被选成 delim，所以真正被 OCR 黏起来的行
      // 形如「未…未…」——开头和内部都是 delim。
      // 反之，若某条选项只是正文里复用了这个字（如「代替实际机动车驾驶人接受…」
      // 内部含「驾」，但首字是「代」），它就不是黏连行，切开会把选项劈成两半。
      if (o.length > 1 && o.startsWith(delim) && o.substring(1).contains(delim)) {
        // 在内部出现的 delim 处切分，保留 delim 作为后段首字。
        var buf = o.substring(0, 1);
        for (var k = 1; k < o.length; k++) {
          final ch = o[k];
          if (ch == delim) {
            if (buf.isNotEmpty) out.add(buf);
            buf = ch;
          } else {
            buf += ch;
          }
        }
        if (buf.isNotEmpty) out.add(buf);
      } else {
        out.add(o);
      }
    }
    return out;
  }

  /// 清洗单条选项文本的噪点（· × 等装饰符、首尾标点）。
  static String _cleanOptionNoise(String raw) {
    var t = raw.trim();
    t = t.replaceAll(RegExp(r'[·•×xX＊*]+'), '').trim();
    t = t.replaceFirst(RegExp(r'^[.、．:：)）\s]+'), '');
    t = t.replaceFirst(RegExp(r'[.、．:：)）\s]+$'), '');
    return t.trim();
  }

  static String _mapAnswerToOption(
    String answer,
    List<String> options,
    bool isTrueFalse,
  ) {
    var a = answer.trim();
    if (a.isEmpty) return '';
    a = a.replaceFirst(RegExp(r'^(答案|正确答案)\s*[:：]?\s*'), '');
    if (options.contains(a)) return a;

    final letter = RegExp(r'[A-DＡ-Ｄ]').firstMatch(a)?.group(0);
    if (letter != null) {
      final key = letter
          .replaceAll('Ａ', 'A')
          .replaceAll('Ｂ', 'B')
          .replaceAll('Ｃ', 'C')
          .replaceAll('Ｄ', 'D');
      final idx = {'A': 0, 'B': 1, 'C': 2, 'D': 3}[key];
      if (idx != null && idx < options.length) return options[idx];
    }

    final img = RegExp(r'图\s*([1-4])').firstMatch(a);
    if (img != null) {
      final label = '图${img.group(1)}';
      if (options.contains(label)) return label;
      final hit = options.where((o) => o.contains(label)).toList();
      if (hit.isNotEmpty) return hit.first;
    }

    if (a.contains('错误') || a == '错' || a == 'B' || a == 'Ｂ') {
      final hit = options.where((o) => o.contains('错误') || o == '错').toList();
      if (hit.isNotEmpty) return hit.first;
      if (isTrueFalse) return '错误';
    }
    if (a.contains('正确') || a == '对' || a == 'A' || a == 'Ａ') {
      final hit = options.where((o) => o.contains('正确') || o == '对').toList();
      if (hit.isNotEmpty) return hit.first;
      if (isTrueFalse) return '正确';
    }

    for (final o in options) {
      if (o.contains(a) || a.contains(o)) return o;
    }
    return a;
  }
}

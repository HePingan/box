import '../domain/quiz_vision_timeouts.dart';
import '../domain/quiz_vision_usage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../../utils/app_logger.dart';
import '../domain/quiz_config.dart';
import '../domain/quiz_bank.dart';
import '../domain/quiz_bank_quality.dart';
import '../domain/quiz_text_metrics.dart';
import '../domain/ocr_quiz_parser.dart';
import '../domain/quiz_answer_aligner.dart';
import '../domain/quiz_diag.dart';
import '../domain/quiz_vision_endpoint.dart';
import '../domain/quiz_match_scoring.dart';
import '../domain/quiz_proc_throttle.dart';
import '../utils/ai_process_bridge.dart';

class QuizResult {
  const QuizResult({
    required this.question,
    this.answers = const [],
    this.error,
    this.elapsedMs = 0,
    this.source = '',
    this.imageUrl,
    this.stemExplosion = false,
    this.stemExplosionCount = 0,
    this.refused = false,
    this.refusedAnswers = const [],
  });

  final String question;
  final List<QuizAnswer> answers;
  final String? error;
  final int elapsedMs;
  final String source;
  final String? imageUrl;

  /// 同题干候选爆炸（题干无区分度、疑似标志图题）。
  ///
  /// 真机证据：题库中「这个标志是何含义？」独占 243 条、220 种互斥答案，
  /// 题干 qScore 全员满分导致题干维度失效，选项又对不上（标志题答案只在图里），
  /// 此时返回任意候选都是在误导用户。上层据此显示「请对照题图作答」，
  /// 而不是端出「陡坡路段」这类随机候选。
  final bool stemExplosion;
  final int stemExplosionCount;

  /// **题库里有这题，但主动拒绝作答**（与「题库没有这题」是两件事）。
  ///
  /// 2026-11-29 真机日志暴露的口径错误：护栏拒绝时上层仍打印
  /// 「无结果：引擎未命中」，用户以为题库缺题，跑去补一批本来就存在的题。
  ///
  /// 拒绝有两种来源：并列互斥答案（2~3 条）、候选爆炸（几十上百条）。
  /// 两者都置 [refused]=true，靠 [stemExplosionCount] 与
  /// [refusedAnswers] 区分严重程度。
  final bool refused;

  /// 被拒绝时那几种互相矛盾的答案（供 UI 展示「矛盾在哪」）。
  final List<QuizAnswer> refusedAnswers;

  QuizResult copyWith({
    String? question,
    List<QuizAnswer>? answers,
    String? error,
    int? elapsedMs,
    String? source,
    String? imageUrl,
    bool? stemExplosion,
    int? stemExplosionCount,
    bool? refused,
    List<QuizAnswer>? refusedAnswers,
  }) {
    return QuizResult(
      question: question ?? this.question,
      answers: answers ?? this.answers,
      error: error ?? this.error,
      elapsedMs: elapsedMs ?? this.elapsedMs,
      source: source ?? this.source,
      imageUrl: imageUrl ?? this.imageUrl,
      stemExplosion: stemExplosion ?? this.stemExplosion,
      stemExplosionCount: stemExplosionCount ?? this.stemExplosionCount,
      refused: refused ?? this.refused,
      refusedAnswers: refusedAnswers ?? this.refusedAnswers,
    );
  }

  bool get isSuccess => error == null && answers.isNotEmpty;

  /// 是不是「题库有题但拒绝作答」。UI 与日志必须走这个判断，
  /// 不要再用 `!isSuccess` 一刀切成「未命中」。
  bool get isRefused => refused && !isSuccess;
}

/// 从模型读屏输出的散文/JSON 混合文本中提取结构化答案。
///
/// 实测（2026-09-13，NewAPI 渠道 `deepseek`；2026-09-19 切换 `gemini-3-8-flash`
/// 后输出形态同样不稳定；2026-10-10 切 `qodercn/qwen3.8-flash`）模型输出有
/// 五种形态，解析器对全兼容：
///   1. 纯 JSON：`{"stem":...}`
///   2. ```json 围栏包裹
///   3. Markdown 散文（`## 分析` 之类标题）后跟 JSON
///   4. ```json 围栏里包**数组**：`[{"stem":...}]`（截图上同时有两道题时出现）
///   5. 裸数组：`[{"stem":...}]`
/// 故按「围栏 → 首个 JSON 对象」顺序宽松提取；**提取不到一律返回 null**，
/// 由调用方转为明确错误，绝不猜测答案。
///
/// ⚠️ 数组形态是 2026-10-10 实测到的真实缺口：旧正则只认 `{...}`，
/// 围栏里是数组时整个匹配落空，再用首个 `{` 到末个 `}` 去 decode 也解不出，
/// 用户看到的是「读屏返回无法解析」→ 白等一次（实测 8 次样本里 1 次）。
/// 现在围栏与裸文本两处都先取出数组里的**第一个**对象。
Map<String, dynamic>? parseVisionJson(String content) {
  final trimmed = content.trim();
  if (trimmed.isEmpty) return null;
  // 1) ```json ... ``` 围栏（对象或数组）
  final fenced = RegExp(r'```(?:json)?\s*([\[{][\s\S]*?[\]}])\s*```');
  final m1 = fenced.firstMatch(trimmed);
  if (m1 != null) {
    final parsed = _tryDecodeJsonAnswer(m1.group(1)!);
    if (parsed != null) return parsed;
  }
  // 2) 首个完整 JSON 对象（贪婪失败则退回最长匹配）
  for (final m in RegExp(r'\{[\s\S]*\}').allMatches(trimmed)) {
    final parsed = _tryDecodeJsonMap(m.group(0)!);
    if (parsed != null) return parsed;
  }
  // 3) 裸数组：`[{...}]`（可能是围栏内 regex 未闭合，或直接裸输出）
  for (final m in RegExp(r'\[[\s\S]*\]').allMatches(trimmed)) {
    final parsed = _tryDecodeJsonAnswer(m.group(0)!);
    if (parsed != null) return parsed;
  }
  return null;
}

/// 解码「对象或数组」形态的 JSON：数组取第一个对象元素。
///
/// 为什么取第一个：读屏一次只回答用户当前在看的那道题，模型给出数组时
/// 首元素对应截图上第一题（实测 stem 与卷面第一题一致）；多题场景由上层
/// 的题图/题干比对再消歧，解析器不做语义挑选。
Map<String, dynamic>? _tryDecodeJsonAnswer(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is List) {
      for (final item in decoded) {
        if (item is Map<String, dynamic>) return item;
        if (item is Map) return item.cast<String, dynamic>();
      }
    }
    return null;
  } catch (_) {
    return null;
  }
}

Map<String, dynamic>? _tryDecodeJsonMap(String raw) {
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

class QuizAnswer {
  const QuizAnswer({
    required this.text,
    this.confidence = 0.0,
    this.source = '',
    this.options = const [],
    this.correctAnswer = '',
    this.analysis,
    this.imageUrl,
    this.alignedToProbe = false,
    this.alignmentMethod = '',
    this.imageMatchHint = '',
  });

  final String text;
  final double confidence;
  final String source;
  final List<String> options;
  final String correctAnswer;
  final String? analysis;
  final String? imageUrl;

  /// 答案是否已投影到当前卷面选项
  final bool alignedToProbe;

  /// exact/letter/synonym/...
  final String alignmentMethod;

  /// 题图消歧诊断：用于解释同题干多候选为何需要确认。
  final String imageMatchHint;
}

/// AI 读屏**实际发送**的模型名：用户填了就用用户的，否则用内置默认。
///
/// 纯函数（无 IO），`test/quiz_vision_model_config_test.dart` 逐条锁定：
/// 直连档的模型名由用户通道决定，客户端不许写死。
String visionModelFor(QuizConfig config) {
  final custom = config.apiModel.trim();
  return custom.isEmpty ? QuizEngine.defaultVisionModel : custom;
}

class QuizEngine {
  /// 客户端版本标签（形如 `1.21.44+401`），由 App 启动时写入。
  /// 只用于读屏请求头 `X-Box-Version`，便于后台日志确认用户跑的版本。
  static String clientVersionTag = '';

  QuizEngine({required this.config, http.Client? httpClient})
    : _http = httpClient ?? http.Client() {
    // 题库热更新后，本引擎算的「看图题集合」会过期 —— 用旧集合会让
    // 新补题图的题继续被跳过、新录入的矛盾题不被跳过。订阅题库变更自清缓存。
    QuizBankCache.instance.onReassigned(invalidateVisualOnlyStems);
  }

  /// HTTP 客户端（单测注入假实现；线上用默认实现）。
  final http.Client _http;

  QuizConfig config;

  /// `_searchBank` 的 out 参数：>0 表示触发了「同题干候选爆炸」护栏。
  /// `search()` 在调用后立即读取并转化为对用户可见的提示。
  int _lastStemExplosionCount = 0;

  /// `_searchBank` 的 out 参数：本次因「并列最高分且答案互斥、无题图证据」
  /// 而拒绝作答时，把那几个互斥答案记下来。
  ///
  /// 与 [_lastStemExplosionCount] 的区别：候选爆炸是「同题干有几十上百条」，
  /// 这里是「只有 2~3 条但**选项集逐字相同、答案不同**」——用户看到的题目
  /// 完全一样，答案却相反，靠条数阈值拦不住（见 _searchBank 内的注释）。
  List<String> _lastTiedAnswers = const [];

  /// 「必须看图才能答」的题干集合（懒加载，从题库实时算）。
  ///
  /// 首次用到时算一次并缓存；题库热更新后由 [invalidateVisualOnlyStems] 失效。
  /// 算一次的成本是遍历全库（数千条）+ 建立哈希/排序键，约几十毫秒，
  /// 只在第一次搜题时付一次，后续 O(1) 查表。
  QuizVisualOnlyStems? _visualOnlyStems;
  bool _visualOnlyStemsComputed = false;

  /// 题库更新后调用，让下次搜题重算看图题集合。
  void invalidateVisualOnlyStems() {
    _visualOnlyStems = null;
    _visualOnlyStemsComputed = false;
  }

  QuizVisualOnlyStems? get _visualOnlyStemsOrCompute {
    if (_visualOnlyStemsComputed) return _visualOnlyStems;
    _visualOnlyStemsComputed = true;
    try {
      final items = QuizBankCache.instance.items;
      if (items.isEmpty) return null;
      final t = Stopwatch()..start();
      _visualOnlyStems = QuizVisualOnlyStems.fromItems(items);
      t.stop();
      QuizDiag.log(
        QuizDiagStage.match,
        '看图题集合已计算',
        fields: {'stems': _visualOnlyStems!.length, 'ms': t.elapsedMilliseconds},
      );
      return _visualOnlyStems;
    } catch (e) {
      // 算不出来不能影响正常搜题：退化为原来「照常匹配 + 护栏拒绝」的行为。
      QuizDiag.warn(QuizDiagStage.match, '看图题集合计算失败，退化为原行为',
          fields: {'err': '$e'});
      return null;
    }
  }

  Future<QuizResult> search(
    String question, {
    bool forceExternalSearch = false,
    List<String> probeOptions = const [],
    String? imagePerceptualHash,
  }) async {
    final stopwatch = Stopwatch()..start();
    final trimmed = question.trim();
    if (trimmed.isEmpty) {
      return QuizResult(
        question: question,
        error: '题目为空',
        elapsedMs: stopwatch.elapsedMilliseconds,
      );
    }

    if (config.bankEnabled) {
      try {
        _lastStemExplosionCount = 0;
        _lastTiedAnswers = const [];
        final bankResult = await _searchBank(
          trimmed,
          probeOptions: probeOptions,
          imagePerceptualHash: imagePerceptualHash,
        );
        if (_lastTiedAnswers.isNotEmpty) {
          // 同题干 + 同选项集 + 答案互斥 + 题库无题图：两条候选得分完全并列，
          // 端出任一条都是 50% 概率给错。真库实证 40 组 / 86 条（2026-11-29）。
          // 与「候选爆炸」分开描述，因为用户看到的题只有 2 条，说「同题干 N 条」
          // 会让他以为是题库版本冲突。
          //
          // ⚠️ 2026-11-30 修正（真机 19:01 截图）：判断题也曾被这样说。
          // 卷面是「A 正确 / B 错误」，题库有「正确」「错误」两条互斥，于是
          // 悬浮窗显示「…题库未存题图，无法区分，请对照题图作答」。
          // 可判断题**根本没有题图**，让用户去对照一张不存在的图只会更困惑。
          //
          // 判断题的答案空间是封闭的（正确/错误），歧义只能来自题库脏数据
          // （同题干录了两条相反答案），因此措辞要指向「题库数据」而不是「缺图」。
          final judgementOnly = probeOptions.isNotEmpty
              ? _isJudgementOptionSet(probeOptions)
              : _lastTiedAnswers.every(_isJudgementAnswer);
          final errorText = judgementOnly
              ? '题库里录了 ${_lastTiedAnswers.length} 条相反的答案\n'
                  '判断题只有「正确/错误」，是题库数据冲突\n'
                  '不怪你，正在改问 AI'
              : '题库里有 ${_lastTiedAnswers.length} 条互斥答案\n'
                  '题干和选项都一样，靠文字分不出对错\n'
                  '需要看原题的图才能定';
          return QuizResult(
            question: question,
            error: errorText,
            elapsedMs: stopwatch.elapsedMilliseconds,
            source: '本地题库',
            stemExplosion: true,
            stemExplosionCount: _lastStemExplosionCount,
            // 关键：标成「拒绝」而不是「未命中」—— 题库里有这题。
            refused: true,
            refusedAnswers: _lastTiedAnswers
                .map((a) => QuizAnswer(text: a, correctAnswer: a))
                .toList(),
          );
        }
        if (_lastStemExplosionCount > 0) {
          // 同题干候选爆炸：题干无区分度（如题库中「这个标志是何含义？」独占 243 条、
          // 220 种互斥答案），此时任何候选都是随机误导，必须显式告诉用户看图作答。
          return QuizResult(
            question: question,
            error: '该题为图标题，请对照题图作答（同题干 $_lastStemExplosionCount 条，无法区分）',
            elapsedMs: stopwatch.elapsedMilliseconds,
            source: '本地题库',
            stemExplosion: true,
            stemExplosionCount: _lastStemExplosionCount,
            // 同样是「拒绝」：题库里有这题（而且有几十上百条）。
            refused: true,
          );
        }
        if (bankResult != null && bankResult.isNotEmpty) {
          return QuizResult(
            question: question,
            answers: bankResult,
            elapsedMs: stopwatch.elapsedMilliseconds,
            source: '本地题库',
            imageUrl: bankResult.first.imageUrl,
          );
        }
      } catch (_) {
        // 题库查失败不影响继续走外部
      }
    }

    if (!forceExternalSearch && !config.autoSearch) {
      return QuizResult(
        question: question,
        error: '未开启自动搜题',
        elapsedMs: stopwatch.elapsedMilliseconds,
      );
    }

    if (config.allowExternalApi && config.apiUrl.isNotEmpty) {
      try {
        final result = await _searchCustomApi(trimmed);
        if (result.isSuccess) {
          return result.copyWith(
            elapsedMs: stopwatch.elapsedMilliseconds,
            source: result.source.isEmpty ? '远程API' : result.source,
          );
        }
      } catch (_) {}
    }

    if (config.allowExternalApi) {
      try {
        final result = await _searchBuiltIn(trimmed);
        return result.copyWith(
          elapsedMs: stopwatch.elapsedMilliseconds,
          source: result.source.isEmpty ? '内置检索' : result.source,
        );
      } catch (e) {
        return QuizResult(
          question: question,
          error: '搜题失败：$e',
          elapsedMs: stopwatch.elapsedMilliseconds,
        );
      }
    }

    return QuizResult(
      question: question,
      error: '本地题库未找到；外部搜题已关闭',
      elapsedMs: stopwatch.elapsedMilliseconds,
    );
  }

  Future<List<QuizAnswer>?> _searchBank(
    String question, {
    List<String> probeOptions = const [],
    String? imagePerceptualHash,
  }) async {
    await QuizBankCache.instance.ensureLoaded();
    // 自动读屏会带进“答题/背题/设置”等 chrome。题干应与 OCR/试捕路径一样
    // 先经唯一 OcrQuizParser 剥离 chrome/选项，再交给题库 normalizer；
    // 否则 cleanForMatch 取前两行时会把导航文字当题干，导致库中同题也无法命中。
    final parsed = OcrQuizParser.parse(question);
    final searchQuestion = parsed.question.trim().isNotEmpty
        ? parsed.question.trim()
        : question;
    final effectiveOptions = probeOptions.isNotEmpty
        ? probeOptions
        : parsed.options;
    final hay = QuizBankTextNormalizer.cleanForMatch(searchQuestion);
    if (hay.isEmpty) return null;

    // ── 已确认「必须看图才能答」的题干：跳过本地，直接交给 AI 读屏 ──
    //
    // 2026-11-29 真机证据：36 组 / 78 条无题图风险题**必然**被护栏拒绝。
    // 在那之前本地要白跑一遍匹配、用户白等一遍（实测本地 6ms 但随后
    // AI 读屏要 7.3 秒 —— 本地这段虽短，真正的问题是它每次都先端出
    // 「有这题但矛盾」再改口，体验上是两次结论）。
    //
    // 直接放行给上层：返回 null 表示「本地没有可用结果」，
    // 上层会立刻走读屏，不再经历「拒绝→改问」的来回。
    //
    // 判据来自题库实时计算（QuizVisualOnlyStems），不是硬编码题干 ——
    // 题库增删后自动跟着变。只有「题干+选项集逐字相同且答案互斥」才算，
    // 选项能区分的 76 组 / 530 题不受影响。
    if (_visualOnlyStemsOrCompute?.contains(searchQuestion) == true &&
        (imagePerceptualHash ?? '').trim().isEmpty) {
      QuizDiag.warn(
        QuizDiagStage.match,
        '跳过本地：该题已知必须看图才能答（题库多答案无题图），直接交读屏',
        fields: {'q': hay.length > 20 ? '${hay.substring(0, 20)}…' : hay},
      );
      AppLogger.instance.logTo(
        LogChannel.quiz,
        'MATCH SKIP visualOnly bankSize=${QuizBankCache.instance.items.length} '
            '—— 已知多答案无题图，不端候选',
        level: LogLevel.info,
      );
      _lastStemExplosionCount = 0;
      // ⚠️ 2026-11-29 修正：这里**不能**用 candidatesFor() 的模糊召回结果充数。
      //
      // 上一版在此处把所有召回候选的答案都塞进 _lastTiedAnswers，
      // 结果真机 16:54 现场被误报成「该题在题库中有 2 种互斥答案」——
      // 而实际上题库里只有一条答案「错误」的题，另一条是题干完全不同的
      // 「5次」题（模糊召回带上来的）。用户看到「2 种互斥答案」只会更困惑。
      //
      // 正确做法：只认「题干 + 选项集逐字相同」的同组答案，那才是真矛盾。
      // 这里既然已确认是看图题（QuizVisualOnlyStems 就是这么算出来的），
      // 直接从同一判据取答案集合即可。
      final stemKey = QuizBankQualitySummary.normalizeStem(searchQuestion);
      final tied = <String>{};
      for (final c in QuizBankCache.instance.candidatesFor(hay)) {
        if (QuizBankQualitySummary.normalizeStem(c.question) != stemKey) {
          continue;
        }
        final a = c.correctAnswer.trim();
        if (a.isNotEmpty) tied.add(a);
      }
      _lastTiedAnswers = tied.toList();
      return null;
    }

    final stemLooksImage =
        _stemLooksLikeImageQuestion(searchQuestion) ||
        _stemLooksLikeImageQuestion(question);

    final rawCandidates = QuizBankCache.instance.candidatesFor(hay);
    if (rawCandidates.isEmpty) {
      // 诊断：区分「本地库为空/未同步完」与「库里有但召回为空」。
      // 前者是同步问题（题库页看覆盖率），后者是分词/归一化问题。
      //
      // 必须同时进 AppLogger——报障人看到的悬浮窗提示就是这句
      // 「本地题库未找到」，他在调试日志页搜「未找到」「bankSize」
      // 时要能搜到这一条，否则又是一轮「我找不到那个」。
      final bankSize = QuizBankCache.instance.items.length;
      final stem = hay.length > 40 ? '${hay.substring(0, 40)}…' : hay;
      AppLogger.instance.logTo(
        LogChannel.quiz,
        'no candidate: bankSize=$bankSize hay="$stem"',
        level: LogLevel.warn,
      );
      debugPrint('[QuizEngine] no candidate: bankSize=$bankSize hay="$stem"');
      return null;
    }

    // 新规题：同一题干在库里可能同时存着旧规与新规答案（货车超限 6分 vs 1分）。
    // 卷面带「新规题」标签且库里有已标记的新规条目时，只在新规条目里选；
    // 存量库尚未标记时保持原行为，不误伤。
    var candidates = rawCandidates;
    final probeIsNewRule =
        question.contains('新规题') || parsed.rawText.contains('新规题');
    if (probeIsNewRule) {
      final newRuleOnly =
          rawCandidates.where((c) => c.isNewRule).toList();
      if (newRuleOnly.isNotEmpty) candidates = newRuleOnly;
    }

    final probeOptNorm = effectiveOptions
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((e) => e.isNotEmpty)
        .toSet();
    final probeImageLike = _isImageLikeOptionSet(effectiveOptions);
    final probeTextLike = _isTextLikeOptionSet(effectiveOptions);

    // 卷面是否判断题：选项就是「正确/错误」（识别两字对的封闭形态）。
    // 判断题的答案空间只有这两个值，可用来硬性排除串到其他题型的命中。
    final probeJudgement = _isJudgementOptionSet(effectiveOptions);

    // ① 题干优先；试捕选项完整时允许作为“召回救援”，避免 OCR 半题漏掉题库原题。
    final byQuestion =
        <({QuizBankItem item, int qScore, int recallOptionScore})>[];
    for (final item in candidates) {
      final target = QuizBankTextNormalizer.cleanForMatch(item.question);
      if (target.isEmpty) continue;
      // 卷面不是看图题时，直接丢掉题库「图1/图2」变体（同题干错版）
      if (!stemLooksImage &&
          !probeImageLike &&
          (_isImageLikeOptionSet(item.options) ||
              _isImageLikeAnswer(item.correctAnswer))) {
        continue;
      }
      final qScore = _questionScore(hay, target);
      final recallOptionScore = probeOptNorm.isEmpty
          ? 0
          : _optionsScore(probeOptNorm, item.options);
      // 题干同文但选项形态冲突（卷面长文 vs 题库图1/图2）直接跳过，避免「答案：A. 图1」。
      if (probeOptNorm.isNotEmpty &&
          _optionShapeConflict(probeImageLike, probeTextLike, item.options)) {
        continue;
      }

      // ⚠️ 2026-11-29 事故（文字题也被匹配错）：**卷面是判断题时，
      //    绝不能匹配到答案不在「正确/错误」里的题**。
      //
      // 真机实证（用户截图 16:54/16:55 两连）：
      //   卷面：「夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。」
      //         A 正确 / B 错误
      //   题库无此原题，最相似的是**问答题**：
      //         「夜间在道路上会车时，距离对向来车多远将远光灯改用近光灯？」
      //         答案 = 「150米以外」（dice 0.644）
      //   于是悬浮窗把「150米以外」当成判断题候选端出来 —— 它根本不在
      //   A/B 选项里，用户看到的是一句无法作答的话。
      //
      // 判断题只有两个选项，答案空间是封闭的。任何答案不落在卷面选项集里的
      // 命中，都是**串到了题型不同的题上**，必须在这一步就排除，
      // 而不是等到展示层再兜。
      if (probeJudgement && !_answerFitsProbeOptions(item, effectiveOptions)) {
        QuizDiag.log(
          QuizDiagStage.match,
          '丢弃：判断题卷面命中非判断答案（题型串台）',
          fields: {
            'qid': item.id,
            'ans': item.correctAnswer,
            'q': qScore,
          },
        );
        continue;
      }

      // ⚠️ 2026-12-01 真机 12:20：用户截图「选项没有这个答案」。
      //
      // 卷面「申请人办理机动车登记…应（ ）办理登记手续」
      //   A 1个月内 / B 隔天 / C 当场 / D 1周内
      // 悬浮窗给出「答案：三日」—— 它是**上一道题**（临时号牌几日作废）的答案，
      // 不在本题任何选项里。
      //
      // 上面那条守卫只覆盖 `probeJudgement`（判断题）。**单选题没有任何越界检查**，
      // 于是任何「题干勉强相似、答案却是另一种表述」的命中都能直接上屏。
      //
      // 单选题的答案空间同样由卷面选项封闭：一个在 A/B/C/D 里都找不到的答案，
      // 用户无法作答，端出去等于给错答案。这里补上同构守卫。
      //
      // 与判断题的区别：单选题选项可能被 OCR 截断/噪声化，所以不能一票否决，
      // 而是要求「答案能在卷面选项里找到，或能在题库自己的选项里找到（题库选项
      // 顺序可能与卷面不同，交给对齐器映射）」。两者都找不到才丢弃。
      if (!probeJudgement &&
          probeOptNorm.length >= 2 &&
          !_answerUsableForSingleChoice(item, effectiveOptions)) {
        QuizDiag.log(
          QuizDiagStage.match,
          '丢弃：答案不在卷面选项内（单选题越界）',
          fields: {
            'qid': item.id,
            'ans': item.correctAnswer,
            'q': qScore,
            'opts': probeOptNorm.length,
          },
        );
        continue;
      }

      // 常规题干门槛 60；选项高度一致时允许题干最低 35 分入围，交给后续决胜。
      //
      // ⚠️ 2026-11-30 事故修正：**判断题不适用「选项救援」**。
      //
      // 真机日志（1.21.72+429，12:07:55）：
      //   卷面「驾驶机动车在高速公路行驶时，要严格按照车载导航指示的车速行驶。」
      //   MATCH score=88 q=38 o=100   ← 13 条候选，q 从 38 递减到 35，o 全是 100
      //   MATCH 拒绝：并列最高分 + 选项集相同 + 答案互斥（cand=42 tied=7）
      //   → 用户白等 7.3 秒 AI 读屏，悬浮窗最后显示「无结果」
      //
      // 为什么 q=38 的无关题能进来：判断题的选项就是「正确/错误」两项，
      // 卷面一旦解析出 A/B，`_optionsScore` **恒为 100**。于是
      // `qScore >= 35 && recallOptionScore >= 90` 这条「召回救援」规则
      // 对判断题等于**完全没有门槛** —— 实测用卷面前 8 个 token 召回 776 条里，
      // 有 105 条判断题候选，其中题干相似度只有 35~50% 的无关题
      // （「驾驶机动车在前方路口，不得右转弯。」这类）全部涌入。
      //
      // 选项分对判断题**不携带任何区分信息**，拿它来降低题干门槛就是让
      // 无关题冒充命中。真正的判断题命中题干分自然很高（上例正解 q=94）。
      // 所以：判断题一律走正常门槛 60；只有非判断题才享受选项救援。
      final rescueAllowed = !probeJudgement;
      if (qScore >= 60 ||
          (rescueAllowed && qScore >= 35 && recallOptionScore >= 90)) {
        byQuestion.add((
          item: item,
          qScore: qScore,
          recallOptionScore: recallOptionScore,
        ));
      }
    }
    if (byQuestion.isEmpty) return null;
    QuizDiag.log(
      QuizDiagStage.match,
      'candidates scored',
      fields: {
        'cand': candidates.length,
        'passed': byQuestion.length,
        'bestQ': byQuestion.map((e) => e.qScore).reduce(max),
      },
    );

    byQuestion.sort((a, b) => b.qScore.compareTo(a.qScore));
    final bestQ = byQuestion.first.qScore;

    // ② 取题干接近的一组；若某条选项近乎完全一致，也允许参与决胜。
    // 同题干多变体（文字版/看图版）时放宽入池，交给选项形态与 oScore 决胜。
    final nearGroup = byQuestion.where((e) {
      if (bestQ >= 100) {
        return e.qScore >= 96 || e.recallOptionScore >= 95;
      }
      return (e.qScore >= bestQ - 8 && e.qScore >= 70) ||
          e.recallOptionScore >= 95;
    }).toList();
    final pool = nearGroup.isNotEmpty ? nearGroup : [byQuestion.first];

    // ③ 有试捕选项时始终计算：单候选也用于补偿 OCR 截断后的展示分。
    final useOptions = probeOptNorm.isNotEmpty;

    final scored =
        <
          ({
            QuizBankItem item,
            int score,
            int qScore,
            int oScore,
            int shapeBonus,
            int imageScore,
          })
        >[];
    for (final e in pool) {
      var oScore = useOptions ? _optionsScore(probeOptNorm, e.item.options) : 0;
      // 无试捕选项时，用题库自身选项形态做弱偏好：同题干优先文字版，避免落到图选题。
      final shapeBonus = useOptions
          ? (probeTextLike && _isTextLikeOptionSet(e.item.options)
                ? 8
                : probeImageLike && _isImageLikeOptionSet(e.item.options)
                ? 8
                : 0)
          : (_isImageLikeOptionSet(e.item.options) ? -18 : 6);
      if (useOptions &&
          _optionShapeConflict(probeImageLike, probeTextLike, e.item.options)) {
        oScore = 0;
      }
      // 卷面已有完整文字选项，但题库选项几乎对不上：强惩罚，防止同题干错变体高置信出炉。
      if (useOptions &&
          probeTextLike &&
          probeOptNorm.length >= 3 &&
          oScore < 40) {
        oScore = min(oScore, 15);
      }
      final bankOptionCount = e.item.options
          .map(QuizBankTextNormalizer.normalizeOption)
          .where((option) => option.isNotEmpty)
          .toSet()
          .length;
      final hasCompleteProbeOptions =
          bankOptionCount > 0 && probeOptNorm.length >= bankOptionCount;
      // 判断题（卷面与题库都只有 2 个选项）改用选项优先加权。
      //
      // 原因：引擎里多处「选项已足够消歧」的快捷路径门槛都是
      // probeOptNorm.length >= 3，判断题整类被排除，只能吃 55/45 加权。
      // 但对判断题而言选项匹配才是最强信号（只有正确/错误两种可能，
      // 对上就是对上了），题干相似度反而最容易被 OCR 噪声污染
      // （屏幕噪声字符、错别字、长题干稀释）。55/45 下 oScore 满分时
      // 仍要求 qScore >= 45，导致「唯一命中却提示请人工确认」。
      //
      // 只在两侧选项数都为 2 且选项高度匹配时生效，选择题完全不受影响。
      // 权重是**连续**的（80→90 线性过渡），因为此前 89→90 的硬开关
      // 会让最终分跳 14~22 分，跨过 0.70 阈值造成真机误报。
      final judgmentOptionFirstWeight =
          QuizMatchScoring.judgmentOptionFirstWeightGated(
        useOptions: useOptions,
        probeOptionCount: probeOptNorm.length,
        bankOptionCount: bankOptionCount,
        optionScore: oScore,
        questionScore: e.qScore,
      );
      final baseScore = QuizMatchScoring.baseScoreWeighted(
        useOptions: useOptions,
        questionScore: e.qScore,
        optionScore: oScore,
        shapeBonus: shapeBonus,
        optionFirstWeight: judgmentOptionFirstWeight,
      );
      final score = QuizMatchScoring.finalScore(
        base: baseScore,
        hasCompleteProbeOptions: hasCompleteProbeOptions,
        questionScore: e.qScore,
        optionScore: oScore,
      );
      final imageScore = _bestImageScore(imagePerceptualHash, e.item);
      scored.add((
        item: e.item,
        score: score.clamp(0, 100),
        qScore: e.qScore,
        oScore: oScore,
        shapeBonus: shapeBonus,
        imageScore: imageScore,
      ));
      // 逐候选真实打分。真机报「请人工确认」时，日志页可搜 `score=` 看到
      // 每个候选的真实 qScore/oScore/final 与选项优先权重，
      // 用于判断是「题干分低」还是「选项分掉下 90」还是「阈值本身」。
      QuizDiag.log(
        QuizDiagStage.match,
        'score=${score.clamp(0, 100)}',
        fields: {
          'q': e.qScore,
          'o': oScore,
          'w': judgmentOptionFirstWeight.toStringAsFixed(2),
          'base': baseScore,
          'shape': shapeBonus,
          'img': imageScore,
          'qid': e.item.id,
        },
        level: QuizMatchScoring.isLowConfidence(score.clamp(0, 100))
            ? LogLevel.warn
            : LogLevel.info,
      );
    }

    scored.sort((a, b) {
      // 同题干/同选项的候选若均有截图 dHash，先按视觉一致性消歧。
      // -1 代表本次或题库记录没有可用 hash，保留历史文字排序以兼容存量。
      if (a.imageScore >= 0 &&
          b.imageScore >= 0 &&
          a.imageScore != b.imageScore) {
        return b.imageScore.compareTo(a.imageScore);
      }
      // 决胜：先能否对齐卷面答案，再选项分，再形态分，再题干分
      if (useOptions) {
        final aAlign = QuizAnswerAligner.align(
          bankAnswer: a.item.correctAnswer,
          bankOptions: a.item.options,
          probeOptions: effectiveOptions,
        ).aligned;
        final bAlign = QuizAnswerAligner.align(
          bankAnswer: b.item.correctAnswer,
          bankOptions: b.item.options,
          probeOptions: effectiveOptions,
        ).aligned;
        if (aAlign != bAlign) return bAlign ? 1 : -1;
        final c = b.oScore.compareTo(a.oScore);
        if (c != 0) return c;
      } else {
        final c = b.shapeBonus.compareTo(a.shapeBonus);
        if (c != 0) return c;
      }
      return b.qScore.compareTo(a.qScore);
    });

    final hasProbeImageHash = _isValidDHash(imagePerceptualHash);
    var imageMatchHint = '';
    // 图片消歧只在同题干多候选时启用，并且只接受同一题图区域产生的 hash。
    if (scored.length > 1 && hasProbeImageHash) {
      // 只有题库真实保存的题图区域 hash 才能证明区域消歧可用。
      // imageScore 也可能来自旧版整题 hash 回退，后者仅用于兼容排序，不能据此
      // 指责用户框选错误，或宣称题图消歧已经成功。
      final withRegion = scored
          .where((entry) => _isValidDHash(entry.item.imageRegionHash))
          .toList();
      if (withRegion.isEmpty) {
        imageMatchHint = '题库题图指纹缺失，请重新录入题图';
      } else {
        final bestImageScore = withRegion
            .map((entry) => entry.imageScore)
            .reduce((a, b) => a > b ? a : b);
        // dHash 相似度满分为 64。屏幕框选通常会比题库参考图多一点
        // UI 留白，不能只依赖 48 分绝对门槛；但也不能无限降阈值。
        // 低于绝对门槛时，要求至少 40 分且比第二名高 8 分，才把它当作
        // 有证据的相对消歧。旧整题 hash 回退不参与此判断。
        final regionScores =
            withRegion.map((entry) => entry.imageScore).toList()
              ..sort((a, b) => b.compareTo(a));
        final secondImageScore = regionScores.length > 1 ? regionScores[1] : -1;
        final imageFloor = bestImageScore >= 75
            ? max(75, bestImageScore - 12)
            : bestImageScore - 12;
        // 自动收敛必须有明确领先；仅分数高但彼此接近时保留候选确认，
        // 防止交通标志等同色同轮廓题被错误自动作答。
        final hasClearVisualWinner =
            bestImageScore >= 75 &&
            (secondImageScore < 0 || bestImageScore - secondImageScore >= 12);
        if (hasClearVisualWinner) {
          final imageFiltered = withRegion
              .where((entry) => entry.imageScore >= imageFloor)
              .toList();
          if (imageFiltered.isNotEmpty) {
            scored
              ..clear()
              ..addAll(imageFiltered);
            imageMatchHint = '题图消歧已启用';
          }
        } else {
          // 至少一个候选确有 region hash，但探针与它们都不匹配，才提示检查框选区域。
          imageMatchHint = '题图匹配不足：请确认框选的是完整题图';
        }
      }
    } else if (scored.length > 1) {
      // 多候选且本次也没有捕获图片指纹
      imageMatchHint = '题干选项相同，题图未参与匹配';
    }
    // C2: 候选答案清单不在此处拼接。此时的 scored 仍是宽松的同题干池，
    // 含选项集完全不同的变体（如「环形交叉路口预告」），后面会被完整选项过滤淘汰。
    // 清单统一在最终 selected 确定后再生成，避免把已淘汰变体展示给用户。

    // ④ 选项分消歧：最优候选选项分 ≥75 且与次优差距 ≥35，且卷面已有 ≥3 个完整选项时，
    //    选项本身已足够消歧，直接收敛为唯一候选，不再依赖图片指纹，也不触发 ambiguous 确认。
    if (scored.length > 1 &&
        useOptions &&
        probeOptNorm.length >= 3 &&
        scored[0].oScore >= 75 &&
        (scored[0].oScore - scored[1].oScore) >= 35) {
      final optWinner = scored[0];
      scored
        ..clear()
        ..add(optWinner);
      imageMatchHint = '';
    }

    // ④ 同题干爆炸护栏：题干无区分度时，禁止把互斥答案当候选端出去。
    //
    // 真机证据（2026-09-13 12:43，App 1.18.16 (239)）：
    //   PARSE qLen=9 opts=4 q="这个标志是何含义？"
    //   MATCH candidates scored cand=243 passed=243 bestQ=100
    //   → 悬浮窗端出「候选 1：提醒车辆驾驶人前方有向上的陡坡路段」等无关答案
    //
    // 真实题库 3616 条中「这个标志是何含义？」独占 243 条（220 种互斥答案，仅 4 条有图）。
    // 题干逐字相同 → 全员 qScore=100 → 题干维度完全失效；而标志题的答案**只在图里**，
    // 选项是「T形交叉路口 / 下陡坡 / 右侧通行」这种按图而异的文字，卷面 OCR 通常只抓到
    // 1~2 个（真机即 probeOptNorm.length < 3），选项消歧快捷路径全部跳过。
    // 此时若仍返回 top 候选，用户看到的必然是**分数靠前的随机答案**，且极易被误当作
    // 系统已确认的答案 —— 这是比「未命中」严重得多的误导。
    //
    // 判据（两个条件同时成立才生效，避免误伤正常题）：
    //   ① 同题干候选数量 >= stemExplosionThreshold（题干几乎无区分度）；
    //   ② 最优候选不足以唯一决胜：要么选项分过低（< stemExplosionMinOptionScore），
    //      要么存在**多个并列最高分且答案互斥**（分不出赢家）。
    // 满足则视为标志图题：不返回候选，由上层提示对照题图作答。
    //
    // 【为什么②要加「并列最高分」这一支】
    // 真机证据（2026-09-13 13:32，App 1.18.17）：
    //   题「驾驶电动汽车，图中指示灯亮起表示（ ）。」答案=充电系统故障
    //   卷面 A正在充电 B动力蓄电池故障 C低荷电状态警告 D充电系统故障
    //   → 题库该题干共 9 条 / 9 种互斥答案，其中 4 条选项集与卷面**完全相同**
    //   → 4 条并列 100 分，bestO=100 不满足旧条件①的 <60 → 旧护栏漏过
    //   → 端出「候选1：减速慢行信号 / 候选2：变道信号」这类毫不相关的答案。
    // 同理还有「这个标志是什么含义？」17 条、「图中交通标志是指（ ）」16 条、
    // 「机动车仪表板上如图所示指示灯亮表示什么？」14 条等一大票图题，
    // 条数在 9~17 档，全部被「>=60 条」的旧阈值漏掉。
    // 因此把判据从「条数极大」修正为「**分不出唯一赢家**」——这才是真正的失配信号。
    //
    // 不误伤的保证：正常题（含「限速」超过/高于/低于这类多变体）卷面选项能对齐时，
    // 最高分候选唯一且明显高于次席（gap 大）→ ②不成立 → 不受影响。
    // 调参方向：stemExplosionMinWinGap 调大→更激进（并列更宽也拒绝）；调小→更保守。
    const stemExplosionThreshold = 8;
    const stemExplosionMinOptionScore = 60;
    const stemExplosionMinWinGap = 8;

    // 并列最高分检测：取最高分，统计与它相差 < gap 的候选里有多少种互斥答案。
    final topScore = scored.first.score;
    final topAnswers = <String>{};
    for (final c in scored) {
      if (topScore - c.score >= stemExplosionMinWinGap) break;
      final a = c.item.correctAnswer.trim();
      if (a.isNotEmpty) topAnswers.add(a);
    }
    final noUniqueWinner = topAnswers.length > 1;
    final weakOptions = scored.first.oScore < stemExplosionMinOptionScore;

    // ── 并列最高分且答案互斥、且没有任何题图证据 → 拒绝作答 ──
    //
    // 2026-11-29 真库实证：published 3525 题里，**题干与选项集逐字相同、
    // 但答案互斥**的共 40 组 / 86 条。典型：
    //   「这个标志是什么含义？」
    //   选项 ['前方是十字路口','前方路口不能右转','前方路口不能左转','前方路口不能直行']
    //     → 一条答案「不能左转」、一条「不能直行」
    //   「机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。」
    //     → 一条「正确」、一条「错误」
    //
    // 根因：图形题 931 条（26.4%）里只有 6 条真的带题图。图片不同的题被剥掉
    // 题图后，只剩同一句问句 + 同一组选项 —— 题干与选项两个维度同时失效，
    // 两条候选得分**完全并列**，答案是靠排序的偶然先后决定的 ⇒ 50% 概率给错。
    //
    // 旧的 stemExplosion 护栏要求 `scored.length >= 8`，这些组只有 2~3 条，
    // 永远够不到阈值。真正该看的判据是「**分不出唯一赢家**」——代码注释里
    // 早就写了 `noUniqueWinner`，却和条数用 `&&` 连在一起，导致候选少时失效。
    //
    // 为什么这里不误伤「多候选确认」这个合法场景（见
    // test/quiz_engine_final_candidate_hint_test.dart）：那种题的候选**都带
    // `imageRegionHash`**，题库有题图、用户能对照题图判断该选哪个。
    //
    // 为什么要额外要求「选项集逐字相同」（见 test/quiz_engine_options_match_test.dart）：
    // 题库里同一题干常存着**不同题型/不同变体**，例如
    //   「驾驶这种机动车上路行驶属于什么行为?」
    //     一条选项 [违规,违章,违法,犯罪] → 违法行为   （单选）
    //     一条选项 [正确,错误]          → 正确        （判断）
    // 这两条答案不同但**并不矛盾**，且卷面选项能直接分辨（拿到 4 个选项就
    // 只可能对应单选那条）。此时拒绝作答是过度拦截。
    // 真正的病态场景是：选项集**逐字相同**、答案却相反 —— 用户看到的四个
    // 选项一模一样，答案却是「不能左转」vs「不能直行」，那才是无从判断。
    if (noUniqueWinner && !hasProbeImageHash) {
      // ⚠️ 2026-11-29 事故（用户 17:24 真机日志）：并列判定必须看**题干分**，
      //    不能用被选项分拉平后的总分。
      //
      // 现场日志：
      //   score=94 q=70 o=100 qid=quiz_00372668b03e
      //   score=88 q=40 o=100 qid=quiz_00454dffd1c5
      //   score=87 q=35 o=100 qid=quiz_0060eeaa01c4
      //   → 拒绝：并列最高分 + 选项集相同 + 答案互斥
      //
      // 这三条**题干分是 70 / 40 / 35，完全不是同一道题**。它们看起来并列，
      // 只因为都是判断题、选项都是「正确/错误」，oScore 齐刷刷 100 分。
      // 对判断题来说 oScore 恒为满分（只要卷面正常解析出 A/B），
      // 它**不携带任何区分信息**；拿它参与并列判定，等于把三道无关题
      // 硬凑成「同一题的两个矛盾答案」，然后拒绝作答 ——
      // 用户看到的就是「题库有这题但拒绝」+ 之后漏出的错配答案。
      //
      // 正确判据：只在**题干本身就分不开**时才算并列。
      // 判断题一律按题干分判（qScore），因为 oScore 对它无意义。
      final judgementMeasure =
          probeJudgement || scored.every((c) => _isJudgementOptionSet(c.item.options));
      final tiedOptions = scored
          .where((c) {
            if (judgementMeasure) {
              // 判断题：看题干分。差距 ≥ 8 就不是同一题，不构成并列。
              final bestQ = scored.first.qScore;
              return bestQ - c.qScore < stemExplosionMinWinGap;
            }
            return topScore - c.score < stemExplosionMinWinGap;
          })
          .toList();
      final hasAnyImageEvidence = tiedOptions.any(
        (c) => _isValidDHash(c.item.imageRegionHash),
      );
      final optionSets = tiedOptions
          .map((c) => (c.item.options
              .map(QuizBankTextNormalizer.normalizeOption)
              .where((o) => o.isNotEmpty)
              .toList()
            ..sort())
              .join('|'))
          .toSet();
      final sameOptionSet = optionSets.length == 1;
      if (!hasAnyImageEvidence && sameOptionSet) {
        // ⚠️ 2026-11-30 补：只有在「最高分确实够格」时才谈并列。
        //
        // 真机 12:07:55：cand=42 tied=7 topScore=91，可最高分的题干分只有
        // q=38 —— 那根本不是「同一题的两个矛盾答案」，而是一堆**互不相干**
        // 的判断题被选项分（恒 100）拉成同分。
        //
        // 判据：题干分最高的候选若连 60 都不到，说明这次读屏**没读到题库
        // 里的这道题**，此时拒绝作答的措辞应是「题库无此题」，而不是
        // 让用户以为「题库有题但答案矛盾、需要他去处理」。
        // 直接返回空（上层转读屏/AI），不再报 tiedAnswers。
        final bestQ = scored.first.qScore;
        if (bestQ < 60) {
          QuizDiag.warn(
            QuizDiagStage.match,
            '放弃：候选题干分过低，视为题库无此题（不是答案矛盾）',
            fields: {
              'cand': scored.length,
              'bestQ': bestQ,
              'probeOpts': probeOptNorm.length,
            },
          );
          return const [];
        }
        QuizDiag.warn(
          QuizDiagStage.match,
          '拒绝：并列最高分 + 选项集相同 + 答案互斥 + 无题图证据',
          fields: {
            'cand': scored.length,
            'tied': tiedOptions.length,
            'topScore': topScore,
            'tieAnswers': topAnswers.length,
            'probeOpts': probeOptNorm.length,
            'sameOptSet': sameOptionSet,
          },
        );
        AppLogger.instance.logTo(
          LogChannel.quiz,
          'MATCH REJECT tiedAnswers cand=${scored.length} '
              'tied=${tiedOptions.length} topScore=$topScore '
              'tieAnswers=${topAnswers.length} '
              '—— 同题干同选项多答案、题库无题图，无法区分',
          level: LogLevel.warn,
        );
        _lastStemExplosionCount = scored.length;
        _lastTiedAnswers = topAnswers.toList();
        return const [];
      }
    }

    if (scored.length >= stemExplosionThreshold &&
        (weakOptions || noUniqueWinner) &&
        !hasProbeImageHash) {
      QuizDiag.warn(
        QuizDiagStage.match,
        '拒绝：同题干候选爆炸（疑似标志图题），不端候选答案',
        fields: {
          'cand': scored.length,
          'bestQ': scored.first.qScore,
          'bestO': scored.first.oScore,
          'tieAnswers': topAnswers.length,
          'probeOpts': probeOptNorm.length,
        },
      );
      AppLogger.instance.logTo(
        LogChannel.quiz,
        'MATCH REJECT stemExplosion cand=${scored.length} '
            'bestQ=${scored.first.qScore} bestO=${scored.first.oScore} '
            'probeOpts=${probeOptNorm.length} —— 题干无区分度，需对照题图',
        level: LogLevel.warn,
      );
      // 返回空列表 + out 参数标记 stemExplosion：上层据此显示
      // 「该题为图标题，请对照题图作答」，而不是把 220 种互斥答案中的某一条端给用户。
      _lastStemExplosionCount = scored.length;
      return const [];
    }

    // 新增：选项完全匹配且所有候选答案相同时，清除"题图匹配不足"提示
    // 适用场景：同一题的多个录入（答案相同，仅题图区域框选不同），用户实际框选了正确区域，
    // 但由于录入时的框选差异导致 dHash 分数不高。这时答案已确定，不应再要求用户检查框选。
    if (scored.length > 1 &&
        useOptions &&
        probeOptNorm.length >= 3 &&
        scored.every((e) => e.oScore >= 90)) {
      final answers = scored.map((e) => e.item.correctAnswer).toSet();
      if (answers.length == 1) {
        // 所有候选答案相同，选项分数都很高，清除"题图匹配不足"提示
        imageMatchHint = '';
      }
    }

    // 有完整卷面文字选项时：丢掉选项分过低的候选（同题干图选题/其它变体）
    var filtered = scored;
    if (useOptions && probeTextLike && probeOptNorm.length >= 3) {
      final good = scored.where((e) => e.oScore >= 45).toList();
      if (good.isNotEmpty) {
        filtered = good;
      } else {
        // 全部对不上选项：不返回高置信错答，直接视为未命中
        QuizDiag.warn(QuizDiagStage.match, '拒绝：卷面选项全部对不上题库',
            fields: {'probeOpts': probeOptNorm.length, 'cand': scored.length});
        return null;
      }
    }
    // 无试捕选项时：同题干优先非图选题；若最佳是图选题且存在文字版，换文字版
    if (!useOptions && filtered.isNotEmpty) {
      final best = filtered.first;
      if (_isImageLikeOptionSet(best.item.options) ||
          _isImageLikeAnswer(best.item.correctAnswer)) {
        final textVariant = filtered.firstWhere(
          (e) =>
              !_isImageLikeOptionSet(e.item.options) &&
              !_isImageLikeAnswer(e.item.correctAnswer),
          orElse: () => best,
        );
        if (!identical(textVariant, best)) {
          filtered = [
            textVariant,
            ...filtered.where((e) => !identical(e, textVariant)),
          ];
        }
      }
    }

    // 同题干允许不同选项集共存。若试捕已完整拿到一条题库候选的选项，
    // 选项集就是该题的身份的一部分：只返回完全一致的变体，不能把另一
    // 个同题干版本一起交给悬浮窗，避免首条/轮播落到错误答案。
    final best = filtered.first;
    final bestOptionCount = best.item.options
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((option) => option.isNotEmpty)
        .toSet()
        .length;
    final hasExactCompleteVariant =
        useOptions &&
        best.oScore == 100 &&
        bestOptionCount > 0 &&
        probeOptNorm.length >= bestOptionCount;
    final selected = hasExactCompleteVariant
        ? filtered.where((entry) => entry.oScore == 100).toList()
        : filtered;

    // 最终展示只能来自已通过完整选项过滤的变体。视觉状态不可在这里
    // 无差别清空：强模板/向量命中需要保留可审计诊断；低证据则必须把
    // 最终竞争答案交给悬浮窗确认，绝不能仅按排序第一条自动作答。
    if (hasExactCompleteVariant && selected.length == 1) {
      if (imageMatchHint.contains('题图匹配不足') ||
          imageMatchHint.contains('视觉模板相似') ||
          imageMatchHint.contains('视觉向量相似')) {
        imageMatchHint = '';
      }
    } else if (selected.length > 1) {
      final hintBase = imageMatchHint.split('\n候选答案：').first.trim();
      final finalSummary = _competingAnswerSummary(selected);
      imageMatchHint = finalSummary.isEmpty
          ? hintBase
          : hintBase.isEmpty
          ? finalSummary
          : '$hintBase\n$finalSummary';
    }

    // 配置的 bankMaxMatches 可限制常规匹配数量；但视觉/文字未收敛时，
    // 绝不能把多个真实竞争答案再截成第一条，否则悬浮窗会把排序结果误作
    // 确定答案。至少返回两条不同答案以触发确认态。
    //
    // ⚠️ 2026-11-29 事故修正：**「明显领先」时不能因为「答案不同」就强行凑两条**。
    //
    // 真机 16:54（用户原话：「文字题也有应该是唯一的吧，这里还显示两个答案或一个」）：
    //   卷面：「在驾驶技能准考证明有效期内，科目二和科目三道路驾驶技能考试的
    //          预约次数合计不得超过5次。」A 正确 / B 错误
    //   命中：
    //     q_F6ZOKk3MfydO 置信度 0.99  答案「错误」 ← 正确
    //     q_TeLSkzXSRjNY 置信度 0.91  答案「正确」 ← 另一道题（可预约5次科目二）
    //   两条都端出去 ⇒ 用户看到「请人工确认 / 候选1：错误」，
    //   明明题库有确定答案却要他猜。
    //
    // 0.99 对 0.91 看起来接近，但那是**选项分把两条拉平了**（都是判断题选项
    // 全对，oScore 都满分）。真正该看的是第一名是否已经足够确定：
    //   · 置信度 ≥ 0.95 且比第二名高出 ≥ 0.05 → 直接给第一名
    //   · 否则才保留多条让用户确认
    // 这既保住了「真并列必须确认」的初衷，又不再把有定论的题说成两可。
    final sortedByScore = [...selected]..sort((a, b) => b.score.compareTo(a.score));
    final lead = sortedByScore.length > 1
        ? sortedByScore.first.score - sortedByScore[1].score
        : 100;
    // ⚠️ 2026-11-30 真机 21:07（用户截图「请人工确认 / 候选1：AEB / 候选2：BSD」）：
    //
    // 卷面「以下选项中，车辆自动刹车辅助系统的英文缩写是什么？」A AEB / B BSD / C FCW / D ACC
    // 真实候选分数：
    //   score=98  q=92  o=100   ← 正解 AEB
    //   score=94  q=72  o=100   ← 靠「选项全对」把总分撑到 94，题干只对 72
    //
    // 旧判据只看「总分领先 ≥5」，这里 lead=4 ⇒ 判为不确定 ⇒ 端出两条让用户猜。
    // 可第二名的高分**完全来自选项分**（四个英文缩写它全有），题干分 92 vs 72
    // 差了整整 20 —— 这才是真正的区分信号。
    //
    // 教训与 16:54 那次判断题一模一样（判断题 oScore 恒 100，总分被拉平）：
    // **当卷面选项齐备时，总分不携带区分信息，必须看题干分。**
    //
    // 新规则（满足任一即视为确定性赢家）：
    //   ① 总分 ≥95 且总分领先 ≥5                     （原规则，保留）
    //   ② 总分 ≥95 且**题干分领先 ≥10**               （选项分把总分拉平的情形）
    //   ③ 总分 ≥95 且第二名总分 <90                   （第二名本身就不够格）
    final firstEntry = sortedByScore.isNotEmpty ? sortedByScore.first : null;
    final secondEntry = sortedByScore.length > 1 ? sortedByScore[1] : null;
    final qLead = secondEntry == null ? 100 : firstEntry!.qScore - secondEntry.qScore;
    final decisiveWinner = firstEntry != null &&
        firstEntry.score >= 95 &&
        (lead >= 5 || qLead >= 10 || (secondEntry != null && secondEntry.score < 90));
    final competingAnswerCount = decisiveWinner
        ? 1
        : selected
            .map(
              (entry) => QuizBankTextNormalizer.normalizeOption(
                entry.item.correctAnswer,
              ),
            )
            .where((answer) => answer.isNotEmpty)
            .toSet()
            .length;
    final effectiveLimit = decisiveWinner
        ? 1
        : competingAnswerCount > 1
        ? max(config.bankMaxMatches, 2)
        : config.bankMaxMatches;
    final top = selected.take(effectiveLimit).toList();
    if (decisiveWinner) {
      QuizDiag.log(
        QuizDiagStage.match,
        '确定答案：第一名明显领先，不再要求人工确认',
        fields: {
          'best': sortedByScore.first.score,
          'second': sortedByScore.length > 1 ? sortedByScore[1].score : '-',
          'lead': lead,
        },
      );
    }
    // ⚠️ 2026-11-29 事故：这里原来是 `&&`，两个条件必须同时不达标才拒绝。
    //
    // 真机日志 17:24:57：
    //   MATCH HIT n=1 score=0.3 q=78 o=0 ans=150米以外
    //   → q=78 ≥ 60 满足，`o=0 < 90` 就被短路掉了，直接放行。
    //
    // 后果：一道**选项完全对不上**（o=0）的题，仅凭题干 78 分就把
    // 「150米以外」端给用户 —— 那不是判断题的 A/B 选项，用户无法作答。
    //
    // 正确判据（与候选阶段同一逻辑）：题干和选项是**两个独立证据**，
    // 任一完全不成立就不该出答案。
    //   · 有卷面选项可对照时（probeOptNorm 非空）：oScore 过低（<40）
    //     说明命中的是另一道题，拒绝
    //   · 无卷面选项时（o=0 是「没数据」而非「不匹配」）：只按题干判
    final hasProbeOptions = probeOptNorm.isNotEmpty;
    final optionHopeless =
        !top.isEmpty && hasProbeOptions && top.first.oScore < 40;
    if (top.isEmpty || top.first.qScore < 60 || optionHopeless) {
      QuizDiag.warn(QuizDiagStage.match, '拒绝：低于最终闸门',
          fields: {
            'top': top.length,
            'q': top.isEmpty ? '-' : top.first.qScore,
            'o': top.isEmpty ? '-' : top.first.oScore,
            'hasProbeOpts': hasProbeOptions,
            'optHopeless': optionHopeless,
          });
      return null;
    }
    // 最终闸门：非看图题不得返回「图N」答案（无论有无试捕选项）
    if (!stemLooksImage &&
        !probeImageLike &&
        (_isImageLikeAnswer(top.first.item.correctAnswer) ||
            _isImageLikeOptionSet(top.first.item.options) ||
            _isImageLikeAnswer(
              QuizAnswerAligner.align(
                bankAnswer: top.first.item.correctAnswer,
                bankOptions: top.first.item.options,
                probeOptions: effectiveOptions,
              ).displayAnswer,
            ))) {
      QuizDiag.warn(QuizDiagStage.match, '拒绝：非看图题却命中「图N」答案');
      return null;
    }
    // 卷面文字题却只命中图选题答案（图1/图2）：当作未命中，避免误导
    if (_isImageLikeAnswer(top.first.item.correctAnswer) &&
        (probeTextLike ||
            (!_isImageLikeOptionSet(top.first.item.options) && useOptions))) {
      // keep if bank options themselves are image and probe also image
      if (!(probeImageLike && _isImageLikeOptionSet(top.first.item.options))) {
        if (useOptions && top.first.oScore < 80) {
          QuizDiag.warn(QuizDiagStage.match,
              '拒绝：文字题命中图选答案且选项分偏低',
              fields: {'o': top.first.oScore});
          return null;
        }
      }
    }

    final mapped = top
        .map((entry) {
          final item = entry.item;
          final alignment = QuizAnswerAligner.align(
            bankAnswer: item.correctAnswer,
            bankOptions: item.options,
            probeOptions: effectiveOptions,
          );
          // 对齐结果仍是图N且卷面非看图：丢弃
          if (!stemLooksImage &&
              !probeImageLike &&
              _isImageLikeAnswer(alignment.displayAnswer)) {
            return null;
          }
          // 选项集完整且唯一命中：4 个选项全被 OCR 抓到、并与题库 100% 一致，
          // 这是比题干相似度更强的确定性证据。此前仍走 55/45 加权 × 对齐折扣，
          // 题干只要被 OCR 噪声污染一点就跌破 0.70，唯一正确答案也被打回
          // 「请人工确认」（真机：匝道开什么灯，唯一候选「左转向灯」仍要人工确认）。
          final exactUniqueMatch = hasExactCompleteVariant && selected.length == 1;
          var adjustedScore = useOptions
              ? (entry.score * alignment.confidenceFactor).round().clamp(0, 100)
              : entry.score;
          // 完全命中且唯一时抬到确定性分数，但不要压低本来已满分的匹配。
          if (exactUniqueMatch && adjustedScore < 95) {
            adjustedScore = 95;
          }
          // 答案仍是「图N」且卷面是文字题：强制降置信
          if (_isImageLikeAnswer(alignment.displayAnswer) && probeTextLike) {
            adjustedScore = min(adjustedScore, 40);
          }
          if (!useOptions &&
              (_isImageLikeAnswer(alignment.displayAnswer) ||
                  _isImageLikeOptionSet(item.options))) {
            adjustedScore = min(adjustedScore, 40);
          }
          final displayAnswer = alignment.displayAnswer.isNotEmpty
              ? alignment.displayAnswer
              : item.correctAnswer;
          // correctAnswer 存裸答案（不含 A/B/C 字母前缀），供 UI 首行直接展示；
          // 带字母前缀的对齐详情保留在 text 中。对齐命中时用 probeOption（裸选项正文），
          // 未对齐 (bank_raw) 时退回题库原文。
          final bareAnswer = alignment.probeOption.trim().isNotEmpty
              ? alignment.probeOption.trim()
              : (item.correctAnswer.trim().isNotEmpty
                    ? item.correctAnswer.trim()
                    : displayAnswer);
          final formatted = _formatBankAnswer(
            item,
            adjustedScore,
            questionScore: entry.qScore,
            optionsScore: entry.oScore,
            hasProbeOptions: useOptions,
            optionTieBreak: useOptions,
            displayAnswer: displayAnswer,
            aligned: alignment.aligned,
            alignmentMethod: alignment.method,
          );
          return QuizAnswer(
            text: formatted,
            confidence: adjustedScore / 100,
            source: '本地题库',
            options: effectiveOptions.isNotEmpty
                ? effectiveOptions
                : item.options,
            correctAnswer: bareAnswer,
            analysis: item.analysis,
            imageUrl: item.imageUrl,
            alignedToProbe: alignment.aligned,
            alignmentMethod: alignment.method,
            imageMatchHint: imageMatchHint,
          );
        })
        .whereType<QuizAnswer>()
        .toList();
    if (mapped.isEmpty) return null;
    // 命中现场：这条日志和上面的「拒绝」日志成对出现，一眼能看出
    // 这一题是「根本没进到打分」还是「打分后被某个闸门拒了」。
    //
    // ⚠️ 2026-11-29 事故后的加强：用户报「助手给了相反答案」时，
    // 原日志只有 n/score，**查不出它到底命中了题库里哪一条**，
    // 也无法判断是「命中错题」还是「命中对题但答案被显示翻面」。
    // 现在把命中条目的 qid、题干匹配分 q、选项分 o、答案原文都记上。
    QuizDiag.log(
      QuizDiagStage.match,
      'HIT',
      fields: {
        'n': mapped.length,
        'score': mapped.first.confidence,
        'qid': top.first.item.id,
        'q': top.first.qScore,
        'o': top.first.oScore,
        'ans': mapped.first.correctAnswer.isEmpty
            ? '(空)'
            : mapped.first.correctAnswer,
      },
    );
    return mapped;
  }

  int _dHashSimilarity(String? probeHash, String? bankHash) {
    final probe = probeHash?.trim().toLowerCase() ?? '';
    final bank = bankHash?.trim().toLowerCase() ?? '';
    // Android 原生当前产出 64 bit / 16 个十六进制字符；格式不完整时不参与排序。
    if (!RegExp(r'^[0-9a-f]{16}$').hasMatch(probe) ||
        !RegExp(r'^[0-9a-f]{16}$').hasMatch(bank)) {
      return -1;
    }
    var distance = 0;
    for (var i = 0; i < probe.length; i++) {
      final diff =
          int.parse(probe[i], radix: 16) ^ int.parse(bank[i], radix: 16);
      distance += diff.bitLength == 0 ? 0 : _popCount(diff);
    }
    return 64 - distance;
  }

  /// B1: 优先用题图区域 hash（imageRegionHash）比对；存量题回退到整题 hash。
  ///
  /// 探针（probe）来自独立框选的题图区域，精度远高于整题截图。
  /// 只要题库侧有 imageRegionHash，就只比 region；
  /// 若题库侧只有旧的整题 hash，则回退，但分数最高只取 imageScore 的 80%
  /// （打折反映整块 dHash 区分度较低，避免用低质量分数压掉文字匹配结果）。
  /// C2: 题图消歧失败时列出竞争候选的答案，让用户能自己核对选哪个。
  /// 只在候选答案确实不同时才有意义——答案一样的话选哪个都对，不必打扰用户。
  String _competingAnswerSummary(
    List<
      ({
        QuizBankItem item,
        int score,
        int qScore,
        int oScore,
        int shapeBonus,
        int imageScore,
      })
    >
    scored,
  ) {
    final seen = <String>{};
    final answers = <String>[];
    for (final entry in scored.take(4)) {
      final answer = entry.item.correctAnswer.trim();
      if (answer.isEmpty) continue;
      final key = QuizBankTextNormalizer.normalizeOption(answer);
      if (key.isEmpty || !seen.add(key)) continue;
      answers.add(answer.length > 24 ? '${answer.substring(0, 24)}…' : answer);
    }
    // 全部候选答案一致：无需让用户选择。
    if (answers.length < 2) return '';
    return '候选答案：${answers.join(' / ')}';
  }

  int _bestImageScore(String? probeHash, QuizBankItem item) {
    if (!_isValidDHash(probeHash)) return -1;
    final regionScore = _dHashSimilarity(probeHash, item.imageRegionHash);
    if (regionScore >= 0) return (regionScore * 100 / 64).round();
    return -1;
  }

  bool _isValidDHash(String? value) =>
      RegExp(r'^[0-9a-f]{16}$').hasMatch(value?.trim().toLowerCase() ?? '');

  int _popCount(int value) {
    var n = value;
    var count = 0;
    while (n != 0) {
      count += n & 1;
      n >>= 1;
    }
    return count;
  }

  bool _stemLooksLikeImageQuestion(String raw) {
    final t = raw.replaceAll(RegExp(r'\s+'), '');
    if (t.isEmpty) return false;
    return t.contains('如图') ||
        t.contains('见图') ||
        t.contains('下图') ||
        t.contains('上图') ||
        t.contains('图中') ||
        t.contains('图片') ||
        RegExp(r'图\d').hasMatch(t);
  }

  bool _isImageLikeOption(String raw) => QuizTextMetrics.isImageLikeOption(raw);

  bool _isImageLikeAnswer(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return false;
    final n = QuizBankTextNormalizer.normalizeOption(
      t.replaceFirst(RegExp(r'^[A-Ha-h][.、．:：)\s]*'), ''),
    );
    return _isImageLikeOption(n) ||
        RegExp(r'^[答案：:\s]*[A-Ha-h][.、．:：)\s]*图\s*\d+').hasMatch(t);
  }

  bool _isImageLikeOptionSet(List<String> options) =>
      QuizTextMetrics.isImageLikeOptionSet(options);

  bool _isTextLikeOptionSet(List<String> options) {
    final cleaned = options
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (cleaned.length < 2) return false;
    if (_isImageLikeOptionSet(cleaned)) return false;
    final avgLen =
        cleaned
            .map((e) => QuizBankTextNormalizer.normalizeOption(e).length)
            .fold<int>(0, (a, b) => a + b) /
        cleaned.length;
    return avgLen >= 6;
  }

  bool _optionShapeConflict(
    bool probeImageLike,
    bool probeTextLike,
    List<String> bankOptions,
  ) {
    if (bankOptions.isEmpty) return false;
    final bankImage = _isImageLikeOptionSet(bankOptions);
    final bankText = _isTextLikeOptionSet(bankOptions);
    if (probeTextLike && bankImage) return true;
    if (probeImageLike && bankText) return true;
    return false;
  }

  int _questionScore(String hay, String target) {
    if (hay == target) return 100;
    if (target.contains(hay) || hay.contains(target)) {
      final shorter = min(hay.length, target.length);
      final longer = max(hay.length, target.length);
      if (longer == 0) return 0;
      final ratio = shorter / longer;

      // ⚠️ 2026-11-29 事故：原公式 `72 + ratio * 24` 下限 72，
      // 只要两段题干有**任何**包含关系就几乎必然 ≥72 分，直接越过
      // `qScore >= 60` 的候选闸门。真机后果：
      //   读屏只抓到题干前半截「已持有小型自动挡汽车驾驶证的」（15 字），
      //   对完整题干（37 字）得 81 分 → 判为确定命中。
      //   而当时真正该命中的是另一条答案相反的同域题，用户照错误答案作答。
      //
      // 正确做法：分数必须**主要由覆盖率决定**，包含关系只给一点加成，
      // 不能一包含就保底及格。覆盖率 < 50% 时明确判为不够格（返回 0），
      // 让它在候选阶段就被排除，而不是靠后面的闸门补救。
      //
      // 参数依据（真机形态）：
      //   · 只丢尾部几个字（覆盖 ≥ 80%）→ 应继续命中（OCR 常态）
      //   · 只读到前半句（覆盖 ~40%）  → 不该当命中
      if (ratio < 0.5) return 0;
      // 50%~100% 区间线性给分：50%→60 分（刚好够候选门槛，留待选项分确认），
      // 100%→98 分。不直接给 100：完全相同已在函数开头返回 100，
      // 这里都是「不完全相同」的情况，留 2 分余量。
      return (60 + (ratio - 0.5) * 76).round().clamp(0, 98);
    }
    return _similarityScore(hay, target);
  }

  /// 单测接缝：直接验题干打分（2026-11-29 事故定位用）。
  @visibleForTesting
  int debugQuestionScore(String hay, String target) =>
      _questionScore(hay, target);

  /// 单测接缝：判断题答案空间判定。
  @visibleForTesting
  bool debugIsJudgementAnswer(String answer) => _isJudgementAnswer(answer);

  /// 单测接缝：单选题答案是否落在卷面选项内（可作答）。
  ///
  /// 2026-12-01 真机 12:20「选项没有这个答案」的护栏判据。
  @visibleForTesting
  bool debugAnswerFitsProbeOptions(String answer, List<String> probeOptions) {
    final item = QuizBankItem(
      id: 'probe',
      question: '',
      type: QuizQuestionType.singleChoice,
      options: probeOptions,
      correctAnswer: answer,
    );
    return _answerUsableForSingleChoice(item, probeOptions);
  }

  /// 单测接缝：生成「答案互斥拒绝」文案，验证判断题/看图题措辞不同。
  ///
  /// 真机 19:01：判断题也被说成「题库未存题图，请对照题图作答」，而判断题
  /// 根本没有题图 —— 这条接缝让措辞差异能被单测钉住。
  @visibleForTesting
  String debugConflictingAnswersText({
    required String stem,
    required List<QuizBankItem> items,
    required List<String> probeOptions,
  }) {
    final answers = <String>{};
    for (final it in items) {
      if (QuizBankQualitySummary.normalizeStem(it.question) !=
          QuizBankQualitySummary.normalizeStem(stem)) {
        continue;
      }
      final a = it.correctAnswer.trim();
      if (a.isNotEmpty) answers.add(a);
    }
    final judgementOnly = probeOptions.isNotEmpty
        ? _isJudgementOptionSet(probeOptions)
        : answers.every(_isJudgementAnswer);
    return judgementOnly
        ? '题库里录了 ${answers.length} 条相反的答案\n'
            '判断题只有「正确/错误」，是题库数据冲突\n'
            '不怪你，正在改问 AI'
        : '题库里有 ${answers.length} 条互斥答案\n'
            '题干和选项都一样，靠文字分不出对错\n'
            '需要看原题的图才能定';
  }

  /// 卷面选项是否是判断题形态：恰好两项且都在「正确/错误」封闭集里。
  ///
  /// 判断题的答案空间是封闭的两个值，因此可以据此硬性判断
  /// 「某条题库命中是否可能属于本题」—— 答案不在这两个值里就一定串题了。
  static bool _isJudgementOptionSet(List<String> options) {
    final norm = options
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((e) => e.isNotEmpty)
        .toList();
    if (norm.length != 2) return false;
    const judgement = {'正确', '错误'};
    return norm.every(judgement.contains);
  }

  /// 单个答案值是否是判断题的答案空间（正确/错误/对/错/A/B）。
  ///
  /// 用途：卷面选项没读到（`probeOptions` 为空）时，仍要能判断「这组互斥答案
  /// 是不是判断题的冲突」。真机 19:01 那张截图就是这种情况 —— 悬浮窗对一道
  /// 判断题说「题库未存题图，请对照题图作答」，而判断题没有题图。
  static bool _isJudgementAnswer(String answer) {
    final a = QuizBankTextNormalizer.normalizeOption(answer)
        .replaceAll(RegExp(r'^[A-DＡ-Ｄ][.、．:：]?\s*'), '')
        .trim();
    if (a.isEmpty) return false;
    return const {'正确', '错误', '对', '错'}.contains(a);
  }

  /// 题库命中的答案是否可能落在卷面选项集里。
  ///
  /// 用在「卷面是判断题」的场景：判断题只能答「正确」或「错误」，
  /// 若题库命中的答案（如问答题的「150米以外」）不在这两者之中，
  /// 说明匹配串到了**题型不同的题**上，必须丢弃 ——
  /// 否则悬浮窗会端出一句用户无法在 A/B 里作答的话。
  ///
  /// 真机事故（2026-11-29 16:55）：
  ///   卷面判断题「…应在距离对向来车150米内将远光灯改为近光灯。」A正确 B错误
  ///   命中问答题「…距离对向来车多远将远光灯改用近光灯？」答案「150米以外」
  ///   → 悬浮窗显示「候选1：150米以外」，用户无从下手。

  /// 单选题的答案是否**能被用户作答**（要么在卷面选项里，要么能经对齐器映射过去）。
  ///
  /// ⚠️ 2026-12-01 真机 12:20（用户原话「选项没有这个答案」）：
  ///
  ///   卷面：申请人办理机动车登记…应（ ）办理登记手续
  ///         A 1个月内 / B 隔天 / C 当场 / D 1周内
  ///   悬浮窗：答案：三日            ← 上一道题（临时号牌几日作废）的答案
  ///
  /// 单选题此前**完全没有越界守卫**（只有判断题有 `_answerFitsProbeOptions`），
  /// 于是任何「题干勉强相似、答案却是另一种表述」的命中都能直接上屏。
  ///
  /// 判据比判断题宽一档，因为单选题选项常被 OCR 截断或带噪声：
  ///   · 答案（归一化后）直接命中卷面某个选项 → 可用；
  ///   · 答案是字母 A/B/C/D → 交给对齐器，能定位到卷面选项即可用；
  ///   · 答案在**题库自己的选项**里 → 可用（题库选项顺序可能与卷面不同，
  ///     由 `QuizAnswerAligner` 按内容映射；这里只做「这是不是一个选项值」的筛）。
  /// 都不满足 ⇒ 用户无论如何都选不出来，必须丢弃。
  static bool _answerUsableForSingleChoice(
    QuizBankItem item,
    List<String> probeOptions,
  ) {
    final rawAnswer = item.correctAnswer.trim();
    if (rawAnswer.isEmpty) return false;
    final answer = QuizBankTextNormalizer.normalizeOption(rawAnswer);
    final probeNorm = probeOptions
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((e) => e.isNotEmpty)
        .toList();
    if (probeNorm.isEmpty) return true; // 无卷面证据，交由后续闸门
    if (probeNorm.contains(answer)) return true;

    // 字母答案：能否映射到卷面选项
    if (RegExp(r'^[A-Da-d]$').hasMatch(rawAnswer)) {
      final alignment = QuizAnswerAligner.align(
        bankAnswer: rawAnswer,
        bankOptions: item.options,
        probeOptions: probeOptions,
      );
      if (alignment.probeOption.trim().isNotEmpty) return true;
      // ⚠️ 2026-12-01：题库里存在「答案是字母、但题库没存选项」的条目
      // （服务端 3616 条实测 3 条：ans=C/D 而 options 只有 2~3 项或与字母错位）。
      // 这种条目本来就无法校验 —— 它没有可越界的依据，不该被这条守卫判死。
      // 交给后续字母→选项对齐与展示层兜（真正错答的案例是「答案是一个
      // 卷面选项里不存在的文字」，不是字母）。
      if (item.options.length < rawAnswer.codeUnitAt(0) - 64) return true;
      return false;
    }

    // 答案至少要是「题库自己列出的某个选项值」，否则它是问答题式描述而非选项答案
    final bankNorm = item.options
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((e) => e.isNotEmpty)
        .toList();
    if (bankNorm.contains(answer)) return true;

    return false;
  }

  static bool _answerFitsProbeOptions(
    QuizBankItem item,
    List<String> probeOptions,
  ) {
    final rawAnswer = item.correctAnswer.trim();
    if (rawAnswer.isEmpty) return false;
    final answer = QuizBankTextNormalizer.normalizeOption(rawAnswer);
    final probeNorm = probeOptions
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((e) => e.isNotEmpty)
        .toList();
    if (probeNorm.isEmpty) return true; // 没有卷面证据时不做限制，交由后续闸门

    // ⚠️ 2026-11-29 事故修正：答案可能存成**字母**（A/B/C/D）而不是选项文字。
    //
    // 真机 17:46:35 日志：
    //   丢弃：判断题卷面命中非判断答案（题型串台） qid=quiz_0045aa20dd4f ans=A q=100
    // 这条被打上「题型串台」，但 q=100 说明**题干逐字相同**，它正是同一道题，
    // 只是答案存成了字母 A。我的闸门把它当成「答案是问答题那种描述」误杀了。
    //
    // 题库里确实存在这种存法（服务端 3616 条中 3 条答案是字母）。
    // 字母答案能否用，取决于它指向的选项文字是否落在卷面选项集里 ——
    // 交给 QuizAnswerAligner 判断，它有完整的字母→选项映射逻辑。
    final letterMatch = RegExp(r'^[A-Da-d]$').firstMatch(rawAnswer);
    if (letterMatch != null) {
      final alignment = QuizAnswerAligner.align(
        bankAnswer: rawAnswer,
        bankOptions: item.options,
        probeOptions: probeOptions,
      );
      // 只有真的定位到试卷选项（probeOption 非空）才放行；
      // 定位不到说明字母指向的选项与卷面不同构，仍按串台处理。
      return alignment.probeOption.trim().isNotEmpty;
    }

    if (probeNorm.contains(answer)) return true;

    // 答案在题库自己的选项里、且与卷面同构（都是判断题）→ 允许，
    // 此时对齐器会按内容映射；这条分支同时兜住「题库选项顺序与卷面不同」。
    final bankNorm = item.options
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((e) => e.isNotEmpty)
        .toList();
    if (bankNorm.contains(answer)) {
      // 题库答案落在题库选项内：只要题库也是判断题形态，就能安全对齐。
      return _isJudgementOptionSet(item.options);
    }
    return false;
  }

  /// 试捕选项 vs 题库选项：交集占比 + 逐项最优相似度。
  int _optionsScore(Set<String> probeNorm, List<String> bankOptions) {
    if (probeNorm.isEmpty) return 0;
    final bankNorm = bankOptions
        .map(QuizBankTextNormalizer.normalizeOption)
        .where((e) => e.isNotEmpty)
        .toList();
    if (bankNorm.isEmpty) return 0;

    // 图选题 vs 文字题：直接 0 分，避免字符级噪声凑分
    if (_isImageLikeOptionSet(bankOptions) &&
        probeNorm.every((e) => !_isImageLikeOption(e))) {
      return 0;
    }
    if (!_isImageLikeOptionSet(bankOptions) &&
        probeNorm.every(_isImageLikeOption)) {
      return 0;
    }

    final bankSet = bankNorm.toSet();
    final inter = probeNorm.intersection(bankSet).length;
    final exactRatio = inter / max(probeNorm.length, bankSet.length);
    final exactScore = (exactRatio * 100).round();

    var softSum = 0;
    for (final p in probeNorm) {
      var best = 0;
      for (final b in bankNorm) {
        final s = _similarityScore(p, b);
        if (s > best) best = s;
      }
      softSum += best;
    }
    final softScore = softSum ~/ probeNorm.length;

    if (probeNorm.length == bankSet.length && inter == probeNorm.length) {
      return 100;
    }
    return max(exactScore, softScore);
  }

  String _formatBankAnswer(
    QuizBankItem item,
    int score, {
    int questionScore = 0,
    int optionsScore = 0,
    bool hasProbeOptions = false,
    bool optionTieBreak = false,
    String displayAnswer = '',
    bool aligned = true,
    String alignmentMethod = '',
  }) {
    final answerText = displayAnswer.trim().isNotEmpty
        ? displayAnswer.trim()
        : _resolveCorrectAnswerText(item);
    final simLine = optionTieBreak
        ? '相似度：$score%（题干优先 · 选项决胜 $optionsScore%）'
        : hasProbeOptions
        ? '相似度：$score%（题干$questionScore%）'
        : '相似度：$score%';
    final alignLine = !aligned && hasProbeOptions
        ? '对齐：未匹配到卷面选项（题库原文）'
        : (aligned &&
              (alignmentMethod == 'synonym' || alignmentMethod == 'similarity'))
        ? '对齐：已映射到卷面选项'
        : null;
    final lines = <String>[
      '匹配题目：${item.question}',
      if (answerText.isNotEmpty) '答案：$answerText',
      if (item.options.isNotEmpty) '选项：\n${item.options.join('\n')}',
      if ((item.analysis ?? '').trim().isNotEmpty) '解析：${item.analysis}',
      ?alignLine,
      simLine,
    ];
    return lines.join('\n');
  }

  String _resolveCorrectAnswerText(QuizBankItem item) {
    final alignment = QuizAnswerAligner.align(
      bankAnswer: item.correctAnswer,
      bankOptions: item.options,
    );
    if (alignment.displayAnswer.isNotEmpty) return alignment.displayAnswer;
    return item.correctAnswer.trim();
  }

  /// 引擎相似度：字符集合限幅 72（比对齐器严 —— 这里没有选项对齐兜底，
  /// 通用词重叠容易把不相关的题抬过阈值）。
  /// 实现收到 [QuizTextMetrics]（审计 P1-4：原为两份逐字重复的实现）。
  int _similarityScore(String a, String b) => QuizTextMetrics.similarityPercent(
        a,
        b,
        jaccardCap: 72,
        exactShortcut: false,
      );


  /// 外部「AI 读屏」的**默认**模型名（`config.apiModel` 为空时用它）。
  ///
  /// ## 为什么从 `deepseek` 改掉（2026-11-17）
  ///
  /// 旧值 `deepseek` 是 NewAPI 渠道（`newapi.hpa888.top/v1`）时代的产物 ——
  /// 那个渠道用渠道名掩盖真实上游，所以写 `deepseek` 能通。
  /// 2026-10-10 上游切到 flr 后：
  ///   - **平台代理档**没事：服务端用后台配置的 `provider.model` 强制覆盖；
  ///   - **手填 key 直连档一直坏着**：客户端发 `model: deepseek`，而 flr 的
  ///     模型清单里没有这个名字 ⇒ 直连用户每次都是「模型不存在」。
  ///
  /// 现在默认填 flr 上实测可识图、又快又免费的那个（`qodercn/qfmodel`，
  /// 2026-11-17 实测 1.7s 正确读出一道识别题）；用户自己的通道用别的模型
  /// 时可在设置里改 `apiModel` —— 直连档的模型名不该由客户端写死。
  static const String defaultVisionModel = 'qodercn/qfmodel';

  /// 兼容旧引用（等同 [defaultVisionModel]）。
  ///
  /// ⚠️ 新代码不要再用它取「实际要发的模型」—— 请用 [visionModelFor]，
  /// 那个会读用户在设置里填的值。
  static const String visionModel = defaultVisionModel;
  /// 实测（2026-09-13，NewAPI 渠道 `deepseek`）模型输出形态不稳定，
  /// 三种都出现：纯 JSON / ```json 围栏 / Markdown 散文后跟 JSON，
  /// 解析器对全兼容；**提取不到一律返回 null**（不编造答案）。

  /// 方案丙提示词：要求模型**独立作答**，明确禁止参考界面上已选的答案。
  ///
  /// 为什么必须写死这段约束：截图里往往带着用户已选的选项（对勾/高亮），
  /// 模型天然倾向「复述界面」。实测（2026-09-13）两题上模型确实给出了
  /// 独立判断（confidence 0.98/0.9），但**尚无「用户选错」的反例证伪**，
  /// 因此这里用最强约束把「照抄界面」的道路堵死。
  static const String visionPrompt = '你是机动车驾驶人考试（科目一/科目四）答题专家。\n'
      '\n'
      '请阅读这张手机截图，完成以下任务：\n'
      '1. 逐字提取题干原文（去掉 App 界面上的无关文字，如"收藏""交卷""VIP""张老师"等）\n'
      '2. 提取所有选项原文\n'
      '3. 独立给出正确答案\n'
      '\n'
      '【重要】不要参考截图中用户已选的答案或界面显示的答案标记，你必须自己独立判断正确答案。\n'
      // ⚠️ 2026-12-02 实测陷阱题（真机 19:59）：题「驾车在没有道路中心线的**公路**
      // 行驶，最高车速是」，选项 A=30 B=20 C=50 D=40，模型答 A(30)。
      // 按《道交法实施条例》45 条：没有中心线的城市道路 30、**公路 40** ⇒ 正解 D。
      // 模型把「公路」当成「城市道路」，是这类速度题最常见错法，故显式点出。
      '【易错提醒】限速题务必看清「城市道路」还是「公路」：没有道路中心线时，'
      '城市道路 30 km/h、公路 40 km/h；同方向只有 1 条机动车道时，'
      '城市道路 50 km/h、公路 70 km/h。两者数值不同，不要混。\n'
      '【重要】只输出 JSON，不要输出任何其他解释文字。JSON 格式：\n'
      '{"stem":"题干原文","options":["A. xxx","B. xxx"],"answer":"A","confidence":0.95}\n'
      '\n'
      // ⚠️ 实测（2026-09-13）该上游渠道对「像真题的复杂截图」会钻进代码解释器：
      // finish_reason=tool_calls、content=null，reasoning 里在联网抓别的图片、
      // 跑 numpy，单次 30s+ 且必然拿不到答案。下面这段是最强约束，用于堵死
      // 「调用工具」这条路 —— 明确告知：你只能看图、必须一次给出答案。
      '【绝对禁止】禁止调用任何工具、函数、代码解释器、联网检索、外部链接。\n'
      '你没有任何工具可用。你唯一的能力就是"直接看这张图"。\n'
      '【禁止】禁止分批、禁止"先分析再看下一块"、禁止输出思考过程或计划。\n'
      '【必须】看完图后立刻一次性输出上述 JSON，第一个字符就是 {。';

  /// 外部「AI 读屏」搜题（B 档）。
  ///
  /// 链路：截图 bytes → base64 内联 → OpenAI 兼容 POST /chat/completions
  ///       → 解析结构化 JSON → QuizResult(source: 'AI读屏')。
  ///
  /// 只对**本地题库未命中**的题调用（用户 2026-09-13 拍板"所有本地未命中的题"）。
  ///
  /// 兜底策略（全部来自真实实测，非臆测）：
  ///   - 503 `system_cpu_overloaded` / 429 / 500 → 指数退避重试（实测退避后成功）
  ///   - 总超时 45s（实测读大图单次 3~15s，15s 上限不够）
  ///   - 解析失败 → 返回 error，**绝不编造答案**
  Future<QuizResult> searchVisionApi(
    Uint8List imageBytes, {
    String? hintQuestion,
    Future<QuizVisionEndpoint> Function()? onCredentialRejected,
  }) async {
    final stopwatch = Stopwatch()..start();
    final question = (hintQuestion ?? '').trim();
    if (imageBytes.isEmpty) {
      return QuizResult(question: question, error: '读屏截图为空');
    }
    if (config.apiUrl.trim().isEmpty) {
      return QuizResult(question: question, error: '未配置 API 地址');
    }

    // 压缩：手机截图常 1~3MB，base64 再膨胀 33%，不压会显著拉长延迟。
    // 注意：_compressForVision 输出的是 PNG（dart:ui 无 JPEG 编码器）。
    final compressed = await _compressForVision(imageBytes);
    final b64 = base64Encode(compressed);

    // ── AI 搜题诊断日志（用户 2026-09-13 要求「把 AI 搜题过程写入调试日志，
    //    我分析一下」）。落在 LogChannel.quiz，可在 抽屉→更多→调试日志→题库 查。
    //    只记**尺寸/字节数/耗时/结论**，不记图片内容与 API Key，避免泄露。
    final model = visionModelFor(config);
    final tag = 'VISION#${DateTime.now().millisecondsSinceEpoch % 100000}';
    _visionLog(
      '$tag ▶ 开始 model=$model '
      '原图=${imageBytes.length}B 压缩后=${compressed.length}B '
      'b64=${b64.length}B prompt=${visionPrompt.length}字',
    );
    // AI 作答过程（用户要求「ai回答时在答题悬浮窗下面显示作答过程」）。
    // 只推送可核对的阶段事实（压缩比/尝试次数/耗时/结论），不推模型思维链原文：
    // 上游 reasoning 是英文且常夹带无关检索，直接展示会误导用户。
    final proc = <String>[];
    // 过程区块每行都会让原生悬浮窗整块重绘；连续推 4~6 次在真机上就是「闪」。
    // 合并规则见 QuizProcThrottle（内容去重 + 250ms 窗口，终态 force 必推）。
    final procThrottle = QuizProcThrottle();
    void pushProc({bool force = false}) {
      final text = proc.join('\n');
      if (!procThrottle.shouldPush(text, force: force)) return;
      AiProcessBridge.push(text);
    }

    // 端点与代理模式判定放在进度推送之前：进度文案要用到 viaProxy。
    final base = config.apiUrl.trim().replaceAll(RegExp(r'/+$'), '');
    // ⚠️ 2026-12-01 真机 18:13:54：
    //   VISION#24028 ✖ 异常 0ms: Invalid argument(s): No host specified in URI /chat/completions
    //   VISION#34677 ⚠ 代理 401（登录档）→ 尝试降级匿名设备令牌
    //
    // 根因：登录档 401 后降级取匿名档，`resolveAnonymous` 拿不到服务器地址时
    // 返回 `baseUrl = ''` 的 endpoint（`QuizVisionEndpoint.unavailable` 的
    // baseUrl 就是空串）。而循环里的降级分支**只判 `!fallback.isUnavailable`**
    // 就直接拼 `$base/chat/completions` —— 空的 base 拼出来是 `/chat/completions`，
    // 没有 host，Dart 的 HttpClient 直接抛 Invalid argument。
    //
    // 这既是**误报**（用户看到的是「读屏请求异常」，看不出真实原因是
    // 「拿不到服务器地址」），又白烧一次 10 秒重试窗口。
    //
    // 修法：进入网络循环前就校验 base 必须是**带 host 的绝对 URI**。
    // 不合格就立刻返回一句能指导用户的话，不发任何请求。
    Uri? initialUri;
    final uriParseError = visionBaseRejection(base);
    if (uriParseError != null) {
      _visionLog('$tag ✖ 端点地址无效：$uriParseError base="$base"', warn: true);
      return const QuizResult(question: '', answers: []).copyWith(error: uriParseError);
    }
    initialUri = Uri.parse('$base/chat/completions');
    var uri = initialUri;
    // 可变 Bearer：登录档 401 降级到匿名档时会换掉（见循环内降级分支）。
    var bearer = config.apiKey.trim();
    var authFallbackTried = false;
    // 代理模式判定：base 指向平台 /api/quiz/vision 时 401/403/429 语义不同
    // （session 过期 / 代理未开 / 日限额），文案走 visionHttpErrorText 代理分支。
    final viaProxy = base.contains(QuizVisionEndpoint.proxyPathSegment);

    proc.add('① 读屏截图 ${imageBytes.length ~/ 1024}KB → 压缩至 '
        '${compressed.length ~/ 1024}KB');
    // 代理档的 model 会被**服务端**覆盖（后台 /admin/quiz-vision/model 决定），
    // 这里如实说明，别让用户以为客户端说了算。
    proc.add(viaProxy
        ? '② 提交模型（代理档，实际由后台指定）'
        : '② 提交模型 $model（禁工具直答）');
    pushProc();
    final body = jsonEncode({
      'model': model,
      'messages': [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': visionPrompt},
            {
              'type': 'image_url',
              'image_url': {'url': 'data:image/png;base64,$b64'},
            },
          ],
        },
      ],
      // ⚠️ 2026-12-02 真机 `finish=length` 复发的关键修复。
      //
      // 现场（1.21.89+446，20:55）：
      //   ← HTTP200 13933ms finish=length content=空 reasoning=3961字
      //     tokens(p=753, c=1200)
      //
      // 读法：模型把 **1200 个输出 token 全烧在思维链上**（reasoning 3961 字），
      // 正文一个字都没轮上就撞到 max_tokens 天花板（finish=length），
      // 于是 content 为空 ⇒ 解析不出 JSON ⇒ 读屏失败。
      //
      // 这不是网络问题、也不是模型不会做题 —— 是**预算被推理吃干**。
      // 同日另一题（20:55:21）reasoning 也到了 3961 字，几乎一模一样。
      //
      // 之前 `enable_thinking:false` / `tool_choice:none` 都试过，该渠道**忽略**；
      // 唯一可靠的杠杆就是给够额度。visionPrompt 要求的 JSON 本身只有 ~60 token，
      // 但推理动辄 3000+ 字（≈2000+ token），所以 1200 明显不够。
      //
      // 取 4000：实测 reasoning 高峰 ~3961 字（中文约 1.5 字/token ⇒ ~2600 token），
      // 加正文 60 token 也还剩余量；同时不至于让失控推理跑太久（仍有 45s 硬顶兜着）。
      //
      // ⚠️ 别为了"省额度"把它调回 1200 —— 那会直接让 thinking 型渠道全面失败。
      'max_tokens': 4000,
      'temperature': 0,
      // ⚠️ 实测（2026-09-13）：关思考的参数被该渠道忽略，真正有效的是
      // tool_choice=none —— 从 API 层直接禁止工具调用，比提示词约束更硬。
      // 未注册工具的渠道会忽略该字段，不影响既有行为。
      'tool_choice': 'none',
      'parallel_tool_calls': false,
      'enable_thinking': false,
      'chat_template_kwargs': {'thinking': false},
    });

    // 指数退避：实测 503 会连续命中数次。
    //
    // ⚠️ 2026-11-29：原为 [2000, 5000, 10000, 15000]（总和 32s）。45s 硬顶里
    // 只剩 45-32 = **13s** 给最后一次请求，而后端**单次**上游预算就有 35s
    // （后台 `quizVisionUpstreamBudgetSeconds`，刻意小于客户端硬顶，
    // 免得客户端已经放弃、后端还在跑并照旧扣额度）。13s < 35s ⇒ 第 5 次尝试
    // 必然超时，唯一效果是让用户白等 15s 才看到同一句失败。
    //
    // 口径：**退避总和 ≤ engineHard - 后端单次预算 = 45 - 35 = 10s**，
    // 否则最后一次重试注定被掐。取 [1000, 3000, 6000] = 10s，正好留满 35s。
    // 退避变短不会更吵上游：上游要的是「别立刻重打」，1s/3s/6s 已足够错开。
    const backoffsMs = [1000, 3000, 6000];
    const hardTimeout = QuizVisionTimeouts.engineHard;
    Object? lastError;
    var lastAuthFlaky = false; // 401/403「渠道鉴权不稳」标志（循环内赋值，循环后用）
    final stopwatchStart = stopwatch.elapsed;
    for (var attempt = 0; attempt <= backoffsMs.length; attempt++) {
      // ⚠️ 历史坑（用户 2026-09-13 报障「AI 搜题几分钟没反应」的根因）：
      // 旧代码只在这里检查 elapsed，而下面 `.timeout(hardTimeout)` 是**每次**
      // 都重新起算 45 秒 —— 最坏情况 5 次尝试 = 45×5 + 退避(2+5+10+15) ≈ 257 秒
      // （4 分钟以上），用户看到的就是「一直转没反应」。
      // 现改为按**剩余预算**签发单次超时：总时长硬封顶 45 秒。
      final remaining = hardTimeout - (stopwatch.elapsed - stopwatchStart);
      if (remaining <= Duration.zero) {
        lastError = '读屏超时（已耗时 ${stopwatch.elapsed.inSeconds}s）';
        _visionLog('$tag ✖ 预算耗尽，放弃重试（已 ${stopwatch.elapsed.inSeconds}s）', warn: true);
        break;
      }
      final attemptStart = stopwatch.elapsedMilliseconds;
      _visionLog('$tag → 第${attempt + 1}次请求 剩余预算=${remaining.inSeconds}s');
      proc.add('③ 第${attempt + 1}次请求（预算 ${remaining.inSeconds}s）');
      pushProc();
      try {
        final response = await _http
            .post(
              uri,
              headers: {
                'Content-Type': 'application/json; charset=utf-8',
                if (bearer.isNotEmpty) 'Authorization': 'Bearer $bearer',
                // 让后台读屏日志带上客户端版本：报障时「他装的是哪一版」以前只能猜
                // （2026-11-19 真实教训：用户三次读屏全 200，却无法确认他跑的是不是
                // 已修好 generation 丢弃的那一版）。
                if (QuizEngine.clientVersionTag.isNotEmpty)
                  'X-Box-Version': QuizEngine.clientVersionTag,
              },
              body: body,
            )
            // 单次超时 = 剩余预算，保证「多次重试」不会把总耗时拖成几分钟。
            .timeout(remaining);

        // B1（2026-10-01）：服务端在响应头里回报「今日用量/上限」，交给自检页显示
        // （无论 200 还是 401/429 都记 —— 429 恰好是用户最需要看到额度的时候）。
        QuizVisionUsage.record(response.headers);

        if (response.statusCode == 200) {
          // 显式按 UTF-8 解码：中文题干若走 latin-1 会变乱码。
          final decoded = jsonDecode(utf8.decode(response.bodyBytes));
          final attemptMs = stopwatch.elapsedMilliseconds - attemptStart;
          _visionLog(
            '$tag ← HTTP200 ${attemptMs}ms finish=${_visionFinishReason(decoded)} '
            '${_visionBriefReply(decoded)}',
          );
          final parsed = _parseVisionPayload(decoded);
          if (parsed == null) {
            // ⚠️ 实测（2026-09-13）：该上游渠道对「像真题的复杂截图」会进入
            // 代码解释器循环 —— finish_reason=tool_calls、content=null，
            // reasoning 里在尝试联网取别的图片/跑 numpy，单次耗时 30s 且
            // **必然拿不到 content**。这时给「无法解析」会误导用户反复重试。
            lastError = _isDegenerateVisionResponse(decoded)
                ? 'AI 读图失败（模型未给出答案），可重试或改用手动录入'
                : '读屏返回无法解析';
            AppLogger.instance.logTo(
              LogChannel.quiz,
              'vision parse failed: finish=${_visionFinishReason(decoded)} '
                  '${response.body.length} chars '
                  '${stopwatch.elapsedMilliseconds}ms',
              level: LogLevel.warn,
            );
            break;
          }
          final result = _visionResultToQuizResult(parsed, question);
          if (result == null) {
            // 模型给了 JSON 但里面没有可用 answer → 明确报错，不编造。
            lastError = '读屏未返回答案';
            AppLogger.instance.logTo(
              LogChannel.quiz,
              'vision missing answer field',
              level: LogLevel.warn,
            );
            break;
          }
          AppLogger.instance.logTo(
            LogChannel.quiz,
            'vision ok: answer="${result.answers.first.correctAnswer}" '
                'conf=${result.answers.first.confidence} '
                '${stopwatch.elapsedMilliseconds}ms',
          );
          proc.add('④ 识别成功，用时 ${stopwatch.elapsedMilliseconds}ms');
          pushProc(force: true);
          _visionLog(
            '$tag ✔ 成功 stem="${_truncate(result.question, 40)}" '
            'answer=${result.answers.first.correctAnswer} '
            'conf=${result.answers.first.confidence} '
            '总耗时=${stopwatch.elapsedMilliseconds}ms',
          );
          return result.copyWith(elapsedMs: stopwatch.elapsedMilliseconds);
        }

        // 4xx 鉴权/参数错：只有 401/403（渠道鉴权瞬态抽风）值得重试，
        // 纯参数/内容错（400 等）直接失败。
        // ⚠️ 代理模式例外（2026-09-19 方案 A）：代理的 401/403/429 是确定性
        // 结论（session 过期 / 代理未开 / 日限额），重试 4 次只会白烧 32s
        // 退避预算，让用户多等半分钟才看到同一句话 —— 立即失败。
        if (viaProxy &&
            const {401, 403, 429}.contains(response.statusCode)) {
          // 401 且当前是**登录档**（Bearer = 会话令牌）：降级到匿名设备令牌重试一次。
          // 为什么（2026-10-01 真机事故）：会话有 30 天 TTL，过期后登录档必然 401，
          // 而读屏并不要求登录（匿名档早已上线）。让"登录过期"把读屏整条打死
          // 是设计缺口 —— 用户该看到的是答案，不是"请重新登录"。
          if (response.statusCode == 401 &&
              onCredentialRejected != null &&
              !authFallbackTried) {
            authFallbackTried = true;
            _visionLog('$tag ⚠ 代理 401（登录档）→ 尝试降级匿名设备令牌', warn: true);
            proc.add('③ 登录凭证失效 → 改用匿名设备令牌重试');
            pushProc();
            final fallback = await onCredentialRejected();
            if (!fallback.isUnavailable &&
                fallback.mode == QuizVisionMode.deviceProxy) {
              // ⚠️ 2026-12-01：这里原来**只判 isUnavailable**，直接拼 baseUrl。
              // 但降级路径拿不到服务器地址时 baseUrl 可能是空串 →
              // `/chat/completions` 无 host → 抛 "No host specified in URI"，
              // 用户看到的却是「读屏请求异常」，既误导又白烧重试窗口。
              // 降级目标同样要过绝对 URI 校验。
              final fbBase =
                  fallback.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
              final fbErr = visionBaseRejection(fbBase);
              if (fbErr != null) {
                _visionLog(
                  '$tag ✖ 匿名档端点无效：$fbErr base="$fbBase"',
                  warn: true,
                );
                lastError = fbErr;
                break;
              }
              uri = Uri.parse('$fbBase/chat/completions');
              bearer = fallback.apiKey.trim();
              _visionLog('$tag ↻ 已切匿名档，立即重试（不退避）');
              continue;
            }
            _visionLog('$tag ✖ 匿名降级不可用：${fallback.errorMessage}', warn: true);
            lastError = fallback.errorMessage;
            break;
          }
          lastError = visionHttpErrorText(response.statusCode,
              viaProxy: true, errorCode: visionErrorCodeFrom(response.body));
          _visionLog('$tag ✖ 代理 HTTP${response.statusCode} 确定性失败，不重试',
              warn: true);
          break;
        }
        final retryable =
            const {500, 502, 503, 504, 429, 401, 403}.contains(
              response.statusCode,
            );
        _visionLog(
          '$tag ← HTTP${response.statusCode} '
          '${stopwatch.elapsedMilliseconds - attemptStart}ms body前200=${_truncate(response.body, 200)}',
          warn: true,
        );
        if (!retryable) {
          lastError = visionHttpErrorText(response.statusCode,
              viaProxy: viaProxy,
              errorCode: visionErrorCodeFrom(response.body));
          _visionLog('$tag ✖ HTTP${response.statusCode} 不可重试，直接失败', warn: true);
          break;
        }
        // 401/403 是「渠道鉴权不稳」而非「key 真无效」（同一 key 间歇 200/401）。
        // 全失败后给用户明确提示，避免误以为是题不会。
        lastAuthFlaky = response.statusCode == 401 || response.statusCode == 403;
        lastError = visionHttpErrorText(response.statusCode,
            viaProxy: viaProxy, errorCode: visionErrorCodeFrom(response.body));
        AppLogger.instance.logTo(
          LogChannel.quiz,
          'vision retry: status=${response.statusCode} attempt=$attempt',
          level: LogLevel.warn,
        );
      } catch (e) {
        lastError = '读屏请求异常：$e';
        _visionLog('$tag ✖ 异常 ${stopwatch.elapsedMilliseconds - attemptStart}ms: $e', warn: true);
      }
      if (attempt < backoffsMs.length) {
        await Future<void>.delayed(Duration(milliseconds: backoffsMs[attempt]));
      }
    }

    _visionLog(
      '$tag ■ 失败：${lastError?.toString() ?? '读屏失败'} '
      'authFlaky=${lastAuthFlaky ? 'y' : 'n'} '
      '总耗时=${stopwatch.elapsedMilliseconds}ms',
      warn: true,
    );
    proc.add('✖ 失败：${lastError?.toString() ?? '读屏失败'}'
        '（用时 ${stopwatch.elapsedMilliseconds}ms）');
    pushProc(force: true);
    return QuizResult(
      question: question,
      error: lastError?.toString() ?? '读屏失败',
      elapsedMs: stopwatch.elapsedMilliseconds,
    );
  }

  /// AI 搜题过程日志。统一走 LogChannel.quiz，用户可在
  /// 「抽屉 → 更多 → 调试日志」筛「题库」看到完整链路。
  void _visionLog(String message, {bool warn = false}) {
    AppLogger.instance.logTo(
      LogChannel.quiz,
      message,
      level: warn ? LogLevel.warn : LogLevel.info,
    );
    // 同时进 QuizDiag：自检页「复制结论」只带 QuizDiag 的环形缓冲。
    // 2026-11-19 真机教训：用户三次读屏（12:23:56 / 12:24:45 / 12:24:55）后端全都
    // 200 且返回了带 answer 的 JSON，但自检页里**一行答案侧证据都没有**
    // （那些日志只进了 AppLogger），只能靠猜 —— 定位成本极高。
    QuizDiag.log(
      QuizDiagStage.result,
      '读屏 $message',
      level: warn ? LogLevel.warn : LogLevel.info,
    );
  }

  /// 摘要模型回复，便于日志分析时一眼看出「答空 / 走了工具 / 输出形态」。
  ///
  /// 实测关注三个信号：finish_reason、content 是否为空、是否只有 reasoning。
  /// 只截取前 160 字，避免日志被长文本淹没。
  String _visionBriefReply(Object? decoded) {
    if (decoded is! Map) return 'reply=?';
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return 'choices=空';
    final first = choices.first;
    if (first is! Map) return 'choice0=?';
    final message = first['message'];
    if (message is! Map) return 'message=?';
    final content = message['content'];
    final reasoning = message['reasoning_content'];
    final toolCalls = message['tool_calls'];
    final parts = <String>[];
    parts.add(
      content is String && content.trim().isNotEmpty
          ? 'content="${_truncate(content, 160)}"'
          : 'content=空',
    );
    if (reasoning is String && reasoning.isNotEmpty) {
      parts.add('reasoning=${reasoning.length}字');
    }
    if (toolCalls is List && toolCalls.isNotEmpty) {
      parts.add('tool_calls=${toolCalls.length}个');
    }
    final usage = decoded['usage'];
    if (usage is Map) {
      parts.add(
        'tokens(p=${usage['prompt_tokens']},c=${usage['completion_tokens']})',
      );
    }
    return parts.join(' ');
  }

  String _truncate(String s, int max) {
    final oneLine = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return oneLine.length <= max ? oneLine : '${oneLine.substring(0, max)}…';
  }

  /// 取 choices[0].finish_reason（诊断用，拿不到返回空串）。
  String _visionFinishReason(Object? decoded) {
    if (decoded is! Map) return '';
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return '';
    final first = choices.first;
    if (first is! Map) return '';
    return (first['finish_reason'] ?? '').toString();
  }

  /// 判定「退化响应」：模型没给 content，而是走了工具/代码解释器调用。
  ///
  /// 实测该形态 = `finish_reason: "tool_calls"` 且 `content: null`，
  /// reasoning 里在尝试联网取图/跑 numpy。此形态下重试必然复现，
  /// 只应让上层快速失败，而不是继续耗时间。
  bool _isDegenerateVisionResponse(Object? decoded) {
    if (decoded is! Map) return false;
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return false;
    final first = choices.first;
    if (first is! Map) return false;
    final message = first['message'];
    if (message is! Map) return false;
    final content = message['content'];
    final hasContent = content is String && content.trim().isNotEmpty;
    final toolCalls = message['tool_calls'];
    final hasToolCalls = toolCalls is List && toolCalls.isNotEmpty;
    return !hasContent && hasToolCalls;
  }

  /// 从模型返回体中提取结构化读屏结果。
  ///
  /// 实测模型输出形态不稳定：纯 JSON / ```json 围栏 / Markdown 散文夹 JSON
  /// 三种都出现过，故按「围栏 → 首个 JSON 对象」顺序宽松提取。
  Map<String, dynamic>? _parseVisionPayload(Object? decoded) {
    if (decoded is! Map) return null;
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices.first;
    if (first is! Map) return null;
    final message = first['message'];
    if (message is! Map) return null;
    final content = message['content'];
    // ⚠️ 历史坑（用户 2026-09-13 报障「以前10秒不到可以出，现在半天出不了」的
    // 根因之一）：该上游渠道返回 DeepSeek 推理模型，实测经常
    //   finish_reason=tool_calls 且 content=null，把 JSON 塞在 reasoning_content 里，
    //   reasoning 还带大量思考过程。
    // 旧代码只读 content，一旦为 null 就判定失败 → 触发退避重试 → 每次 30s+，
    // 预算瞬间耗尽，用户看到的就是「转半天出不来」。
    // 现在：content 为空时回落到 reasoning_content，并从中提取 JSON。
    final rawContent = content is String ? content : '';
    final reasoning = (message['reasoning_content'] ?? '').toString();
    final merged = rawContent.trim().isNotEmpty ? rawContent : reasoning;
    if (merged.trim().isEmpty) return null;
    final parsed = parseVisionJson(merged);
    if (parsed != null) return parsed;
    // content 有值但没解析出 JSON 时，再试一次 reasoning（模型嘴里答对了、
    // 正式 content 却给空/散文的情况确实出现过）。
    if (rawContent.trim().isNotEmpty && reasoning.trim().isNotEmpty) {
      return parseVisionJson(reasoning);
    }
    return null;
  }

  /// 把模型 JSON 转成 QuizResult。
  ///
  /// 关键：`stem` 用于回显题干（已验证模型读得准），`answer` 作为正确答案，
  /// `confidence` 透传给 UI 做可信度提示。解析不到 answer 一律返回 null
  /// （上层转成 error），**不得猜测**。
  QuizResult? _visionResultToQuizResult(
    Map<String, dynamic> parsed,
    String fallbackQuestion,
  ) {
    final answer = (parsed['answer'] ?? '').toString().trim();
    if (answer.isEmpty) return null;
    final stem = (parsed['stem'] ?? '').toString().trim();
    final options = <String>[];
    final rawOptions = parsed['options'];
    if (rawOptions is List) {
      for (final o in rawOptions) {
        final t = o.toString().trim();
        if (t.isNotEmpty) options.add(t);
      }
    }
    final conf = (parsed['confidence'] as num?)?.toDouble() ?? 0.0;
    final question = stem.isNotEmpty ? stem : fallbackQuestion;
    return QuizResult(
      question: question,
      source: 'AI读屏',
      answers: [
        QuizAnswer(
          text: answer,
          correctAnswer: answer,
          confidence: conf,
          source: 'AI读屏',
          options: options,
        ),
      ],
    );
  }

  /// 读屏前压缩：长边压到 [visionMaxEdge]，重编码为 PNG。
  ///
  /// 为什么必须压：实测原图 209KB → base64 279KB，而手机截图常 1~3MB，
  /// 不压会明显拉长请求与模型处理时间。压缩参数是启发式，若真机发现
  /// 小字读不准，**调大 visionMaxEdge**；若嫌请求体积大则调小。
  ///
  /// 编码格式说明：`dart:ui` 的 [ui.ImageByteFormat] 只提供 rawRgba / png
  /// 两种输出，**没有 JPEG 编码器**，所以这里输出 PNG（无损、体积比 JPEG
  /// 略大但清晰度更好，利于读小字）。[visionJpegQuality] 因此**当前未被使用**，
  /// 保留常量是为了将来接入 JPEG 编码器（如 image 包）时无需改调用点。
  ///
  /// 只用 dart:ui（项目既有约定，见 quiz_question_image_store.computeDHash），
  /// 不引入额外图像包。
  ///
  /// ⚠️ 实测（2026-09-13，curl 直连 newapi.hpa888.top）：
  ///   小图（8KB base64）→ **2.8s** 返回；真实截图（长边1280）→ **36.0s** 返回。
  /// 延迟随像素量飙升，且该渠道模型会「长篇思考」把 max_tokens 烧在思维链上，
  /// 导致 content 为空。因此这里把长边从 1280 下调到 960：
  ///   - 像素数降到 56%，实测读题小字仍可辨认（科目一题干字号较大）。
  ///   - 若真机发现小字读不准，**调大 visionMaxEdge**；嫌慢则**调小**。
  static const int visionMaxEdge = 960;

  /// 预留：接入 JPEG 编码器后才生效。当前压缩走 PNG（见上）。
  static const int visionJpegQuality = 75;

  Future<Uint8List> _compressForVision(Uint8List bytes) async {
    try {
      // 先读原图尺寸，判断是否需要降采样。
      final probe = await ui.instantiateImageCodec(bytes);
      final probeFrame = await probe.getNextFrame();
      final srcW = probeFrame.image.width;
      final srcH = probeFrame.image.height;
      probeFrame.image.dispose();
      probe.dispose();
      if (srcW <= 0 || srcH <= 0) return bytes;

      final longEdge = srcW > srcH ? srcW : srcH;
      final codec = longEdge > visionMaxEdge
          ? await ui.instantiateImageCodec(
              bytes,
              targetWidth: srcW >= srcH ? visionMaxEdge : null,
              targetHeight: srcH > srcW ? visionMaxEdge : null,
            )
          : await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final image = frame.image;
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        codec.dispose();
        if (data == null) return bytes;
        return data.buffer.asUint8List();
      } finally {
        image.dispose();
      }
    } catch (_) {
      return bytes;
    }
  }

  Future<QuizResult> _searchCustomApi(String question) async {
    final base = Uri.parse(config.apiUrl);
    final headers = <String, String>{
      if (config.apiKey.isNotEmpty) 'Authorization': 'Bearer ${config.apiKey}',
    };

    // key 不再默认拼进 query：URL 会进 nginx access log、也会出现在各类代理日志里。
    // 兼容：老自建接口若是按 ?key= 校验的，会在 401/403 时回退一次带 key 的请求。
    var usedKeyInQuery = false;
    Future<http.Response> call({required bool withQueryKey}) {
      final uri = base.replace(queryParameters: {
        'question': question,
        if (withQueryKey && config.apiKey.isNotEmpty) 'key': config.apiKey,
      });
      return _http.get(uri, headers: headers).timeout(QuizVisionTimeouts.httpRequest);
    }

    var response = await call(withQueryKey: false);
    if ((response.statusCode == 401 || response.statusCode == 403) &&
        config.apiKey.isNotEmpty) {
      usedKeyInQuery = true;
      response = await call(withQueryKey: true);
    }
    if (usedKeyInQuery) {
      QuizDiag.warn(QuizDiagStage.source, '自定义搜题接口只认 ?key= 查询串（凭据会进访问日志，建议改成 Authorization 头）');
    }

    if (response.statusCode != 200) {
      return QuizResult(
        question: question,
        error: 'API 返回 ${response.statusCode}',
      );
    }

    // ⚠️ 必须 utf8.decode(bodyBytes)：用 response.body 时中文答案会按 latin-1 解成乱码。
    final body = jsonDecode(utf8.decode(response.bodyBytes));
    final answers = <QuizAnswer>[];

    if (body is Map) {
      final data = body['data'] ?? body['result'] ?? body['answer'];
      if (data is List) {
        for (final item in data) {
          if (item is Map) {
            final text =
                (item['answer'] ?? item['text'] ?? item['content'] ?? '')
                    .toString();
            final conf = (item['confidence'] as num?)?.toDouble() ?? 0.0;
            if (text.isNotEmpty) {
              answers.add(
                QuizAnswer(text: text, confidence: conf, source: 'API'),
              );
            }
          } else {
            answers.add(QuizAnswer(text: item.toString(), source: 'API'));
          }
        }
      } else if (data is String && data.isNotEmpty) {
        answers.add(QuizAnswer(text: data, source: 'API'));
      } else if (body['answer'] is String) {
        answers.add(QuizAnswer(text: body['answer'] as String, source: 'API'));
      }
    }

    return QuizResult(
      question: question,
      answers: answers,
      error: answers.isEmpty ? '未解析到答案' : null,
    );
  }

  Future<QuizResult> _searchBuiltIn(String question) async {
    const apis = [
      'https://api.oioweb.cn/api/ti',
      'https://api.66mz8.com/api/ti.php',
    ];

    for (final api in apis) {
      try {
        final uri = Uri.parse(
          api,
        ).replace(queryParameters: {'question': question, 'type': 'json'});
        // 用注入的 _http（而不是全局 http）：这条路径之前无法单测。
        final response = await _http
            .get(uri, headers: {'User-Agent': 'Mozilla/5.0'})
            .timeout(QuizVisionTimeouts.externalBankHttp);

        if (response.statusCode == 200) {
          final answers = _parseBuiltInResponse(response.body);
          if (answers.isNotEmpty) {
            return QuizResult(
              question: question,
              answers: answers,
              error: null,
            );
          }
        }
      } catch (_) {
        continue;
      }
    }

    return QuizResult(question: question, error: '内置搜题无结果');
  }

  List<QuizAnswer> _parseBuiltInResponse(String body) {
    final answers = <QuizAnswer>[];
    try {
      final json = jsonDecode(body);
      if (json is Map) {
        for (final key in [
          'data',
          'result',
          'answer',
          'msg',
          'text',
          'content',
        ]) {
          final val = json[key];
          if (val is String && val.isNotEmpty) {
            for (final line in val.split('\n')) {
              final trimmed = line.trim();
              if (trimmed.isNotEmpty) {
                answers.add(
                  QuizAnswer(
                    text: trimmed,
                    source: '内置(未校验)',
                    // ⚠️ 封顶 0.5：这里是**第三方公共 API 返回的任意文本行**，
                    // 原来给第一条 0.9 的置信度，等于把「没校验的网页文本」当成
                    // 与本地题库同等可信的答案。宁可少一个答案，也不出错答案。
                    confidence: 0.5,
                  ),
                );
              }
            }
            if (answers.isNotEmpty) break;
          }
        }
        final data = json['data'];
        if (answers.isEmpty && data is Map) {
          for (final key in ['answer', 'result', 'text']) {
            final val = data[key];
            if (val is String && val.isNotEmpty) {
              answers.add(QuizAnswer(text: val, source: '内置(未校验)', confidence: 0.5));
              break;
            }
          }
        }
      } else if (json is List) {
        for (final item in json) {
          if (item is String && item.isNotEmpty) {
            answers.add(QuizAnswer(text: item, source: '内置(未校验)'));
          } else if (item is Map) {
            final text =
                (item['answer'] ?? item['text'] ?? item['content'] ?? '')
                    .toString();
            if (text.isNotEmpty) {
              answers.add(QuizAnswer(text: text, source: '内置(未校验)'));
            }
          }
        }
      }
    } catch (_) {
      final lines = body
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty && l.length > 2)
          .toList();
      if (lines.isNotEmpty) {
        answers.addAll(lines.map((l) => QuizAnswer(text: l, source: '内置(未校验)')));
      }
    }
    return answers;
  }
}

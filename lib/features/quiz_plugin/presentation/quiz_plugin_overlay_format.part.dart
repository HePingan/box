part of './quiz_plugin_entry.dart';

// 悬浮窗文本格式化 —— 纯函数，无共享可变状态。

/// 将引擎的结构化答案转成悬浮窗正文。
/// 本地题库的 answer.text 是完整详情（首行常为「匹配题目」），
/// 必须优先使用 correctAnswer，不能把整段详情硬加「答案：」前缀。
/// 取引擎给出的相似度，作为原生标题栏的稳定状态信息。
int? _similarityForResult(QuizResult result) {
  if (!result.isSuccess || result.answers.isEmpty) return null;
  return QuizPluginEntry.similarityPercentForAnswer(result.answers.first);
}

String _withSimilarityMarker(String text, QuizResult result) {
  final similarity = _similarityForResult(result);
  if (similarity == null) return text;
  // 原生标题栏从正文提取相似度；隐藏 marker 不影响用户阅读，也不会重复显示。
  return '$text\n[[SIM:$similarity]]';
}

/// 悬浮窗正文只放答案本身。
/// 相似度已在标题栏/摘要条展示；匹配题干/选项/解析不再塞进内容区。
String _overlayTextForAnswer(QuizAnswer answer) {
  final correct = answer.correctAnswer.trim();
  if (correct.isNotEmpty) {
    final base = correct.startsWith('答案') ? correct : '答案：$correct';
    if (!answer.alignedToProbe &&
        answer.alignmentMethod == 'bank_raw' &&
        answer.options.isNotEmpty) {
      return '$base（未对齐卷面选项）';
    }
    return answer.imageMatchHint.isEmpty
        ? base
        : '$base\n${answer.imageMatchHint}';
  }

  // 无结构化答案时，从详情里尽量抠出答案行；抠不到再退回极简首行。
  final detail = answer.text.trim();
  if (detail.isEmpty) return '答案待核对';
  final lines = detail
      .split('\n')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  final answerLine = lines.firstWhere(
    (line) =>
        line.startsWith('答案') &&
        !line.startsWith('答案区') &&
        !line.contains('相似度'),
    orElse: () => '',
  );
  if (answerLine.isNotEmpty) return answerLine;

  // ⚠️ 2026-11-29 事故：下面这个「选项样文字」兜底曾把页面上的
  // 「正确」「错误」直接当成答案输出，导致悬浮窗显示「答案：正确」，
  // 而正确答案是「错误」（判断题），用户照它选就答错了。
  //
  // 根因：判断题的**卷面选项本身就是「正确」「错误」**，屏幕上随时可见。
  // 任何「找一行含正确/错误且不长」的规则都无法区分
  //   「App 标注的答案」  与  「卷面选项文字」
  // 这两者在文本上完全一样。猜错的代价是给出**相反**的答案。
  //
  // 所以：结构化答案为空时，宁可说「待核对」也不能从选项样文字里猜。
  // 唯一可信的信号是显式标注（上面 `line.startsWith('答案')` 那条）。
  //
  // 保留「A. 选项内容」形式（有字母前缀，是卷面选项而非答案标注）
  // 也不作为答案 —— 那只是把某个选项念一遍，同样会误导。
  final fallback = lines.firstWhere(
    (line) =>
        !line.startsWith('匹配题目') &&
        !line.startsWith('选项') &&
        !line.startsWith('解析') &&
        !line.contains('相似度'),
    orElse: () => '',
  );
  if (fallback.isEmpty) return '答案待核对';
  // 纯卷面选项词（判断题的「正确」「错误」）绝不能当答案 ——
  // 屏幕上它们既是选项也是答案，文本上无法区分，猜错就是相反答案。
  if (_bareOptionWords.contains(fallback.replaceAll(RegExp(r'[\s.。]'), ''))) {
    return '答案待核对';
  }
  // 整段详情（多行粘连、含页面结构词）也不能当答案念给用户。
  if (fallback.length > 40 ||
      _analysisChromeWords.any((w) => fallback.contains(w))) {
    return '答案待核对';
  }
  return fallback.startsWith('答案') ? fallback : '答案：$fallback';
}

/// 判断题的**卷面选项原文**。它们出现在屏幕上时既可能是选项、
/// 也可能被 App 标成答案，纯文本无法区分 —— 因此一律不当答案输出。
const Set<String> _bareOptionWords = <String>{'正确', '错误', '对', '错', '是', '否'};

/// 题目 App 解析页/技巧页的结构词。命中即说明这段文本不是答案，
/// 是页面 chrome（「本题技巧」「试题详解」「视频讲解」等）。
///
/// 2026-11-29 真机采集文本实证：
///   「本题技巧 初领驾照，实习期12个月，车. - 试题详解 有问题」
/// 这整段曾被当作答案显示在悬浮窗上。
const List<String> _analysisChromeWords = <String>[
  '本题技巧',
  '试题详解',
  '视频讲解',
  '速记口诀',
  '查看完整',
  '您选择',
  '收藏',
  '答题卡',
];

String _formatResultForOverlay(QuizResult result) {
  if (result.isSuccess) {
    final texts = result.answers
        .map(_overlayTextForAnswer)
        .where((text) => text.trim().isNotEmpty)
        .toList();
    if (texts.isEmpty) return '未找到答案';
    if (texts.length == 1) return texts.first.trim();
    final buf = StringBuffer('多个匹配：');
    for (var i = 0; i < texts.length; i++) {
      final label = String.fromCharCode(0x41 + (i % 26));
      buf.write('\n$label. ${texts[i].trim()}');
    }
    return buf.toString();
  }
  return result.error?.isNotEmpty == true ? result.error! : '未找到答案';
}

/// 歧义结果专用正文。候选是用于人工比对的线索，绝不能带「答案：」前缀，
/// 也不泄露引擎内部的「题图匹配不足」「候选答案：」诊断文案。
/// 待确认候选的正文。
///
/// ⚠️ 2026-12-02 用户反馈：「ai做的题咋也有候选」。
///
/// 原来无论成因一律输出「请人工确认 / 候选 1：A」，用户**无从判断该不该信**：
/// 到底是题库自相矛盾，还是 AI 自己没把握？两者处置完全不同。
///
/// 实测反例（真机 19:59）：题目「没有道路中心线的**公路**最高车速」，
/// 选项 A=30 B=20 C=50 D=40，AI 答 **A(30)** 且自评 0.6。
/// 按《道交法实施条例》45 条，**公路 40 / 城市道路 30** —— AI 把公路看成城市道路，
/// **答错了**。恰好因为 0.6 < 0.70 被拦下要人确认，才没照错答案作答。
///
/// 所以必须在文案里讲清「这是 AI 不确定，答案可能是错的」，
/// 否则用户会把候选当已确认答案直接采用。
String _ambiguousCandidatesForOverlay(
  QuizResult result, {
  QuizAmbiguousCause cause = QuizAmbiguousCause.competingAnswers,
  double confidence = 0.0,
}) {
  final candidates = <String>[];
  final seen = <String>{};
  for (final answer in result.answers) {
    var value = answer.correctAnswer.trim();
    if (value.isEmpty) {
      value = _answerValueWithoutPrefix(answer.text);
    }
    value = _answerValueWithoutPrefix(value);
    if (value.isEmpty || !seen.add(value)) continue;
    candidates.add(value);
  }

  if (candidates.isEmpty) return '请人工确认\n未提取到可核对候选';

  // 成因不同的抬头：让用户一眼知道"该信多少"。
  final String headline;
  switch (cause) {
    case QuizAmbiguousCause.lowConfidence:
      final pct = (confidence * 100).round();
      headline = 'AI 不确定（自评 $pct%），请核对题图';
    case QuizAmbiguousCause.competingAnswers:
      headline = '题库中该题有多个互斥答案，请核对题图';
    case QuizAmbiguousCause.both:
      final pct = (confidence * 100).round();
      headline = 'AI 不确定（自评 $pct%）且题库多答案，请核对题图';
    case QuizAmbiguousCause.none:
      headline = '请人工确认';
  }

  return <String>[
    headline,
    for (var i = 0; i < candidates.length; i++) '候选 ${i + 1}：${candidates[i]}',
  ].join('\n');
}

/// 同题干候选爆炸（标志图题）专用正文。
///
/// 绝不列出任何候选 —— 243 条同题干题有 220 种互斥答案，列出即误导。
/// 明确告诉用户：这题必须看题图，本插件判不了。
String _quizImageQuestionOverlayBody(QuizResult result) {
  final n = result.stemExplosionCount;
  return <String>[
    '该题需看题图作答',
    n > 0 ? '题库中同题干共 $n 条，仅凭文字无法区分' : '题库中同题干过多，仅凭文字无法区分',
    '请对照悬浮窗上方的题图自行判断',
  ].join('\n');
}

String _answerValueWithoutPrefix(String source) {
  var value = source.trim();
  value = value.replaceFirst(RegExp(r'^\s*答案\s*[：:]?\s*'), '');
  final firstLine = value
      .split('\n')
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty, orElse: () => '');
  return firstLine.replaceFirst(RegExp(r'^\s*候选\s*\d+\s*[：:]?\s*'), '').trim();
}

/// 多匹配列表：每条单独一条，供原生切换正文。
List<String> _answersListForOverlay(QuizResult result) {
  if (!result.isSuccess) return const [];
  return result.answers
      .map(_overlayTextForAnswer)
      .where((t) => t.trim().isNotEmpty)
      .toList();
}

String? _extractAnswerKey(QuizResult result) {
  if (!result.isSuccess || result.answers.isEmpty) return null;
  final structured = result.answers.first.correctAnswer.trim();
  final source = structured.isNotEmpty
      ? structured
      : result.answers.first.text.trim();
  final m = RegExp(r'^[答案：:\s]*([A-DＡ-Ｄ])\b').firstMatch(source);
  if (m != null) return m.group(1);
  final m2 = RegExp(r'答案[是为：:\s]*([A-DＡ-Ｄ])').firstMatch(source);
  return m2?.group(1);
}

String _formatDebugCapture(String captured) {
  final lines = captured
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .take(12)
      .toList();
  final preview = lines.isEmpty ? captured.trim() : lines.join('\n');
  return '【调试】无障碍捕获到 ${captured.length} 字 / ${lines.length} 行\n'
      '若这里有题目但无答案，说明卡在题库匹配；若这里为空/不是题目，说明卡在屏幕捕获或识别区域。\n\n'
      '$preview';
}

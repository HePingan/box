// 题库问题筛查（P1，2026-11-29）。
//
// 背景：题库页原来只能按「全部/云端/本地/未推送/分类」筛，用户没法定位
// 到底哪几条题有问题。自检页报「答案越界 22」「会拒绝 35 组」，这些都是
// 数字，用户看完不知道该改哪一条。
//
// 本文件把「一条题有什么问题」抽成可枚举的枚举值，供题库页筛选使用。
// 判定全部复用既有实现，不新造口径：
//   · 答案问题 → QuizAnswerProjection.resolve()
//   · 答案冲突 → QuizBankQualitySummary（同题干+同选项集+答案互斥）
import '../domain/quiz_bank.dart';
import '../domain/quiz_bank_quality.dart';

/// 一条题可命中的问题类型。可同时命中多种。
enum QuizItemIssue {
  /// 答案对不上选项（含字母越界、答案为空）。改完答案就消失。
  outOfRange,

  /// 题干必须配图才能作答，但这条没有题图。
  ///
  /// 这是当前题库最大的问题：题干写「这个标志是何含义？」「如图所示……」，
  /// 选项四个完全一样，只能靠图区分。没有图 → 引擎正确拒绝作答，
  /// 但用户体感是「助手不干活」。
  missingImage,

  /// 同题干 + 同选项集，但答案互斥。必须靠题图才能区分，
  /// 没有题图证据时引擎会拒绝作答（这是对的行为）。
  answerConflict,

  /// 答案为空字符串。
  emptyAnswer,
}

extension QuizItemIssueLabel on QuizItemIssue {
  String get label => switch (this) {
    QuizItemIssue.outOfRange => '答案待补',
    QuizItemIssue.missingImage => '缺题图',
    QuizItemIssue.answerConflict => '答案冲突',
    QuizItemIssue.emptyAnswer => '无答案',
  };

  /// 给用户看的解释：为什么会这样、能怎么修。
  String get hint => switch (this) {
    QuizItemIssue.outOfRange =>
      '答案和选项对不上。点开该题重新选一次答案即可。',
    QuizItemIssue.missingImage =>
      '题干要靠题图才能作答（如「这个标志是何含义？」），但这条没有题图，'
          '助手会正确拒绝作答。点开该题补一张图即可。',
    QuizItemIssue.answerConflict =>
      '同题干同选项的题有两条、答案相反，只能靠题图区分。'
          '若确实没有图区分，这两条都答不出来，建议保留正确的一条、删除另一条。',
    QuizItemIssue.emptyAnswer => '这条没有答案，点开补上。',
  };
}

/// 题干是否「必须有题图才能作答」。
///
/// 判据来自真实题库实测（2026-11-29，3616 条中命中 1048 条）：
///   · 明确指向图：「图中」「如图」「如图所示」「如下图」
///   · 指向标志：「这个标志」「该标志」「此标志」「标志是何含义」
///   · 指向仪表/指示灯：「指示灯」「仪表板」「仪表盘」
///   · 交警手势：「这一组交通警察手势」
///   · 指向未说明对象的实体：「这个仪表」「这是什么操纵装置」「这是什么踏板」
///     「这属于哪一种标志」「红圈内标线」——
///     这些题干**没在图里指出是哪一个**，靠文字无法作答。
///
/// 刻意保守：宁可漏判也不能误伤纯文字题 —— 纯文字题被标「缺题图」
/// 会让用户以为题目坏了。所以「以下哪种做法正确」这类完全不判。
bool quizStemNeedsImage(String question) {
  final t = question.trim();
  if (t.isEmpty) return false;
  return RegExp(
    // 明确指向图
    r'图中|如图|这个标志|那个标志|该标志|此标志|'
    r'标志.{0,4}(含义|表示)|标志是什么含义|'
    r'指示灯|仪表板|仪表盘|如下图|下图所示|'
    // 交警手势
    r'这一组交通警察手势|交通警察手势是什么信号|手势信号是什么|'
    // 「这是什么X」「这个X」「这属于哪一种X」——
    // 对象没在图外说明，靠文字无法作答，必须看图。
    r'这是什么(交通)?(标志|标线|仪表|装置|操纵装置|踏板|信号灯|指示灯|开关|手势)|'
    r'这个(仪表|操纵装置|踏板|标志|标线|信号灯|指示灯|装置|开关|手势)|'
    r'这属于哪?一?[种类](标志|标线)|'
    r'红圈内|蓝圈内|圆圈内',
  ).hasMatch(t);
}

/// 批量分析题库，返回 id → 问题集合（无问题的题不出现在结果里）。
Map<String, Set<QuizItemIssue>> analyzeQuizIssues(List<QuizBankItem> items) {
  final out = <String, Set<QuizItemIssue>>{};

  void mark(QuizBankItem it, QuizItemIssue issue) {
    (out[it.id] ??= <QuizItemIssue>{}).add(issue);
  }

  // 先算「答案冲突」组：同题干 + 同选项集，答案互斥，且无题图证据。
  // 与 QuizBankQualitySummary 的拒绝判据同源，保证「页面标出来的」
  // 和「引擎会拒绝的」是同一批题。
  final groups = <String, List<QuizBankItem>>{};
  for (final it in items) {
    final key = '${QuizBankQualitySummary.normalizeStem(it.question)}'
        '|${(it.options.map((o) => o.trim()).toList()..sort()).join('\u0001')}';
    (groups[key] ??= <QuizBankItem>[]).add(it);
  }

  for (final group in groups.values) {
    if (group.length < 2) continue;
    final answers = group.map((e) => e.correctAnswer.trim()).toSet();
    if (answers.length < 2) continue;
    // 有题图证据的组不算冲突（靠图能区分，是正常数据形态）
    final hasImageEvidence = group.any((e) => (e.imageUrl ?? '').trim().isNotEmpty);
    if (hasImageEvidence) continue;
    for (final it in group) {
      mark(it, QuizItemIssue.answerConflict);
    }
  }

  for (final it in items) {
    final raw = it.correctAnswer.trim();
    if (raw.isEmpty) {
      mark(it, QuizItemIssue.emptyAnswer);
    } else if (QuizAnswerProjection.resolve(it).needsRepair) {
      mark(it, QuizItemIssue.outOfRange);
    }
    if ((it.imageUrl ?? '').trim().isEmpty && quizStemNeedsImage(it.question)) {
      mark(it, QuizItemIssue.missingImage);
    }
  }

  return out;
}

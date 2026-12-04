import 'package:box/features/quiz_plugin/data/quiz_engine.dart';

/// ⚠️ 2026-12-03：**考试模式下用 AI 答案兜底学习入库**的采信闸门。
///
/// ## 为什么需要这个
///
/// 用户 21:27 自检日志暴露：考试模式（26/100）下页面**根本不显示答案**。
/// 截图实证：选项 A 正确 / B 错误只是两个普通圆圈，没有任何对错标记；
/// 屏上的「答案：B」是**我们自己的紫色浮窗**画的。
///
/// 于是无障碍采集 `rawForLearning` 读整屏也读不到答案：
///
/// ```
/// PARSE ... answer=(空) sawOpt=true
/// RESULT 学习入库：跳过 verdict=unknown reason=没读到「答案：」行
/// ```
///
/// 结果就是「答了很多新题，待确认还是两道」—— 学习链路每道题都进到
/// 「判不出对错」这一步就退出了，用户的所有作答全部白费。
///
/// 而 AI 读屏**已经算出答案**（`QuizResult.answers[0].text = "B"`），
/// 只是没交给学习链路。
///
/// ## 但是 AI 会答错，不能无条件采信
///
/// 用户接受「AI 答对才入、答错不入」的口径。判定方式：
///
/// | 场景 | 采信 | 理由 |
/// |---|---|---|
/// | 题库有该题，答案与 AI **一致** | ✅ | 最有力证据：AI 与已知答案互证 |
/// | 题库有该题，答案与 AI **冲突** | ❌ | 必有一方错，宁可不错 |
/// | 题库有该题，但题库有多个**互斥**答案 | ❌ | 题库自己没定论，AI 也不能替它定 |
/// | 题库没有该题（新题） | ❌ | 无任何交叉验证，纯 AI 单点判断 |
/// | AI 置信度 < 阈值 | ❌ | 弱信号 |
///
/// ⚠️ 注意「新题不收」这个结论：用户原本想要的是「答对的新题也入库」，
/// 但考试模式下**无法确认"答对"**（看不到对错反馈）。若把 AI 的答案当
/// 新题答案写进题库，AI 一错就永久污染一条题。所以新题走**待确认队列**：
/// 让人看一眼再决定，而不是静默写库。
/// AI 答案的采信结论。
///
/// ⚠️ Dart 不允许在 class 内声明 enum（编译期错误 `enum_in_class`），
/// 所以放顶层，通过 [VisionAnswerVerdict] 可用（已 export typedef）。
enum VisionAnswerVerdict {
  /// 可采信：题库答案与 AI 一致，直接把 AI 答案用于入库。
  adopt,

  /// 不采信：有理由怀疑，跳过（不进待确认，避免脏数据）。
  reject,

  /// 需人工确认：AI 给了答案但无交叉验证（新题），进待确认队列。
  needsConfirm,
}

class VisionAnswerAdoption {

  /// AI 置信度下限。
  ///
  /// 沿用项目既有口径（`quiz_search_policy` 的 `confidence < 0.70 ⇒ ambiguous`
  /// 阈值绝不能放宽 —— 见 MEMORY）。这里同样不破例。
  static const double minConfidence = 0.70;

  /// 判定是否采信 AI 答案。
  ///
  /// @param visionAnswer      AI 给出的答案（`QuizAnswer.text` 的归一化结果），
  ///                           空串表示 AI 没给答案。
  /// @param visionConfidence  AI 置信度。
  /// @param bankAnswers       题库里同题干候选的答案集合（已归一化）。
  ///                           空集合 = 题库没有这道题。
  static VisionAnswerVerdict decide({
    required String visionAnswer,
    required double visionConfidence,
    required List<String> bankAnswers,
  }) {
    final ai = visionAnswer.trim();
    if (ai.isEmpty) return VisionAnswerVerdict.reject;
    if (visionConfidence < minConfidence) return VisionAnswerVerdict.reject;

    // 题库没有这题 ⇒ 无交叉验证。
    // ⚠️ 不能静默写入（AI 错了会永久污染），交给人确认。
    if (bankAnswers.isEmpty) return VisionAnswerVerdict.needsConfirm;

    final normalized = bankAnswers
        .map((a) => a.trim())
        .where((a) => a.isNotEmpty)
        .toList();
    if (normalized.isEmpty) return VisionAnswerVerdict.needsConfirm;

    // 题库自己就有互斥答案 ⇒ 题库没定论，AI 也不能替它定。
    // 这类题（同题干多答案）本来就该`转读屏`并拒答，学习侧更不该采信。
    final distinct = normalized.toSet();
    if (distinct.length > 1) return VisionAnswerVerdict.reject;

    return distinct.first == ai ? VisionAnswerVerdict.adopt : VisionAnswerVerdict.reject;
  }

  /// 从 [QuizResult] 里安全取出 AI 答案与置信度。
  ///
  /// 只取 `answers` 第一条 —— 引擎按置信度降序返回，第一条即最优。
  /// 没有答案时返回 `null`，调用方据此跳过。
  static ({String text, double confidence})? fromResult(QuizResult? result) {
    if (result == null || result.answers.isEmpty) return null;
    final first = result.answers.first;
    final text = first.text.trim();
    if (text.isEmpty) return null;
    return (text: text, confidence: first.confidence);
  }
}

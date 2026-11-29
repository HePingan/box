// 读屏试搜：把「一次搜索到底卡在哪一步」摊成可读的结论。
//
// ## 为什么需要它（2026-11-29）
//
// 用户反馈「点了 AI 没反应」时，我只能靠服务端 `POST /api/quiz/vision` 计数为 0
// 这种**侧面证据**反推，中间有六种可能：
//
//   1. 无障碍服务没开 / 被 ROM 杀了     → 读不到屏幕文本
//   2. 截图通道不通（API<30 / 权限）    → 拿不到题图
//   3. 题库里没有这道题                → 本地命中 0
//   4. 有题但并列互斥答案（417 新增）  → 被护栏拒绝
//   5. 题库命中但答案错                → 用户觉得"答错了"
//   6. 上游模型超时 / 额度耗尽         → AI 读屏失败
//
// 这六种在用户眼里**全都是「点了没反应」**，而处置方式完全不同。
// 自检页原来只有「截图通道自测」，没有搜题侧的端到端自证。
//
// ## 设计取舍：不做「模拟真机读屏」
//
// 想真正做到"模拟一次读屏"需要在原生侧加一个「只读文本、不触发搜索」的通道，
// 且要求用户**停在题目页**（自检页在 App 内，前台不是题目 App）。
// 那是另一个工程，且机器人测不了。
//
// 这里先做能当场自证的部分：**用户贴一句题干 → 走与他真机上完全相同的
// 引擎配置（同一个 QuizEngine、同一份题库、同一套护栏）→ 报告每一步**。
// 它能精确回答「题库有没有这题 / 会不会被护栏拒绝 / 耗时多少」，
// 覆盖上面第 3、4、5 三种情况 —— 这三种恰恰是最常见且最难靠日志区分的。
//
// 第 1、2、6 三种由既有的「无障碍服务 / 截图通道自测 / 最近日志」承担。
import '../data/quiz_engine.dart';

/// 试搜结论的等级，决定 UI 用什么颜色。
enum QuizProbeVerdict {
  /// 拿到答案。
  ok,

  /// 题库有这题但被护栏拒绝（如并列互斥答案）。
  refused,

  /// 题库没有命中。
  miss,

  /// 输入为空 / 引擎未启用等，无法判断。
  invalid,
}

/// 一次试搜的完整结论。
class QuizProbeOutcome {
  const QuizProbeOutcome({
    required this.verdict,
    required this.headline,
    required this.detail,
    required this.engineSource,
    required this.elapsedMs,
    required this.answerCount,
    required this.stemExplosion,
  });

  /// 从引擎结果构造。
  ///
  /// 所有判断都在这里做（不在 UI 里做），这样能单测：
  /// 「题库命中但被拒绝」必须判成 [QuizProbeVerdict.refused] 而不是 [miss] ——
  /// 两者对用户的意义完全相反（一个是「这题我库里有但不敢乱答」，
  /// 另一个是「库里压根没这题，该去补题」）。
  factory QuizProbeOutcome.from(QuizResult r) {
    final QuizProbeVerdict verdict;
    final String headline;
    if (r.isSuccess) {
      verdict = QuizProbeVerdict.ok;
      headline = '命中：${r.answers.length} 条答案';
    } else if (r.stemExplosion) {
      verdict = QuizProbeVerdict.refused;
      headline = '题库有这题，但拒绝作答';
    } else if (r.error == null) {
      verdict = QuizProbeVerdict.miss;
      headline = '题库没有命中';
    } else if (r.error!.contains('为空')) {
      verdict = QuizProbeVerdict.invalid;
      headline = '没有输入题干';
    } else {
      verdict = QuizProbeVerdict.miss;
      headline = '未命中';
    }

    final parts = <String>[
      '来源：${r.source.isEmpty ? '未知' : r.source}',
      '耗时：${r.elapsedMs}ms',
    ];
    if (r.answers.isNotEmpty) {
      parts.add(
        '答案：${r.answers.map((a) => a.correctAnswer).join(' / ')}',
      );
    }
    if (r.error != null && r.error!.isNotEmpty) {
      parts.add('原因：${r.error}');
    }
    if (r.stemExplosion) {
      parts.add('题干候选：${r.stemExplosionCount} 条');
    }
    return QuizProbeOutcome(
      verdict: verdict,
      headline: headline,
      detail: parts.join('\n'),
      engineSource: r.source,
      elapsedMs: r.elapsedMs,
      answerCount: r.answers.length,
      stemExplosion: r.stemExplosion,
    );
  }

  final QuizProbeVerdict verdict;
  final String headline;
  final String detail;
  final String engineSource;
  final int elapsedMs;
  final int answerCount;
  final bool stemExplosion;

  bool get isOk => verdict == QuizProbeVerdict.ok;

  /// 给「复制结论」用的一行摘要，格式与既有日志口径一致（可 grep）。
  String get reportLine =>
      '试搜：$headline | 来源=$engineSource 耗时=${elapsedMs}ms '
      '答案数=$answerCount 题干爆炸=$stemExplosion';
}

/// 用**与真机相同的引擎配置**跑一次搜索。
///
/// 参数 [engine] 由调用方传入（生产上传入 App 实际在用的那个），
/// 保证「自检时怎么搜」= 「真机搜题时怎么搜」。
/// 不允许在这里 new 一个不同配置的引擎 —— 那就不是自证了。
Future<QuizProbeOutcome> runQuizProbe(
  QuizEngine engine,
  String question, {
  List<String> probeOptions = const [],
}) async {
  final trimmed = question.trim();
  if (trimmed.isEmpty) {
    return QuizProbeOutcome.from(
      QuizResult(question: question, error: '题目为空', elapsedMs: 0),
    );
  }
  final QuizResult r;
  try {
    r = await engine.search(trimmed, probeOptions: probeOptions);
  } catch (e) {
    return QuizProbeOutcome(
      verdict: QuizProbeVerdict.invalid,
      headline: '引擎异常',
      detail: '原因：$e',
      engineSource: '—',
      elapsedMs: 0,
      answerCount: 0,
      stemExplosion: false,
    );
  }
  return QuizProbeOutcome.from(r);
}

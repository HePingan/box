/// 「答错自动入库」的待确认队列。
///
/// ⚠️ 2026-12-01 用户选定的策略：
///   「答错 → 先入本地库 + 弹一次确认，确认后才推服务端」
///
/// 所以本地已写入的题目先进这个队列；用户在设置页/自检页点「确认推送」
/// 才走 `POST /api/quiz/submissions`。未确认的永不上传。
///
/// ## 为什么存 JSON 文件而不是 SQLite
///
/// 队列很短（用户一次答错的题，确认后即出队），且要能在「题库页」
/// 与「设置页」两处读。放 SharedPreferences 的 JSON 字符串最简单，
/// 而且天然与题库表解耦 —— 队列丢了不影响题库本身。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import './quiz_diag.dart';
import './quiz_learn_recorder.dart';

/// 一条待推送记录。
class QuizLearnPendingEntry {
  const QuizLearnPendingEntry({
    required this.questionId,
    required this.kind,
    required this.question,
    required this.correctAnswer,
    required this.previousAnswer,
    required this.createdAt,
    this.queued = true,
    this.lastError = '',
  });

  /// 本地题库条目 id（推送成功后用它回写 syncStatus）。
  final String questionId;

  /// newQuestion / answerUpdated
  final String kind;

  final String question;
  final String correctAnswer;

  /// 改答案前的旧答案（新题为空）。用于 UI 显示「旧 → 新」。
  final String previousAnswer;

  final DateTime createdAt;

  /// 是否还在队列里（false = 已推送，保留一小段时间供 UI 显示"已推"）。
  final bool queued;

  final String lastError;

  bool get isAnswerUpdate => kind == QuizLearnKind.answerUpdated.name;

  Map<String, dynamic> toJson() => {
        'questionId': questionId,
        'kind': kind,
        'question': question,
        'correctAnswer': correctAnswer,
        'previousAnswer': previousAnswer,
        'createdAt': createdAt.toIso8601String(),
        'queued': queued,
        'lastError': lastError,
      };

  static QuizLearnPendingEntry? fromJson(Map<String, dynamic> m) {
    final id = (m['questionId'] as String?)?.trim() ?? '';
    if (id.isEmpty) return null;
    return QuizLearnPendingEntry(
      questionId: id,
      kind: (m['kind'] as String?) ?? QuizLearnKind.newQuestion.name,
      question: (m['question'] as String?) ?? '',
      correctAnswer: (m['correctAnswer'] as String?) ?? '',
      previousAnswer: (m['previousAnswer'] as String?) ?? '',
      createdAt:
          DateTime.tryParse((m['createdAt'] as String?) ?? '') ??
              DateTime.now(),
      queued: (m['queued'] as bool?) ?? true,
      lastError: (m['lastError'] as String?) ?? '',
    );
  }

  QuizLearnPendingEntry copyWith({
    bool? queued,
    String? lastError,
  }) =>
      QuizLearnPendingEntry(
        questionId: questionId,
        kind: kind,
        question: question,
        correctAnswer: correctAnswer,
        previousAnswer: previousAnswer,
        createdAt: createdAt,
        queued: queued ?? this.queued,
        lastError: lastError ?? this.lastError,
      );
}

class QuizLearnPendingStore {
  QuizLearnPendingStore._();

  static const _key = 'quiz_learn_pending_v1';

  /// 队列上限：防止长期不确认把它拖成几 MB。
  ///
  /// 超限时**丢最旧的**：最新的学习结果最有价值（对应刚答错的题）。
  static const int maxEntries = 300;

  static Future<List<QuizLearnPendingEntry>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      final out = <QuizLearnPendingEntry>[];
      for (final e in list) {
        if (e is Map<String, dynamic>) {
          final entry = QuizLearnPendingEntry.fromJson(e);
          if (entry != null) out.add(entry);
        } else if (e is Map) {
          final entry =
              QuizLearnPendingEntry.fromJson(Map<String, dynamic>.from(e));
          if (entry != null) out.add(entry);
        }
      }
      return out;
    } catch (_) {
      // 队列损坏不应影响主流程；丢弃重建。
      return const [];
    }
  }

  static Future<void> _save(List<QuizLearnPendingEntry> list) async {
    final prefs = await SharedPreferences.getInstance();
    final over = list.length > maxEntries;
    final trimmed =
        over ? list.sublist(list.length - maxEntries) : list;
    // ⚠️ 2026-12-04（458 修 Bug 5）：超限丢弃必须留痕。
    //
    // 旧代码静默 `sublist` —— 用户长期不处理待确认时，
    // 最旧的学习结果被无声砍掉，他永远不知道丢了什么。
    // 这里只打日志（不弹窗）：丢弃是设计好的兜底，不是错误。
    if (over) {
      QuizDiag.log(
        QuizDiagStage.result,
        '待确认队列超限，已丢弃最旧记录',
        fields: {
          'dropped': list.length - maxEntries,
          'kept': maxEntries,
        },
        level: LogLevel.warn,
      );
    }
    await prefs.setString(
      _key,
      jsonEncode(trimmed.map((e) => e.toJson()).toList()),
    );
  }

  /// 入队（同一道题重复入队时用最新一条覆盖，避免队列里堆同题）。
  static Future<void> add(QuizLearnOutcome outcome) async {
    final item = outcome.item;
    if (item == null) return;
    final list = List<QuizLearnPendingEntry>.from(await load());
    list.removeWhere((e) => e.questionId == item.id);
    list.add(
      QuizLearnPendingEntry(
        questionId: item.id,
        kind: outcome.kind.name,
        question: item.question,
        correctAnswer: item.correctAnswer,
        previousAnswer: outcome.previousAnswer,
        createdAt: DateTime.now(),
      ),
    );
    await _save(list);
  }

  /// 标记已推送（保留记录供 UI 显示"刚推上去了"，但不再重复推）。
  static Future<void> markPushed(String questionId, {String error = ''}) async {
    final list = List<QuizLearnPendingEntry>.from(await load());
    final idx = list.indexWhere((e) => e.questionId == questionId);
    if (idx < 0) return;
    list[idx] = list[idx].copyWith(queued: false, lastError: error);
    await _save(list);
  }

  /// 记录推送失败：**只写错误，不动 `queued`**。
  ///
  /// ⚠️ 2026-12-04（458 修 Bug 3）：之前调用方无论成败都走 [markPushed]，
  /// 把 `queued` 置 false ⇒ 失败项从列表消失（列表只显示 queued=true），
  /// 用户以为推上去了、错误信息也永远看不到。
  ///
  /// 失败必须保留在队列里：既让用户能重试，也让错误可见。
  static Future<void> markFailed(String questionId, {String error = ''}) async {
    final list = List<QuizLearnPendingEntry>.from(await load());
    final idx = list.indexWhere((e) => e.questionId == questionId);
    if (idx < 0) return;
    list[idx] = list[idx].copyWith(queued: true, lastError: error);
    await _save(list);
  }

  /// 清掉已推送且超过 [keepDays] 天的记录。
  static Future<int> prune({int keepDays = 3}) async {
    final list = List<QuizLearnPendingEntry>.from(await load());
    final cutoff = DateTime.now().subtract(Duration(days: keepDays));
    final before = list.length;
    list.removeWhere((e) => !e.queued && e.createdAt.isBefore(cutoff));
    if (list.length != before) await _save(list);
    return before - list.length;
  }

  /// 待确认条数（UI 红点用）。
  static Future<int> pendingCount() async =>
      (await load()).where((e) => e.queued).length;

  /// 全部清空（用户点「全部丢弃」）。
  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../utils/app_logger.dart';
import '../../../utils/log_channels.dart';

// 重新导出，使调用方只需 import 本文件即可拿到 LogLevel / LogChannel，
// 减少链路各文件重复导入造成的漂移。
export '../../../utils/log_channels.dart' show LogLevel, LogChannel;

/// 答题插件的**诊断日志单一入口**。
///
/// 为什么要有它（2026-09-12）：
/// 用户连续三轮报「题不出答案 / 一直检索中」，而我只能靠单测和推测定位，
/// 真机现场的数据一条都拿不到 —— 他自己提出「把识别判断匹配这些写入调试日志」。
/// 这是对的做法：与其继续猜，不如让现场说话。
///
/// 为什么不让调用点各自写 `AppLogger`：
/// 1. 历史教训是散落在各处的 `debugPrint` 在 release 不落盘，报障人
///    按提示去日志页搜却搜不到（见 quiz_cloud_auto_sync.dart:93 的注释）。
/// 2. 识别/匹配链路一次捕获要产生十几条日志，逐处手写前缀必然漂移，
///    将来 grep 不到。这里统一格式与开关，保证同一格式可被稳定检索。
///
/// 统一格式（前两段由 AppLogger 补，后两段是本类负责）：
/// `[时间][QUIZ][级别] <阶段> <键=值 …>`
/// 其中 `<阶段>` 取 [QuizDiagStage] 的固定英文名，便于 grep：
///   PARSE / MATCH / THROTTLE / SOURCE / RESULT
///
/// **双写**：`AppLogger`（release 落盘、日志页可搜）+ `debugPrint`
/// （debug 时直接看控制台，且保持与历史日志一致的习惯）。
class QuizDiag {
  QuizDiag._();

  /// 总开关。默认开：这条链路的日志量可控（单次捕获十余行），
  /// 且用户正需要它来定位「不出答案」。真嫌吵可置 false。
  static const bool enabled = true;

  /// 单条日志里最长保留的题干/选项片段，避免整屏被长题干淹没。
  static const int _snippetMax = 60;

  /// 内存环形缓冲：最近 [_ringMax] 条（自检页现场直读，不落盘、不限级别）。
  static final List<String> _ring = <String>[];
  static const int _ringMax = 60;

  /// 落本机的重要事件（warn/error）——**跨重启**也要能看到：
  /// 真机上"卡住 → 用户重开 App"是常态，只在内存里就等于没有。
  static const String _importantKey = 'quiz.diag.important';
  static const int _importantMax = 40;

  static String _stamp() {
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  /// 记进环形缓冲；warn/error 额外落本机（自检页读得到）。
  static void _remember(String entry, LogLevel level) {
    _ring.add(entry);
    if (_ring.length > _ringMax) {
      _ring.removeRange(0, _ring.length - _ringMax);
    }
    if (level != LogLevel.info) {
      unawaited(_persistImportant(entry));
    }
  }

  static Future<void> _persistImportant(String entry) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final all = prefs.getStringList(_importantKey) ?? <String>[];
      all.add(entry);
      if (all.length > _importantMax) {
        all.removeRange(0, all.length - _importantMax);
      }
      await prefs.setStringList(_importantKey, all);
    } catch (_) {
      // 存储不可用不该影响主流程：少一条自检信息，好过因为记日志而崩。
    }
  }

  /// 最近日志（内存，含所有级别，旧的在前）。自检页与「复制结论」用。
  ///
  /// ## 为什么要折叠重复（2026-11-29 事故后改）
  ///
  /// 用户在解析页时，读屏每 0.3 秒产出一次 `PARSE 题干为空`，几秒内就能刷
  /// 十几条。原来直接取最后 20 条，**真正关键的那条命中/拒绝记录被噪音挤掉**，
  /// 导致我拿到自检报告也复现不了「助手为什么给出了相反答案」——
  /// 缺的正是给出答案那一次的日志。
  ///
  /// 现在：连续重复的同类噪音折叠成一条，尾巴标注「×N」。
  /// 不丢信息（次数还在），但把窗口让给真正有区分度的记录。
  static List<String> recent({int limit = 20}) {
    if (_ring.isEmpty) return const [];
    final collapsed = <String>[];
    var prevKey = '';
    var prevIdx = -1;
    var runCount = 0;
    for (final entry in _ring) {
      final key = _dedupeKey(entry);
      if (key == prevKey && prevIdx >= 0) {
        runCount++;
        // 用最新一条覆盖（时间戳随之更新），并标注累计次数
        collapsed[prevIdx] = runCount > 1
            ? '$entry (×$runCount)'
            : entry;
        continue;
      }
      prevKey = key;
      prevIdx = collapsed.length;
      runCount = 1;
      collapsed.add(entry);
    }
    return collapsed.length <= limit
        ? List<String>.unmodifiable(collapsed)
        : collapsed.sublist(collapsed.length - limit);
  }

  /// 折叠用的键：去掉时间戳与「(×N)」后缀，保留阶段与结论正文。
  ///
  /// 刻意**保留数字字段**（qLen/opts/cand 等）—— 它们变化时说明状态真的变了，
  /// 不属于重复噪音，必须各自成条。
  static String _dedupeKey(String entry) {
    var s = entry;
    // 去掉前导 [时间]
    final close = s.indexOf(']');
    if (s.startsWith('[') && close > 0) s = s.substring(close + 1);
    // 去掉折叠后缀
    s = s.replaceAll(RegExp(r'\s*\(×\d+\)$'), '');
    return s.trim();
  }

  /// 落本机的重要事件（warn/error，旧的在前）。
  static Future<List<String>> important({int limit = 20}) async {
    final prefs = await SharedPreferences.getInstance();
    final all = prefs.getStringList(_importantKey) ?? const <String>[];
    return all.length <= limit ? all : all.sublist(all.length - limit);
  }

  /// 清空（自检页的「清空日志」）。
  static Future<void> clearAll() async {
    _ring.clear();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_importantKey);
    } catch (_) {
      // 同上：存储不可用不影响主流程。
    }
  }

  /// 裁剪长文本，保留可辨认的开头。
  ///
  /// 刻意保留**开头**而不是结尾：题干的关键限定词（「驾驶机动车」「不按规定」
  /// 等）都在前面，匹配成功与否往往看它。
  static String snip(String raw) {
    final oneLine = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (oneLine.length <= _snippetMax) return oneLine;
    return '${oneLine.substring(0, _snippetMax)}…';
  }

  /// 写一条诊断日志。
  ///
  /// [stage] 见 [QuizDiagStage]；[fields] 建议用 `k=v` 形式的短串。
  static void log(
    QuizDiagStage stage,
    String message, {
    Map<String, Object?> fields = const {},
    LogLevel level = LogLevel.info,
  }) {
    if (!enabled) return;

    final suffix = fields.isEmpty
        ? ''
        : ' ${fields.entries.map((e) => '${e.key}=${e.value}').join(' ')}';

    final line = '${stage.tag} $message$suffix';
    _remember('${_stamp()} $line', level);
    // 双写：AppLogger 负责落盘与日志页检索，debugPrint 负责现场直读。
    AppLogger.instance.logTo(LogChannel.quiz, line, level: level);
    debugPrint('[QuizDiag][${stage.tag}] $message$suffix');
  }

  /// 便捷：记录一次「未命中/被拦下」这类需要用户一眼看到的问题。
  static void warn(
    QuizDiagStage stage,
    String message, {
    Map<String, Object?> fields = const {},
  }) =>
      log(stage, message, fields: fields, level: LogLevel.warn);
}

/// 识别 → 判断 → 匹配 链路的阶段划分。
///
/// 按**用户报障时实际会问的问题**切，而不是按代码模块切：
/// - 「字识别对了吗」→ PARSE
/// - 「题目在题库里吗、匹配打分多少」→ MATCH
/// - 「为什么重复搜/被拦了」→ THROTTLE
/// - 「几个来源谁赢了」→ SOURCE
/// - 「最终到底出没出答案」→ RESULT
enum QuizDiagStage {
  /// OCR / 无障碍文本 → 题干、选项、答案的解析结果。
  parse('PARSE'),

  /// 题库检索与相似度打分：候选数、最佳分、是否达阈值。
  match('MATCH'),

  /// 节流判断：是否被拦、拦的依据、指纹口径。
  throttle('THROTTLE'),

  /// 来源竞争：本地题库 / 外部 API / OCR 兜底的排名裁决与切题重置。
  source('SOURCE'),

  /// 最终结果：是否展示、展示什么、耗时。
  result('RESULT'),

  /// 题图感知哈希相关。
  image('IMAGE');

  const QuizDiagStage(this.tag);

  final String tag;
}

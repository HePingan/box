// 复刻真机 21:07:47 那次检索：卷面「以下选项中，车辆自动刹车辅助系统的英文缩写是什么？」
// 日志给出 7 条候选分数：98/94/93/80/79/76/75，HIT n=2 答案 AEB。
// 目的：确认 decisiveWinner 为什么没成立（98 领先第二名 4 分，阈值要 ≥5）。
import 'dart:convert';
import 'dart:io';

import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

void main() async {
  const probe = '以下选项中，车辆自动刹车辅助系统的英文缩写是什么？';
  const opts = ['AEB', 'BSD', 'FCW', 'ACC'];
  final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
  final r = await engine.search(probe, probeOptions: opts);
  print('ok=${r.isSuccess} answers=${r.answers.length}');
  for (final a in r.answers) {
    print('  conf=${a.confidence} ans=${a.correctAnswer}');
    print('    text=${a.text.replaceAll('\n', ' | ')}');
  }
}

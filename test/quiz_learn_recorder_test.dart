// 「答错自动入库」落库层测试。
//
// 重点不在"能存进去"，而在**不该存的时候一条都不能存**：
// 错一次会污染题库，而题库是越用越准的地基。
//
// 注意：本文件只测**纯逻辑 + 源码契约**，不碰 sqflite（单测环境无 DB）。
// DB 往返由真机验收覆盖。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_answer_readback.dart';
import 'package:box/features/quiz_plugin/domain/quiz_learn_recorder.dart';

const _recorderPath =
    'lib/features/quiz_plugin/domain/quiz_learn_recorder.dart';

String _src() => File(_recorderPath).readAsStringSync();

const _moneyOpts = ['20-200元', '200-500元', '1000-2000元', '2000元以上'];

QuizAnswerReadback _wrong() => QuizAnswerReadbackParser.parse(
      '您选择 B\n答案：A',
      options: _moneyOpts,
    );

void main() {
  group('① 数据不完整的题一条都不能入库', () {
    test('题干为空 → skipped', () async {
      final r = await QuizLearnRecorder.record(
        question: '',
        options: const ['A项', 'B项'],
        readback: _wrong(),
        questionType: 'single_choice',
      );
      expect(r.kind, QuizLearnKind.skipped);
      expect(r.wrote, isFalse);
      expect(r.reason, contains('题干'));
    });

    test('没有「答案：」行 → skipped', () async {
      final r = await QuizLearnRecorder.record(
        question: '某题干内容足够长',
        options: const ['A项', 'B项'],
        readback: const QuizAnswerReadback.unknown(),
        questionType: 'single_choice',
      );
      expect(r.kind, QuizLearnKind.skipped);
      expect(r.reason, contains('答案'));
    });

    test('选项不足 2 项 → skipped（采集不全）', () async {
      final r = await QuizLearnRecorder.record(
        question: '某题干内容足够长',
        options: const ['只有一项'],
        readback: _wrong(),
        questionType: 'single_choice',
      );
      expect(r.kind, QuizLearnKind.skipped);
      expect(r.reason, contains('选项'));
    });

    test('答案不在卷面选项里 → skipped（跨题串答案）', () async {
      // 用户 12-01 截图：题面是「临时号牌多少日作废」，答案却是「港湾式停靠站」
      final rb = QuizAnswerReadbackParser.parse(
        '您选择 A\n答案：港湾式停靠站',
        options: const ['五日', '三日', '一日', '二日'],
      );
      final r = await QuizLearnRecorder.record(
        question: '机动车所有人自收到机动车号牌之日起多少日后，临时行驶车号牌作废？',
        options: const ['五日', '三日', '一日', '二日'],
        readback: rb,
        questionType: 'single_choice',
      );
      expect(r.kind, QuizLearnKind.skipped);
      // 文案 2026-12-02 改为「无法映射到卷面选项」：字母答案要先映射成正文，
      // 映射不到和"不在选项里"是同一条防线，统一成一个出口更容易守。
      expect(r.reason, contains('无法映射到卷面选项'));
    });
  });

  group('② 判定门槛：没答错默认不入库', () {
    test('verdict=unknown 且未开启见答案即入库 → skipped', () async {
      final rb = QuizAnswerReadbackParser.parse(
        '答案：20-200元',
        options: _moneyOpts,
      );
      final r = await QuizLearnRecorder.record(
        question: '某题干内容足够长',
        options: _moneyOpts,
        readback: rb,
        questionType: 'single_choice',
      );
      expect(r.kind, QuizLearnKind.skipped);
      expect(r.reason, contains('未答错'));
    });

    test('用户答对了（默认策略）→ skipped，不重复记', () async {
      final rb = QuizAnswerReadbackParser.parse(
        '您选择 A\n答案：20-200元',
        options: _moneyOpts,
      );
      expect(rb.isCorrect, isTrue);
      final r = await QuizLearnRecorder.record(
        question: '某题干内容足够长',
        options: _moneyOpts,
        readback: rb,
        questionType: 'single_choice',
      );
      expect(r.kind, QuizLearnKind.skipped);
    });
  });

  group('③ 前置校验的源码契约', () {
    test('校验顺序：题干 → 答案 → 选项 → 判定 → 答案落位', () {
      final src = _src();
      final gate = src.substring(
        src.indexOf('// ---------- 1) 前置校验'),
        src.indexOf('// ---------- 2) 找题库里是否已有这道题'),
      );
      final stemIdx = gate.indexOf('题干为空');
      final ansIdx = gate.indexOf('没读到「答案：」行');
      final optIdx = gate.indexOf('选项只有');
      final verdictIdx = gate.indexOf('未答错且未开启');
      final inOptsIdx = gate.indexOf('无法映射到卷面选项');
      for (final (name, idx) in [
        ('题干', stemIdx),
        ('答案', ansIdx),
        ('选项', optIdx),
        ('判定', verdictIdx),
        ('答案落位', inOptsIdx),
      ]) {
        expect(idx, greaterThan(0), reason: '$name 校验缺失');
      }
      expect(stemIdx < ansIdx, isTrue);
      expect(ansIdx < optIdx, isTrue);
      expect(optIdx < verdictIdx, isTrue);
      expect(verdictIdx < inOptsIdx, isTrue,
          reason: '判定门槛必须早于"答案是否在选项里"，'
              '否则没答错的题会先被算成跨题串答案，日志误导');
    });
  });

  group('④ 「同一道题」必须同时比题干和选项', () {
    test('isSameQuestion 同时用 _stemKey 与 _optionsKey', () {
      final src = _src();
      final start = src.indexOf('static bool isSameQuestion');
      final end = src.indexOf('static Future<QuizLearnOutcome> record');
      expect(start, greaterThan(0));
      final fn = src.substring(start, end);
      expect(fn.contains('_stemKey'), isTrue);
      expect(fn.contains('_optionsKey'), isTrue,
          reason: '只比题干会把「这个标志是何含义？」整批图片题的答案写成一个');
    });

    test('同题多答案互斥时不猜', () {
      final src = _src();
      expect(src.contains('答案互斥'), isTrue);
      expect(src.contains('conflictingIds'), isTrue);
    });
  });

  group('⑤ 改答案时必须标记为未推送', () {
    test('改答案后 syncStatus 置 local_only 并清 remoteSubmissionId', () {
      final src = _src();
      final idx = src.indexOf('// ---------- 改答案');
      expect(idx, greaterThan(0));
      final block = src.substring(idx, (idx + 1000).clamp(0, src.length));
      expect(block.contains('QuizSyncStatus.localOnly'), isTrue,
          reason: '改过的答案还没推服务端，UI 不能显示「已上云」');
      expect(block.contains('clearRemoteSubmissionId'), isTrue,
          reason: '旧的服务端投稿 id 已失效，必须清掉');
    });

    test('改答案要保留旧答案便于展示与回滚', () {
      final src = _src();
      expect(src.contains('previousAnswer'), isTrue);
    });
  });

  group('⑥ 分类可分开统计（用户明确要求）', () {
    test('四类齐全', () {
      expect(QuizLearnKind.values, contains(QuizLearnKind.newQuestion));
      expect(QuizLearnKind.values, contains(QuizLearnKind.answerUpdated));
      expect(QuizLearnKind.values, contains(QuizLearnKind.alreadyKnown));
      expect(QuizLearnKind.values, contains(QuizLearnKind.skipped));
      expect(QuizLearnKind.values.length, 4);
    });

    test('label 是中文可直接显示', () {
      const o = QuizLearnOutcome(
        kind: QuizLearnKind.answerUpdated,
        reason: 'x',
      );
      expect(o.label, '改答案');
      expect(
        const QuizLearnOutcome(kind: QuizLearnKind.newQuestion, reason: 'x')
            .label,
        '新题',
      );
    });
  });
}

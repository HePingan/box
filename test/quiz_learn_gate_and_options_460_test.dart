// 460：真机日志（2026-12-05T16:51）暴露的两个「修复没生效」根因。
//
// ## 根因 1：学习链路第一行静默 return，整条链路被掐掉
//
// 日志里读屏连续成功三次（answer=A / B / 空），题库 3698 题一条没涨，
// **且日志里完全没有「学习」字样** —— 因为：
//
//   static Future<void> _maybeLearnFromCapture(...) async {
//     ...
//     if (!config.learnOnWrong) return;      // ← 静默，无日志
//
// `QuizLearnRecorder.record` 全项目只有这一个调用点，
// `learnOnWrong` 默认 false（quiz_config.dart:46）⇒ **新装必踩**。
// 自检页也从不显示这个开关，用户只能看到「新题永远不涨」。
//
// 修法：① 这条 return 必须写日志；② 自检页必须显示开关状态。
//
// ## 根因 2：options 来源错了，459 的字母映射拿不到选项
//
// 真机每一行都是 `PARSE parsed ... opts=0 sawOpt=false`：
// 考试模式下选项画在 Canvas 上，无障碍层读不到。
//
//   459 的修法：resolveAnswerText('A', options)  → 需要 options 非空
//   实际传入：  parsed.options                  → 空
//
// 于是 AI 回的裸字母 "A" 映射失败（返回 ''），退化成用字面 "A"，
// 与题库「交通事故管理」仍然对不上 ⇒ reject。
//
// 修法：卷面抽不到选项时，用 AI 视觉读出的 `answers[0].options`
// （`_visionResultToQuizResult` 已经填好）。
//
// 本文件只断言「能静态验证的契约」+「纯函数映射」，
// 因为 options 回退发生在 async 方法内部、依赖 config 与 DB。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_learn_recorder.dart';

void main() {
  group('★ 根因 1：学习链路的第一个分叉点必须留痕', () {
    late String src;

    setUpAll(() async {
      // 源码契约测试：断言的必须是「正在执行的那段代码」，
      // 所以定位一律带语法特征，不用裸 contains。
      src = await _readSource(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      );
    });

    test('learnOnWrong 为假时不能静默 return，必须写日志', () {
      // 锚点：那句 if 本身（带分号与换行，避免命中注释里的提及）
      final anchor = src.indexOf('if (!config.learnOnWrong) {');
      expect(
        anchor,
        greaterThan(0),
        reason: '★ 必须改成带花括号的分支体，否则没法在里面写日志；'
            '裸 `return;` 就是这个 bug 的形态',
      );

      // 从锚点向后取一小段，里面必须出现日志调用
      final window = src.substring(anchor, (anchor + 600).clamp(0, src.length));
      expect(
        window.contains('QuizDiag.log'),
        isTrue,
        reason: '★ 这一行以前是静默 return —— 真机日志里整条学习链路'
            '一句话都没有，导致「没触发/被拦下/逻辑写错」三种故障无法区分',
      );
      expect(
        window.contains('学习跳过'),
        isTrue,
        reason: '日志文案要一眼能搜到「学习」二字',
      );
    });

    test('自检页必须显示 learnOnWrong 状态（否则用户无从察觉）', () async {
      final selfCheck = await _readSource(
        'lib/features/quiz_plugin/presentation/quiz_plugin_self_check_page.dart',
      );
      expect(
        selfCheck.contains('learnOnWrong'),
        isTrue,
        reason: '★ 这个开关默认 false 且是 record() 的唯一闸口，'
            '自检页不显示它 = 用户永远查不到「新题不涨」的原因',
      );
      expect(
        selfCheck.contains('自动学习'),
        isTrue,
        reason: '要给用户一个能看懂的行标题',
      );
    });
  });

  group('★ 根因 2：卷面选项为空时必须回退到 AI 视觉选项', () {
    late String src;

    setUpAll(() async {
      src = await _readSource(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      );
    });

    test('options 不能只取 parsed.options（考试模式下为空）', () {
      // 旧代码特征：`final options = parsed.options;` —— 一旦出现就是回退逻辑丢了
      expect(
        src.contains('final options = parsed.options;'),
        isFalse,
        reason: '★ 裸取 parsed.options 就是 459 失效的原因：'
            '真机 opts=0，字母映射拿不到选项',
      );

      final anchor = src.indexOf('final parsed = OcrQuizParser.parse(question);');
      expect(anchor, greaterThan(0), reason: '锚点=语句本身');

      final window = src.substring(anchor, (anchor + 1400).clamp(0, src.length));
      expect(
        window.contains('visionResult'),
        isTrue,
        reason: '★ 回退源必须是 AI 的 QuizResult',
      );
      expect(
        window.contains('options'),
        isTrue,
        reason: '要从 answers.first.options 取',
      );
    });

    test('AI 返回的 options 确实被解析进 QuizAnswer', () {
      // 直接构造，验证契约：QuizAnswer.options 存在且可用
      const ans = QuizAnswer(
        text: 'A',
        confidence: 0.95,
        source: 'AI读屏',
        options: ['A. 交通事故管理', 'B. 事故易发路段'],
      );
      expect(ans.options.length, 2);
      expect(ans.options.first, 'A. 交通事故管理');
    });
  });

  group('★ 端到端：真机那三条日志走 460 逻辑后的结果', () {
    // 日志里 AI 实际返回（16:51:07 / 16:51:31）
    const aiOptions = [
      'A. 交通事故管理',
      'B. 事故易发路段',
      'C. 注意危险',
      'D. 施工路段',
    ];

    test('AI 回 "A" + 有视觉选项 ⇒ 映射出对应选项（不再写裸字母）', () {
      final mapped = QuizLearnRecorder.resolveAnswerText('A', aiOptions);
      // ⚠️ 注意：resolveAnswerText 返回的是**卷面完整选项**（含 "A. " 前缀），
      // 入库时由 matchedOption 承担，比对时由 normalizeOption 去前缀。
      // 断言"不带裸字母"而不是"等于纯正文" —— 后者是我一开始的错判。
      expect(mapped, 'A. 交通事故管理');
      expect(mapped, isNot('A'));
      expect(mapped, isNotEmpty);
    });

    test('AI 回 "B" ⇒ 正确映射到第二个选项', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('B', aiOptions),
        'B. 事故易发路段',
      );
    });

    test('★ 对照组：没有视觉选项时映射失败（这正是 459 的死因）', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('A', const []),
        isEmpty,
        reason: 'parsed.options 为空 ⇒ 映射不出正文 ⇒ 459 的修复无效',
      );
    });

    test('映射后与题库归一化口径一致（空格/前缀/大小写都不影响）', () {
      final mapped = QuizLearnRecorder.resolveAnswerText('A', aiOptions);
      final bank = '交通事故管理';
      expect(
        QuizBankTextNormalizer.normalizeOption(mapped),
        QuizBankTextNormalizer.normalizeOption(bank),
        reason: '459 归一化 + 460 选项回退，两者必须配合才成立',
      );
    });
  });
}

/// 读仓库内源码（契约测试）。
Future<String> _readSource(String relPath) async {
  final f = File(relPath);
  if (!f.existsSync()) {
    fail('读不到源码：$relPath（契约测试依赖仓库布局，请在仓库根跑）');
  }
  return f.readAsString();
}

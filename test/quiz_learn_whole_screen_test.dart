import 'package:flutter_test/flutter_test.dart';

import 'package:box/features/quiz_plugin/domain/quiz_answer_readback.dart';
import 'package:box/features/quiz_plugin/domain/quiz_learn_recorder.dart';

/// ⚠️ 2026-12-02 真机事故回归守门（两个独立缺陷）。
///
/// **缺陷 A：学习链路看不到答案行**
/// 真机 18:41 现场日志：
///   rawLines=5 lines=5 opts=4 answer=(空) sawOpt=false
///   RESULT 学习入库：跳过 verdict=unknown reason=没读到「答案：」行
/// 但屏幕截图明明有 `答案 D` / `您选 C 未命中`。
/// 根因：原生 `raw` 用的是**框选区域裁剪后**的 candidates，答案栏在区域外。
/// 修法：学习链路单独做整屏采集（`collectText(root, out, 0, null)`）。
///
/// **缺陷 B：判定器认不出「您选 C」**
/// 驾考宝典文案是「您选 C」，不是「您选择 C」。原正则只写了 `选择`：
///   correctText 能取到「答案 D」，但 chosenLetter 恒为 null
///   ⇒ evidence=no-verdict ⇒ verdict=unknown ⇒ 永不入库
/// 真机 4 次捕获全 unknown，根因在此。
///
/// **缺陷 C：字母答案无法落库**
/// 解析区答案是字母（`答案 D`），题库存正文（`硬路肩允许行驶起点`）。
/// 不映射就直接 `_sameOption(o, 'D')` → 恒空 → 判「跨题串答案」拒绝入库。
void main() {
  const fourOptions = ['只准直行', '分流处', '车道数增加', '硬路肩允许行驶起点'];

  group('缺陷 B：判定器必须认出真机文案', () {
    test('「答案 D」+「您选 C 未命中」→ 明确答错', () {
      // 真机屏幕实际内容（截图 2026-12-02 18:41）
      const raw = '单选\n'
          '这个标志是何含义？\n'
          '只准直行\n'
          '分流处\n'
          '车道数增加\n'
          '硬路肩允许行驶起点\n'
          '答案 D\n'
          '您选 C 未命中\n'
          '本题技巧 蓝色指示标';

      final r = QuizAnswerReadbackParser.parse(raw, options: fourOptions);

      expect(r.verdict, QuizAnswerVerdict.wrong,
          reason: '答案 D + 您选 C = 明确答错');
      expect(r.chosenLetter, 'C');
      expect(r.chosenText, '车道数增加');
      // 注意：判定层返回字母是**正常的**，映射成正文由记录器负责（缺陷 C）
      expect(r.correctText, 'D');
    });

    test('「您选择 C」完整写法仍然有效（不能为修真机把旧格式改坏）', () {
      final r = QuizAnswerReadbackParser.parse(
        '题干\n答案：B\n您选择 C',
        options: fourOptions,
      );
      expect(r.verdict, QuizAnswerVerdict.wrong);
      expect(r.chosenLetter, 'C');
    });

    test('「答案：C」窄格式（带冒号）也能识别', () {
      final r = QuizAnswerReadbackParser.parse(
        '题干内容在这里\n答案：C\n您选择 B',
        options: fourOptions,
      );
      expect(r.verdict, QuizAnswerVerdict.wrong);
      expect(r.chosenLetter, 'B');
      expect(r.correctText, 'C');
    });

    test('答对 → correct，不是 wrong', () {
      final r = QuizAnswerReadbackParser.parse(
        '答案：C\n您选择 C',
        options: fourOptions,
      );
      expect(r.verdict, QuizAnswerVerdict.correct);
    });

    test('没有答案行时绝不猜（unknown）', () {
      final r = QuizAnswerReadbackParser.parse(
        '这个标志是何含义？\n只准直行\n分流处\n车道数增加\n硬路肩允许行驶起点',
        options: fourOptions,
      );
      expect(r.verdict, QuizAnswerVerdict.unknown,
          reason: '读不到答案就必须 unknown，宁可不入库');
    });

    test('只有答案行、没有作答记录 → unknown（不能猜用户选了什么）', () {
      // 这是关键防线：看到答案 ≠ 知道对错
      final r = QuizAnswerReadbackParser.parse(
        '题干\n答案：C',
        options: fourOptions,
      );
      expect(r.verdict, QuizAnswerVerdict.unknown);
      expect(r.chosenLetter, isNull);
    });
  });

  group('缺陷 C：字母答案必须映射成选项正文', () {
    test('纯字母 D → 第 4 项正文', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('D', fourOptions),
        '硬路肩允许行驶起点',
      );
    });

    test('字母 + 前缀（D. / D、 / D：）都能认', () {
      for (final raw in ['D.', 'D、', 'D：', 'D)', 'D．']) {
        expect(
          QuizLearnRecorder.resolveAnswerText(raw, fourOptions),
          '硬路肩允许行驶起点',
          reason: '形态 $raw 应映射到第 4 项',
        );
      }
    });

    test('小写字母也能认', () {
      expect(QuizLearnRecorder.resolveAnswerText('c', fourOptions), '车道数增加');
    });

    test('文本形态答案原样对上选项', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('车道数增加', fourOptions),
        '车道数增加',
      );
    });

    test('越界字母 → 空串（不猜，交调用方拒绝入库）', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('H', fourOptions),
        '',
        reason: 'H 超出 4 个选项，必须返回空让上层拒绝',
      );
    });

    test('乱七八糟的文本 → 空串', () {
      for (final raw in ['', '   ', '解析内容', '未命中']) {
        expect(QuizLearnRecorder.resolveAnswerText(raw, fourOptions), '');
      }
    });
  });

  group('端到端：真机场景应产出正确正文答案', () {
    test('答案 D + 您选 C → 记录器拿到「硬路肩允许行驶起点」', () {
      final r = QuizAnswerReadbackParser.parse(
        '答案 D\n您选 C 未命中',
        options: fourOptions,
      );
      expect(r.verdict, QuizAnswerVerdict.wrong);
      // 模拟记录器第 1 步
      final ans = QuizLearnRecorder.resolveAnswerText(
        r.correctText,
        fourOptions,
      );
      expect(ans, '硬路肩允许行驶起点');
      expect(r.chosenText, '车道数增加');
      // 用户的错误选择正是题库存的错答案 —— 这条入库后会把答案改对
      expect(r.chosenText, isNot(ans));
    });
  });
}

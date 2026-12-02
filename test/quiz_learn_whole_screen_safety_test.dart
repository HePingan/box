import 'package:flutter_test/flutter_test.dart';

import 'package:box/features/quiz_plugin/domain/quiz_answer_readback.dart';

/// ⚠️ 整屏采集的安全边界。
///
/// 修「学习链路看不到答案行」时，把 `raw` 从「框选区域文本」
/// 换成了「整屏文本」（`collectText(root, out, 0, null)`）。
/// 整屏意味着**多出很多不该被当答案的文字**，必须逐条守住：
///
///   1. 别的 App 浮层/通知条上恰好有「答案：xxx」→ 不能采信
///   2. 题干里本身含「答案」字样 → 不能当成答案行
///   3. 解析区「解析：答案选B是因为…」→ 不能当成答案行
///   4. 一屏里出现多个答案行（翻页残留）→ 取第一条且不崩
///
/// 判据：`_answerLine` 是**行首锚定**（`^\s*(?:答案|正确答案|参考答案)`），
/// 且长度有限；一旦放宽就会把这些噪声吃进来。
void main() {
  const opts = ['甲选项', '乙选项', '丙选项', '丁选项'];

  group('整屏噪声不能冒充答案', () {
    test('题干里含「答案」二字不算答案行', () {
      final r = QuizAnswerReadbackParser.parse(
        '这道题的正确答案应该怎么判断？\n甲选项\n乙选项\n丙选项\n丁选项',
        options: opts,
      );
      expect(r.correctText, '',
          reason: '行首不是「答案」标签，不能当答案行');
      expect(r.verdict, QuizAnswerVerdict.unknown);
    });

    test('解析文字「解析：答案选B」不算答案行', () {
      final r = QuizAnswerReadbackParser.parse(
        '题干\n甲选项\n乙选项\n解析：答案选B是因为路口要减速\n您选择 A',
        options: opts,
      );
      expect(r.correctText, '',
          reason: '「解析：」开头不是答案标签');
      // 没读到答案行 → 不能判对错
      expect(r.verdict, QuizAnswerVerdict.unknown);
    });

    test('一屏多个答案行时取第一条（翻页残留不崩溃）', () {
      final r = QuizAnswerReadbackParser.parse(
        '答案：A\n您选择 B\n'
        '（上一题残留）答案：C',
        options: opts,
      );
      expect(r.correctText, 'A');
      expect(r.verdict, QuizAnswerVerdict.wrong);
    });

    test('跨题串答案的典型形态：答案行与作答行不匹配 → 交给上层拒绝', () {
      // 这是真机历史事故：悬浮窗显示上一题答案，用户照选答错。
      // 此时若把「答案：A」当成本题答案，就会把 A 学成正确答案 → 污染题库。
      // 判定层无法区分"这行属不属于本题"，但要保证**能判出对错**，
      // 由记录器用「答案是否在卷面选项里」做二次拦截。
      final r = QuizAnswerReadbackParser.parse(
        '本题题干\n甲选项\n乙选项\n丙选项\n丁选项\n'
        '答案：港湾式停靠站\n您选择 A',
        options: opts,
      );
      // 「港湾式停靠站」不在四个选项里 → 记录器会拒绝入库
      expect(r.correctText, '港湾式停靠站');
      expect(r.verdict, QuizAnswerVerdict.wrong);
      // 关键：记录器侧必须能识别这种越界（由 quiz_learn_recorder 测试守）
    });

    test('纯空白 / 空串 → unknown 且不崩', () {
      for (final raw in ['', '   ', '\n\n\n']) {
        final r = QuizAnswerReadbackParser.parse(raw, options: opts);
        expect(r.verdict, QuizAnswerVerdict.unknown);
        expect(r.correctText, '');
      }
    });
  });

  group('答案行形态兼容（不同驾考 App 文案）', () {
    test('「答案 D」空格分隔', () {
      final r = QuizAnswerReadbackParser.parse('题干\n答案 D', options: opts);
      expect(r.correctText, 'D');
    });

    test('「答案：D」冒号分隔', () {
      final r = QuizAnswerReadbackParser.parse('题干\n答案：D', options: opts);
      expect(r.correctText, 'D');
    });

    test('「正确答案 D」', () {
      final r = QuizAnswerReadbackParser.parse('题干\n正确答案 D', options: opts);
      expect(r.correctText, 'D');
    });

    test('「参考答案：D」', () {
      final r = QuizAnswerReadbackParser.parse('题干\n参考答案：D', options: opts);
      expect(r.correctText, 'D');
    });

    test('答案行带解析时剥掉解析部分', () {
      final r = QuizAnswerReadbackParser.parse(
        '题干\n答案：甲选项 解析：因为这样',
        options: opts,
      );
      expect(r.correctText, '甲选项');
    });
  });
}

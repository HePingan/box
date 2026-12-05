// 2026-12-05 「未命中态泄漏答案」缺陷的回归测试。
//
// 真机事故（两次以上记 12 分那题）：
//   卷面判分行 = 「答案 A 您选择 C」，本地题库正确答案是 A；
//   悬浮窗徽章灰「未命中」，正文却是「答案：C」—— C 是用户选的，不是答案。
//
// 四处成因，四处都必须钉死：
//   A1 Kotlin missDisplayAnswer 原样输出上游 reason（可能是「答案：C」）
//   A2 Kotlin compactAnswerForExam 兜底把任意首行强加上「答案：」前缀
//   A3 Dart _pushMiss 入口接受任何 answers（含「答案：C」）
//   B1 _choiceMarkerTail 只锚 $，中间态「您选择 C」不被剥离 ⇒ correctText 脏
//   B2 取字母规则必须「有歧义就拒答」，不许猜
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_answer_readback.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';

const _opts = ['30日', '40日', '10日', '20日'];

void main() {
  group('B1 中间态作答标记必须被剥离（旧版只锚行尾漏剥）', () {
    test('「答案 A 您选择 C」剥成「答案 A」，答案段不留用户的选择', () {
      final r = QuizAnswerReadbackParser.parse(
        '小型汽车驾驶人在一个记分周期内两次以上达到12分的，'
        '车辆管理所应在驾驶人科目一考试合格多少日后对其进行科目三考试？\n'
        '答案 A 您选择 C',
        options: _opts,
      );
      // 答案段必须是 A（=题库正确答案），绝不能变成 C。
      expect(r.correctText, isNot(contains('您选择')),
          reason: '作答标记必须从 correctText 里剥干净');
      expect(r.correctText, isNot(contains('C')),
          reason: '用户选的 C 绝不能残留在答案段');
      expect(r.correctText.trim(), 'A');
    });

    test('「A 您选择 C」（无「答案」前缀）不把用户选择当答案', () {
      // 这种行本身不是「答案行」，解析器不认它是答案段 —— 关键是不能
      // 让它把 chosenLetter 当成 correctText 吐出来。
      final r = QuizAnswerReadbackParser.parse('A 您选择 C', options: _opts);
      expect(r.correctText, isNot('C'));
      expect(r.correctText, isNot(contains('您选择')));
    });

    test('全角冒号 / 你 / 我 / 已选择 各种变体', () {
      for (final (raw, want) in [
        ('答案：A 您选择 C', 'A'),
        ('答案 A 你选 C', 'A'),
        ('答案 B 已选择 D', 'B'),
        ('答案 A（您选择C）', 'A'),
      ]) {
        final r = QuizAnswerReadbackParser.parse(raw, options: _opts);
        expect(r.correctText.replaceAll(RegExp(r'^答案[:：]?\s*'), '').trim(),
            want,
            reason: '「$raw」答案段应只剩 $want，实得「${r.correctText}」');
      }
    });

    test('不含作答标记的纯答案不受影响', () {
      final r = QuizAnswerReadbackParser.parse('答案：C', options: _opts);
      expect(r.correctText, contains('C'));
    });
  });

  group('B2 同串多字母必须拒答（绝不猜是哪一个）', () {
    test('剥离后仍出现 A 与 C 两个字母 ⇒ unknown，不是 correct/wrong', () {
      // 故意构造剥不掉的脏串：两个字母都在答案段里。
      final r = QuizAnswerReadbackParser.parse(
        '答案 AC',
        options: _opts,
      );
      expect(r.verdict, QuizAnswerVerdict.unknown,
          reason: '「答案 AC」自相矛盾，无法判定对错时必须拒答');
    });

    test('「答案 A C」中间只有空格也拒答', () {
      final r = QuizAnswerReadbackParser.parse('答案 A C', options: _opts);
      expect(r.verdict, QuizAnswerVerdict.unknown);
    });

    test('单一字母答案正常判定对错（不误伤）', () {
      final r = QuizAnswerReadbackParser.parse(
        '答案：A\n您选择 C',
        options: _opts,
      );
      expect(r.verdict, QuizAnswerVerdict.wrong,
          reason: '答案 A / 选择 C ⇒ 明确答错，不该判 unknown');
      expect(r.correctText, contains('A'));
      expect(r.chosenLetter, 'C');
    });

    test('含英文单词的答案不被误判成多字母歧义', () {
      for (final raw in ['答案：Confidence', '答案：ABS 系统', '答案：20元以上']) {
        final r = QuizAnswerReadbackParser.parse(raw, options: _opts);
        expect(r.verdict, isNot(QuizAnswerVerdict.correct),
            reason: '「$raw」不应被当成某个字母答案判对');
        expect(r.evidence, isNot(contains('ambiguous-letters')),
            reason: '「$raw」不是多字母歧义，不该走歧义分支');
      }
    });
  });

  group('A3 miss 态入口守卫（sanitizeMissAnswers）', () {
    test('「答案：C」这类断言被替换成标准未命中提示', () {
      for (final bad in [
        '答案：C',
        '答案C',
        '正确答案A',
        'C',
        '答案：C · 点右上角紫色 AI 重试',
      ]) {
        final out =
            QuizPluginEntry.sanitizeMissAnswers(bad);
        expect(out, isNotNull, reason: '「$bad」必须被拦下');
        expect(out, isNot(contains('答案：')),
            reason: '替换后不能再出现「答案：」断言');
        expect(out, isNot(contains('答案C')));
      }
    });

    test('正常 miss 文案不被改写（不误伤）', () {
      for (final ok in [
        '未搜到答案。点右上角紫色 AI 按钮，用 AI 联网搜题。',
        'AI 读屏未成功：timeout',
        '未搜到答案 · 点右上角紫色 AI 重试 · 或用 ⋯ →「录入题目」',
        '答案：Confidence 低',
      ]) {
        expect(QuizPluginEntry.sanitizeMissAnswers(ok), isNull,
            reason: '「$ok」是合规 miss 文案，不该被改写');
      }
    });

    test('空串不触发（保持上游原样）', () {
      expect(QuizPluginEntry.sanitizeMissAnswers(''), isNull);
      expect(QuizPluginEntry.sanitizeMissAnswers('   '), isNull);
    });
  });
}
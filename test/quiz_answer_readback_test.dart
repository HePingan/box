// 2026-12-01 「答错自动入库」功能的判定层测试。
//
// 这是整套功能的地基：判错方向会把错答案写进题库，越用越错。
// 所以单独测透，特别是"判不出就别判"这条硬约束。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_answer_readback.dart';

const _opts = ['20-200元', '200-500元', '1000-2000元', '2000元以上'];

void main() {
  group('① 「您选择 X」必须被读出来（原来被当噪声丢掉）', () {
    test('您选择 B', () {
      final r = QuizAnswerReadbackParser.parse(
        '机动车驾驶人补领驾驶证后，继续使用原机动车驾驶证，处多少元罚款？\n'
        '您选择 B\n答案：20-200元',
        options: _opts,
      );
      expect(r.chosenLetter, 'B');
      expect(r.chosenText, '200-500元');
    });

    test('你的选择是C / 已选择 D / 我的选择：A 都能读', () {
      for (final (line, letter) in [
        ('你的选择是C', 'C'),
        ('已选择 D', 'D'),
        ('我的选择：A', 'A'),
      ]) {
        final r = QuizAnswerReadbackParser.parse(line, options: _opts);
        expect(r.chosenLetter, letter, reason: '「$line」应读出 $letter');
      }
    });

    test('「答案：B」不能被误当成「您选择 B」', () {
      final r = QuizAnswerReadbackParser.parse(
        '答案：B\n解析：xxx',
        options: _opts,
      );
      expect(r.chosenLetter, isNull,
          reason: '「答案」是 App 给的正确答案，不是用户作答；'
              '混为一谈会把"答对"判成"答错"');
    });
  });

  group('② 对错判定的优先级', () {
    test('「您选择 B」+「答案：A」→ 答错', () {
      final r = QuizAnswerReadbackParser.parse(
        '您选择 B\n答案：A',
        options: _opts,
      );
      expect(r.verdict, QuizAnswerVerdict.wrong);
    });

    test('「您选择 A」+「答案：A」→ 答对', () {
      final r = QuizAnswerReadbackParser.parse(
        '您选择 A\n答案：A',
        options: _opts,
      );
      expect(r.verdict, QuizAnswerVerdict.correct);
    });

    test('字母对不上时按正文比对（20-200元 / 20元以上200元以下 视为同一项）', () {
      final r = QuizAnswerReadbackParser.parse(
        '您选择 A\n答案：20元以上200元以下',
        options: _opts,
      );
      expect(r.verdict, QuizAnswerVerdict.correct,
          reason: '区间写法不同但数值等价，不能判成答错');
    });

    test('「回答错误」字样优先于文本比对', () {
      final r = QuizAnswerReadbackParser.parse(
        '您选择 A\n回答错误\n答案：20元以上200元以下',
        options: _opts,
      );
      expect(r.verdict, QuizAnswerVerdict.wrong,
          reason: 'App 明确说答错，就算选项正文看起来一样也以它为准');
    });

    test('「回答不正确」含「正确」子串，必须判成答错', () {
      final r = QuizAnswerReadbackParser.parse('回答不正确\n答案：A');
      expect(r.verdict, QuizAnswerVerdict.wrong,
          reason: '先判「错误」再判「正确」，顺序反了就误判');
    });
  });

  group('③ 判不出来绝不猜（硬约束）', () {
    test('只有题干和答案，没有作答痕迹 → unknown', () {
      final r = QuizAnswerReadbackParser.parse(
        '红色圆圈内标线含义是什么？\n答案：港湾式停靠站',
        options: const ['港湾式停靠站', '停车检查'],
      );
      expect(r.verdict, QuizAnswerVerdict.unknown,
          reason: '没看到「您选择」就说明用户还没作答（或没读到），'
              '此时不能认为"答对"');
      expect(r.isKnown, isFalse);
    });

    test('空输入 → unknown', () {
      expect(QuizAnswerReadbackParser.parse('').verdict,
          QuizAnswerVerdict.unknown);
      expect(QuizAnswerReadbackParser.parse('   ').verdict,
          QuizAnswerVerdict.unknown);
    });

    test('有答案但没作答、也没有对错字样 → unknown（不是 correct）', () {
      final r = QuizAnswerReadbackParser.parse('答案：20-200元', options: _opts);
      expect(r.verdict, QuizAnswerVerdict.unknown);
      expect(r.correctText, '20-200元', reason: '答案本身要能取到');
      expect(r.isCorrect, isFalse);
    });
  });

  group('④ 正确答案抽取（入库要用）', () {
    test('「答案：xxx 解析：…」只要答案部分', () {
      final r = QuizAnswerReadbackParser.parse(
        '答案：20元以上200元以下 解析：驾驶证补领后原证作废。',
      );
      expect(r.correctText, '20元以上200元以下');
    });

    test('「正确答案：」也认', () {
      final r = QuizAnswerReadbackParser.parse('正确答案：停车让行');
      expect(r.correctText, '停车让行');
    });

    test('「参考答案：」也认', () {
      final r = QuizAnswerReadbackParser.parse('参考答案：正确');
      expect(r.correctText, '正确');
    });

    test('答案行在题干之前也能取到', () {
      final r = QuizAnswerReadbackParser.parse(
        '答案：三日\n机动车所有人…多少日后作废？',
      );
      expect(r.correctText, '三日');
    });
  });

  group('⑤ 真机日志形态回归', () {
    test('20:38 那条（解析区题干为空）', () {
      // 用户日志：text="做题进度 68/100题 倒计时 36:37 继续答题"
      final r = QuizAnswerReadbackParser.parse(
        '做题进度 68/100题 倒计时 36:37 继续答题',
      );
      expect(r.verdict, QuizAnswerVerdict.unknown);
      expect(r.correctText, isEmpty);
    });

    test('20:36 那条（题干+选项挤成一行，尾带您选择）', () {
      final r = QuizAnswerReadbackParser.parse(
        '机动车所有人自收到机动车号牌之日起多少日后，临时行驶车号牌作废，'
        '不得继续使用？ 五日 三日 一日 二日 您选择 B 速记…',
        options: const ['五日', '三日', '一日', '二日'],
      );
      expect(r.chosenLetter, 'B');
      expect(r.chosenText, '三日');
      expect(r.verdict, QuizAnswerVerdict.unknown,
          reason: '这一段里没有「答案：」行，判不出对错');
    });

    test('21:07 那条（答错现场）', () {
      // 用户实际日志：answer=20-200元（解析到的），而图上 200-500 被标红叉
      final r = QuizAnswerReadbackParser.parse(
        '机动车驾驶人补领机动车驾驶证后，继续使用原机动车驾驶证，处多少元罚款？\n'
        '您选择 B\n答案：20-200元\n解析：驾驶证补领后原证作废。',
        options: _opts,
      );
      expect(r.chosenLetter, 'B', reason: 'B = 200-500元');
      expect(r.chosenText, '200-500元');
      expect(r.correctText, '20-200元');
      expect(r.verdict, QuizAnswerVerdict.wrong,
          reason: '这正是"答错→该入库"的那道题');
    });
  });

  group('⑥ evidence 要能复核', () {
    test('判定结果带 evidence 方便查日志', () {
      final r = QuizAnswerReadbackParser.parse(
        '您选择 B\n答案：A',
        options: _opts,
      );
      expect(r.evidence, contains('letter'));
      expect(r.evidence, contains('B'));
      expect(r.evidence, contains('A'));
    });
  });
}

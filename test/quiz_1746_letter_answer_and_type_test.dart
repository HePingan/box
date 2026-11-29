// 2026-11-29 17:46 真机日志（1.21.69+426）：同一道题，两个新问题。
//
// ## 问题一：我的判断题闸门把「答案是字母」的题误杀了
//
//   17:46:35 丢弃：判断题卷面命中非判断答案（题型串台） qid=quiz_0045aa20dd4f ans=A q=100
//   17:46:37 MATCH HIT n=1 score=0.81 qid=quiz_0045aa20dd4f q=93 o=67 ans=正确
//
// 同一个 qid，先被 426 新加的闸门丢掉，随后又放行并给出「正确」。
// q=100 说明题干逐字相同，它就是同一道题 —— 只是答案存成了字母 A。
// 我上一版的闸门只认「答案文字落在卷面选项里」，没考虑字母答案。
// 服务端 3616 条里确有 3 条答案是字母形态，必须支持。
//
// ## 问题二：选项没读到时，判断题被当成单选题，导致反复重试
//
//   PARSE parsed rawLines=3 lines=3 type=single_choice qLen=35 opts=0
//         sawOpt=false q="夜间在道路上会车时，应在距离 对向来车150米内将远光灯改为近光 灯。"
//   RESULT 无结果：引擎未命中，悬浮窗停在检索中     ← 连续 10 次
//
// 屏幕明明是判断题（A 正确 / B 错误），但这一帧 OCR 没读到选项。
// 解析器判断题型时依赖 `fullText.contains('判断')`，而「判断」被
// `_noiseExact` 当噪音行丢掉了 —— 解析器看不到题型标签。
// 于是题干被当单选题去匹配，选项集为空 → 选项分 0 → 一直未命中 + 反复重试。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/ocr_quiz_parser.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_config.dart';

QuizBankItem _tf(String id, String q, String a) => QuizBankItem(
      id: id,
      question: q,
      type: QuizQuestionType.trueFalse,
      options: const ['正确', '错误'],
      correctAnswer: a,
    );

const realStem = '夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。';

void main() {
  group('问题一：答案是字母的判断题不得被闸门误杀', () {
    test('答案存成 A 的判断题，q=100 时必须正常命中', () async {
      QuizBankCache.instance.assign([
        _tf('quiz_0045aa20dd4f', realStem, 'A'),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(realStem, probeOptions: const ['正确', '错误']);

      // ignore: avoid_print
      print('[字母答案] success=${r.isSuccess} refused=${r.isRefused} '
          'n=${r.answers.length} '
          'ans=${r.answers.map((a) => a.correctAnswer).toList()} err=${r.error}');

      expect(r.isSuccess, isTrue,
          reason: '题干逐字相同（q=100），答案是字母 A（= 第一个选项 正确），'
              '必须能正常作答。上一版当成「题型串台」误杀了');
      expect(r.answers.length, 1);
    });

    test('答案字母指向的选项不在卷面时仍然拒绝（保留防串台能力）', () async {
      QuizBankCache.instance.assign([
        // 四个选项的选择题，答案是 D，但卷面是判断题 A/B
        QuizBankItem(
          id: 'q_multi',
          question: realStem,
          type: QuizQuestionType.singleChoice,
          options: const ['甲', '乙', '丙', '丁'],
          correctAnswer: 'D',
        ),
      ]);
      final engine = QuizEngine(config: const QuizConfig(bankEnabled: true));
      final r = await engine.search(realStem, probeOptions: const ['正确', '错误']);

      // ignore: avoid_print
      print('[字母串台] refused=${r.isRefused} n=${r.answers.length} err=${r.error}');

      expect(r.answers, isEmpty,
          reason: '题库是四选一、答案是 D，卷面只有 A/B 两项 —— '
              '这是真正的题型串台，不能作答');
    });
  });

  group('问题二：选项没读到时仍要认出这是判断题', () {
    test('题干以句号结尾、无选项 → 识别为判断题（17:46 真机文本）', () {
      final parsed = OcrQuizParser.parse(
        '夜间在道路上会车时，应在距离 对向来车150米内将远光灯改为近光 灯。',
      );
      // ignore: avoid_print
      print('[无选项] type=${parsed.questionType} opts=${parsed.options} '
          'q="${parsed.question}"');

      expect(parsed.questionType, 'true_false',
          reason: '屏幕上这道题是 A 正确 / B 错误 的判断题，'
              '选项没读到时不能退化成单选题 —— 那会让选项分为 0，'
              '引擎永远判未命中并反复重试（日志里连续 10 次）');
    });

    test('正常读到 A 正确 / B 错误 时照旧识别为判断题', () {
      final parsed = OcrQuizParser.parse(
        '判断 夜间在道路上会车时，应在距离对向来车150米内将远光灯改为近光灯。\n'
        'A 正确\nB 错误',
      );
      expect(parsed.questionType, 'true_false');
    });

    test('真正的单选题（问句结尾）不能被误判成判断题', () {
      final parsed = OcrQuizParser.parse(
        '夜间在道路上会车时，距离对向来车多远将远光灯改用近光灯？',
      );
      // ignore: avoid_print
      print('[单选题] type=${parsed.questionType}');

      expect(parsed.questionType, 'single_choice',
          reason: '以「？」结尾、且带「多远」这类疑问词的是选择题，'
              '不能被「无选项即以句号结尾 → 判断题」的规则误伤');
    });

    test('带括号填空的单选题也不被误判', () {
      final parsed = OcrQuizParser.parse(
        '驾驶电动汽车，图中指示灯亮起表示（ ）。',
      );
      expect(parsed.questionType, 'single_choice');
    });
  });
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// ⚠️ 2026-12-04（457）：修 4 个真实缺陷。
///
/// 这 4 个都是我在 454→455→456 三轮里留下的，或由 456 引入的。
/// 共同特征是**推理时看着对、实际路径走不通**，所以每条都用源码契约锁死。
void main() {
  late String entry;

  setUpAll(() {
    entry = File(
      'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
    ).readAsStringSync();
  });

  group('★★ Bug 1（456 引入）：OCR 路径不许误豁免冷却', () {
    test('豁免必须带 textBankQueried 前置条件', () {
      // 456 写的是 `!bankHasAnswer`，而 textPathResult 只在 !fromOcr 分支赋值
      // ⇒ fromOcr=true 时恒 null ⇒ 冷却被整个关掉，每拍调付费 AI。
      expect(
        entry,
        contains('textBankQueried && !bankHasAnswer'),
        reason: '★ 必须区分「查过文本库没查到」与「压根没查」——'
            'OCR 路径没查过文本库，不能据此豁免付费冷却',
      );
      expect(
        entry,
        contains('final textBankQueried = !fromOcr'),
        reason: '判据来源：textPathResult 只在 !fromOcr 分支赋值',
      );
      // 反向：不允许再出现裸的 `|| !bankHasAnswer`
      expect(
        entry,
        isNot(contains('|| !bankHasAnswer;')),
        reason: '★ 防回退：裸 !bankHasAnswer 会在 OCR 路径下无条件豁免冷却',
      );
    });
  });

  group('★★ Bug 2：OCR 成功后必须学习入库', () {
    test('ocrResult 成功分支调用了 _maybeLearnFromCapture', () {
      final ocrIdx = entry.indexOf('final ocrResult = await _tryOcrFallback(');
      expect(ocrIdx, greaterThan(0));

      // 找 OCR 成功后的 pushResultOverlay 到该分支 return 之间
      final pushIdx = entry.indexOf('question: ocrResult.question.isEmpty ? captured : ocrResult.question', ocrIdx);
      expect(pushIdx, greaterThan(ocrIdx), reason: 'OCR 成功上屏处必须存在');

      final seg = entry.substring(pushIdx, pushIdx + 1400);
      expect(
        seg,
        contains('_maybeLearnFromCapture('),
        reason: '★★ 454 的毛病重演：只有本地命中/AI 成功接了学习，'
            'OCR 成功这条漏了 ⇒ 走 OCR 的用户永远学不到东西',
      );
      expect(
        seg,
        contains('visionResult: ocrResult'),
        reason: '考试模式卷面没答案，必须靠 OCR 结果补 correctText',
      );
    });
  });

  group('★★ Bug 3：换题丢弃上屏，但答案不能连学习一起扔', () {
    test('_acceptVisionResult 为 false 时先学习再 return', () {
      final idx = entry.indexOf('if (!_acceptVisionResult(currentGeneration, fingerprint))');
      expect(idx, greaterThan(0));
      final seg = entry.substring(idx, idx + 400);
      expect(
        seg,
        contains('_maybeLearnFromCapture('),
        reason: '★ 用户翻页快时 AI 答案算完这题已翻过去，'
            '旧代码直接 return ⇒ 付了钱的答案既不上屏也不入库',
      );
      // 学习必须在 return 之前
      final learnPos = seg.indexOf('_maybeLearnFromCapture(');
      final retPos = seg.indexOf('return;');
      expect(learnPos, greaterThan(0));
      expect(retPos, greaterThan(learnPos), reason: '学习必须在 return 之前');
    });
  });

  group('★★ Bug 4（方案 B）：只补 correctText，不覆盖 verdict/chosenText', () {
    test('保留 chosenText / chosenLetter / evidence', () {
      final idx = entry.indexOf('if (adoptedAnswer != null)');
      expect(idx, greaterThan(0));
      final seg = entry.substring(idx, idx + 1600);

      expect(
        seg,
        contains('chosenText: readback.chosenText'),
        reason: '★★ 455 写的是 chosenText: \'\' —— 用户「您选 B」这条'
            '最可靠的答错信号被丢掉，答错的知识点无从记录',
      );
      expect(seg, contains('chosenLetter: readback.chosenLetter'));
      expect(seg, contains('evidence: readback.evidence'));
      expect(
        seg,
        isNot(contains("chosenText: '',")),
        reason: '★ 防回退：不能再清空 chosenText',
      );
    });

    test('卷面已有 verdict 时必须保留（可能是 wrong）', () {
      expect(
        entry,
        contains('keepOriginalVerdict'),
        reason: '★★ 用户明明答错了（卷面有「回答错误」），'
            '旧代码置成 correct/unknown ⇒ record() 走不到「改答案」分支，'
            '修错题库最关键的路断了',
      );
      expect(
        entry,
        contains('!adoptNeedsConfirm && readback.isKnown'),
        reason: '判据：只有卷面确实判出了对错，才保留原 verdict',
      );
    });

    test('考试模式仍需把 unknown 提升，否则 AI 答案白算', () {
      // 卷面读不到答案时 readback.isKnown == false ⇒ keepOriginalVerdict == false
      // ⇒ 走 adoptNeedsConfirm ? unknown : correct
      expect(
        entry,
        contains('adoptNeedsConfirm ? QuizAnswerVerdict.unknown : QuizAnswerVerdict.correct'),
        reason: '考试模式必须提升 verdict，否则 record() 因 unknown 拒绝入库',
      );
    });
  });

  group('★ 旧注释必须清掉（注释骗人是最贵的坑）', () {
    test('不允许残留与 457 逻辑矛盾的旧说明', () {
      // 旧注释写「needsConfirm ⇒ 绝不能置 correct」，但 457 改成保留原 verdict，
      // 两句话放在一起会让后来者（包括我自己）按错的规则改代码。
      expect(
        entry,
        isNot(contains('绝不能置 correct')),
        reason: '★ 454 的教训：注释承诺了但代码没做。'
            '反过来也不行——注释说的和代码不一样同样是坑',
      );
      expect(
        entry,
        isNot(contains('用 AI 答案构造"虚拟回读"')),
        reason: '旧标题描述的是"整块重建"，与 457 的"只补一个字段"矛盾',
      );
    });
  });
}

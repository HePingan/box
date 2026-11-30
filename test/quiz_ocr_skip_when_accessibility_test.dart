// 2026-11-30 20:41 真机：用户「切换题目没反应，一直显示 OCR 识别中，
// 而且我没有使用 OCR，一直用的是无障碍读屏，帮我修改并优化」。
//
// 根因（两条）：
//
// ① OCR 兜底只判 `config.ocrSearch` 开关，不判「这题是不是无障碍已经读到了」。
//    用户开着 OCR（或旧配置 ocrEnabled 迁移过来），于是一道无障碍本该直接匹配的
//    题被拖进「截图 → 上传 OCR → 等网络」，屏幕长时间挂「OCR 兜底识别中…」。
//
//    正确语义：无障碍已经给出结构化题干 + 选项时，OCR 是**多余的一环**；
//    OCR 的价值恰恰是无障碍给不出文字时的兜底。
//
// ② 整条 OCR 链路没有总时限。截图 8s + 上传重试 + 再检索 45s 串起来，弱网下
//    能挂一分多钟，屏幕上一直挂着「识别中」，看起来就是死掉了。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_plugin_entry.dart';
import 'package:box/features/quiz_plugin/domain/quiz_vision_timeouts.dart';

void main() {
  group('A · 无障碍已给出题目时不应走 OCR 兜底', () {
    test('真机 20:41 的题（题干 + 4 选项）→ 判为真实题目，跳过 OCR', () {
      const raw = '以下哪种情形不会被扣留车辆？\n'
          'A. 未随车携带行驶证\n'
          'B. 未随车携带灭火器\n'
          'C. 未按规定悬挂号牌\n'
          'D. 未按规定购买第三者责任强制保险';
      expect(QuizPluginEntry.looksLikeRealQuestion(raw), isTrue,
          reason: '这就是那道被拖进 OCR 的题；无障碍已给出完整结构化题目');
    });

    test('真机 19:33 的判断题（题干 + 2 选项）→ 判为真实题目', () {
      const raw = '驾驶小型载客汽车载人超过核定人数百分之五十以上未达到百分之百的，一次记3分。\n'
          'A. 正确\nB. 错误';
      expect(QuizPluginEntry.looksLikeRealQuestion(raw), isTrue);
    });

    test('无选项但题干够长（判断题被并成一行）→ 仍判为真实题目', () {
      const raw = '夜间在道路上会车时，应在距离对向来车一百五十米以内将远光灯改用近光灯。';
      expect(QuizPluginEntry.looksLikeRealQuestion(raw), isTrue,
          reason: '无障碍有时把题干和选项并成一行，此时解析不出选项，'
              '但题干本身够长就说明是真题，不该因为"没选项"就退回 OCR');
    });

    test('只有界面文字（做题进度/倒计时）→ 不是题目，允许 OCR 兜底', () {
      const raw = '做题进度 9/100题\n倒计时 43:56\n继续答题';
      expect(QuizPluginEntry.looksLikeRealQuestion(raw), isFalse,
          reason: '这种帧说明屏幕停在解析页/答题页，无障碍读不出题，'
              'OCR 截图是合理兜底');
    });

    test('空文本 → 不是题目', () {
      expect(QuizPluginEntry.looksLikeRealQuestion(''), isFalse);
      expect(QuizPluginEntry.looksLikeRealQuestion('   '), isFalse);
    });

    test('过短的碎片文字 → 不是题目', () {
      expect(QuizPluginEntry.looksLikeRealQuestion('正确答案'), isFalse);
      expect(QuizPluginEntry.looksLikeRealQuestion('A'), isFalse);
    });
  });

  group('B · OCR 兜底必须有总时限', () {
    test('存在 ocrFallbackTotal 且取值合理', () {
      final d = QuizVisionTimeouts.ocrFallbackTotal;
      expect(d.inSeconds, greaterThanOrEqualTo(15),
          reason: '太小会把正常的截图+上传截断');
      expect(d.inSeconds, lessThanOrEqualTo(40),
          reason: '太大用户会觉得"又卡住了"（原来无上限，能挂一分多钟）');
    });

    test('必须短于读屏总兜底（OCR 只是兜底，不该比主链路还久）', () {
      expect(
        QuizVisionTimeouts.ocrFallbackTotal.inSeconds,
        lessThan(QuizVisionTimeouts.flow.inSeconds),
        reason: 'OCR 是兜底手段，它的预算不该超过整个读屏流程的上限',
      );
    });

    test('源码契约：_tryOcrFallback 必须套 timeout 且超时后有出口', () {
      final src = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      ).readAsStringSync();
      final idx = src.indexOf('static Future<QuizResult?> _tryOcrFallback');
      expect(idx, greaterThan(0));
      final body = src.substring(idx, idx + 3000);
      expect(body.contains('ocrFallbackTotal'), isTrue,
          reason: '必须给整条链路套总预算，否则弱网下一直挂「识别中」');
      expect(body.contains('OCR 兜底总预算耗尽'), isTrue,
          reason: '超时必须留诊断日志');
      expect(body.contains('_pushMiss'), isTrue,
          reason: '超时必须如实收尾（报错），不能静默停留在「识别中」');
    });
  });

  group('C · 文案不再说「OCR」除非真在用 OCR', () {
    test('OCR 进行中的文案不含「兜底」这种内部术语', () {
      final src = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      ).readAsStringSync();
      // 注释里会引用旧文案做说明，只检查真正的代码行
      final codeLines = src
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .where((l) => !l.trimLeft().startsWith('*'));
      final offending =
          codeLines.where((l) => l.contains('OCR 兜底识别中')).toList();
      expect(offending, isEmpty,
          reason: '用户看到「OCR 兜底识别中」会困惑——他明明没用 OCR；'
              '改成中性的「截图识别中」');
    });
  });
}

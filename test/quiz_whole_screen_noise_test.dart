import 'package:flutter_test/flutter_test.dart';

import 'package:box/features/quiz_plugin/domain/ocr_quiz_parser.dart';

/// ⚠️ 2026-12-02 整屏采集引入的**新**噪声：状态栏裸时间。
///
/// 修「学习链路看不到答案行」时把 raw 换成整屏文本，副产物是状态栏
/// `18:41` 排在题干之前，被当成题干片段：
///   题干 = "41\n这个标志是何含义？"   ← 实际现场（我 dump 到的原文）
///
/// 这种污染**入库后不可逆**：题干带个 "41"，下次读题字符串对不上，
/// 就永远无法命中已有的题，还会不断堆积新的脏记录。
///
/// 因此过滤器必须：
///   ① 拦下整行裸时间（含网络/电量尾巴）
///   ② **绝不**误伤题干里合法出现的时间（这是更危险的方向）
void main() {
  group('状态栏裸时间必须被当噪声', () {
    test('整行 "18:41" 不算题干', () {
      final p = OcrQuizParser.parse(
        '18:41\n这个标志是何含义？\n只准直行\n分流处\n车道数增加\n硬路肩允许行驶起点',
      );
      expect(p.question, '这个标志是何含义？',
          reason: '状态栏时间不能混进题干');
    });

    test('带网络/电量的整行也能拦："18:41 0.40KB/s 5G 100%"', () {
      final p = OcrQuizParser.parse(
        '18:41 0.40KB/s 5G 100%\n这个标志是何含义？\n甲\n乙\n丙\n丁',
      );
      expect(p.question, '这个标志是何含义？');
    });

    test('9:05 这种单位数小时也拦', () {
      final p = OcrQuizParser.parse('9:05\n红灯亮时能否右转？\n能\n不能');
      expect(p.question, '红灯亮时能否右转？');
    });
  });

  group('★ 绝不能误伤：题干里合法的时间', () {
    test('题干本身是时间句子要保留', () {
      const q = '18:41发生交通事故时应该怎么办？';
      final p = OcrQuizParser.parse('$q\n立即报警\n自行离开\n继续行驶');
      expect(p.question, q,
          reason: '整行不是纯时间，必须原样保留');
    });

    test('比例 "2:1" 不算时间', () {
      const q = '血液酒精含量达到2:1比例时要如何处理？';
      final p = OcrQuizParser.parse('$q\n甲选项\n乙选项');
      expect(p.question, contains('2:1'),
          reason: '分钟必须两位才算时间，2:1 是比例不是时间');
    });

    test('题干含"15:30"在句中不能被整行拦掉', () {
      const q = '规定15:30后禁止通行，是否正确？';
      final p = OcrQuizParser.parse('$q\n正确\n错误');
      expect(p.question, contains('15:30'));
    });

    test('数字编号题干 "1. 这是什么标志？" 不被当时间', () {
      final p = OcrQuizParser.parse('1. 这是什么标志？\n甲\n乙');
      expect(p.question, contains('这是什么标志'));
    });
  });

  group('回归：原有噪声规则没被破坏', () {
    test('倒计时行仍被拦', () {
      final p = OcrQuizParser.parse(
        '倒计时35:16\n这个标志是何含义？\n甲\n乙',
      );
      expect(p.question, '这个标志是何含义？');
    });

    test('正常题目不受影响', () {
      const q = '驾驶机动车在高速公路上遇到雾天能见度小于50米时，最高时速不得超过多少？';
      final p = OcrQuizParser.parse('$q\n20公里\n40公里\n60公里\n80公里');
      expect(p.question, q);
      expect(p.options.length, 4);
    });
  });
}

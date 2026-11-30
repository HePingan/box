// 2026-11-30 真机事故：「AI 搜题时好时坏，大多数时候不出题」。
//
// 现场自检（1.21.72+429，12:26:39）：
//   · 无障碍服务：未启用  ← 但日志里无障碍正在正常执行 PARSE/截图
//   · 上次读屏结果：还没跑过读屏
//   · 12:26:05~12:26:11 连续 5 次「截图无响应（超时）cmd=captureImageRegionScreenshot」
//   · PARSE ... opts=0 sawOpt=false qLen=103   ← 选项一个都没解析出来
//
// 三条独立缺陷，全部在此锁定。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/ocr_quiz_parser.dart';

void main() {
  group('缺陷A：单行「题干+选项」挤出时选项必须解析出来', () {
    test('真机 12:25:43 的原始形态（无障碍把整题并成一行）', () {
      // 真机 PARSE: qLen=103 opts=0 sawOpt=false
      const raw = '机动车在山区冰雪覆盖的道路上行驶，应当采取在___上安装防滑链等安全措施？ '
          '被动轮 驱动轮 驱动轮和被动轮 备胎 您选择…';
      final p = OcrQuizParser.parse(raw);
      // ignore: avoid_print
      print('[单行] opts=${p.options.length} q=${p.question}');
      expect(p.options.length, greaterThanOrEqualTo(2),
          reason: '单行形态以前 opts=0，搜索引擎拿不到选项就无法匹配');
      expect(p.options, contains('驱动轮'));
      expect(p.options, contains('备胎'));
      expect(p.question, contains('防滑链'),
          reason: '题干不能被选项污染');
      expect(p.question, isNot(contains('被动轮')),
          reason: '选项不能残留在题干里');
    });

    test('真机 12:25:46 的第二个样本', () {
      const raw = '临时入境的机动车驾驶人在一个记分周期内记分满12分的，会受到什么处罚？ '
          '扣留机动车 注销临时机动车驾驶许可 吊销机动车驾驶证 14日以下拘留';
      final p = OcrQuizParser.parse(raw);
      // ignore: avoid_print
      print('[单行2] opts=${p.options.length}');
      expect(p.options.length, greaterThanOrEqualTo(2));
      expect(p.options, contains('扣留机动车'));
    });

    test('「您选择」不得被当成第 5 个选项', () {
      const raw = '机动车在山区冰雪覆盖的道路上行驶，应当采取在___上安装防滑链等安全措施？ '
          '被动轮 驱动轮 驱动轮和被动轮 备胎 您选择';
      final p = OcrQuizParser.parse(raw);
      // ignore: avoid_print
      print('[噪声] options=${p.options}');
      expect(p.options, isNot(contains('您选择')));
      expect(p.options.length, 4,
          reason: '真机实测以前多出一条「您选择」，会把 oScore 拉低');
    });

    test('题干太短时不乱切（宁可返回 null 也不能找错题）', () {
      final p = OcrQuizParser.parse('A 正确 B 错误');
      expect(p.options.length, lessThanOrEqualTo(2));
    });

    test('正常多行解析不受影响（回归）', () {
      const raw = '''机动车在山区冰雪覆盖的道路上行驶，应当采取在___上安装防滑链等安全措施？
被动轮
驱动轮
驱动轮和被动轮
备胎''';
      final p = OcrQuizParser.parse(raw);
      expect(p.options.length, 4);
      expect(p.question, contains('防滑链'));
    });

    test('带 A./B. 前缀的仍走原路径（回归）', () {
      const raw = '''机动车在山区冰雪覆盖的道路上行驶，应当采取在___上安装防滑链等安全措施？
A. 被动轮
B. 驱动轮
C. 驱动轮和被动轮
D. 备胎''';
      final p = OcrQuizParser.parse(raw);
      expect(p.options.length, 4);
      expect(p.options, contains('驱动轮'));
    });
  });
}

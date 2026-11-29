// 读屏探针结论的契约：每种失败原因必须能被区分开。
//
// 「点了没反应」有六种可能，其中三种由读屏探针负责：
//   service_not_running → 去开服务 / 放行自启动（不是代码问题）
//   no_window           → 前台 App 禁止无障碍读取，或焦点在浮层上
//   empty_text          → 能连到窗口但没有文字（图片/Canvas 渲染）
//
// 三者的处置完全不同。如果 Dart 侧把它们都归成「读取失败」，
// 用户就还是不知道该干什么 —— 那这个功能就白做了。
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_probe.dart';

void main() {
  Map<String, dynamic> payload({
    bool ok = false,
    String reason = '',
    String detail = '',
    String pkg = 'com.example.exam',
    int chars = 0,
    int lines = 0,
    String text = '',
    int ms = 12,
  }) =>
      {
        'ok': ok,
        'reason': reason,
        'detail': detail,
        'pkg': pkg,
        'chars': chars,
        'lines': lines,
        'text': text,
        'ms': ms,
        'bypassRegion': true,
      };

  group('失败原因必须各有各的结论', () {
    test('service_not_running → 提示服务没在运行，且不是「读取失败」这种糊话', () {
      final o = QuizScreenReadOutcome.fromNative(payload(
        reason: 'service_not_running',
        detail: '无障碍服务进程没有在运行。',
      ));
      expect(o.ok, isFalse);
      expect(o.reason, 'service_not_running');
      expect(o.headline, contains('服务没在运行'));
    });

    test('no_window → 提示读不到窗口', () {
      final o = QuizScreenReadOutcome.fromNative(payload(
        reason: 'no_window',
        detail: '读不到前台窗口节点。',
      ));
      expect(o.headline, contains('读不到前台窗口'));
    });

    test('empty_text → 与 no_window 必须不同（一个能连窗口、一个不能）', () {
      final a = QuizScreenReadOutcome.fromNative(payload(
        reason: 'empty_text',
        detail: '能连到前台窗口（com.example.exam），但没读到任何文字。',
      ));
      final b = QuizScreenReadOutcome.fromNative(payload(
        reason: 'no_window',
        detail: '读不到前台窗口节点。',
      ));
      expect(a.headline, isNot(b.headline),
          reason: '两者的下一步动作不同：一个换页面/等加载，一个查服务或浮层焦点');
      expect(a.headline, contains('没读到文字'));
    });

    test('timeout / channel_error 也要能区分', () {
      final t = QuizScreenReadOutcome.fromNative(payload(reason: 'timeout'));
      expect(t.headline, contains('超时'));
      final c = QuizScreenReadOutcome.fromNative(payload(reason: 'channel_error'));
      expect(c.headline, isNot(contains('超时')));
    });

    test('原生回 null 时给出「再点一次」而不是崩溃', () {
      final o = QuizScreenReadOutcome.fromNative(null);
      expect(o.ok, isFalse);
      expect(o.reason, 'no_payload');
      expect(o.detail, contains('再点一次'));
    });
  });

  group('成功路径', () {
    test('读到文字 → ok 且计数正确', () {
      final o = QuizScreenReadOutcome.fromNative(payload(
        ok: true,
        reason: 'ok',
        chars: 42,
        lines: 5,
        text: '机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。\nA. 正确\nB. 错误',
      ));
      expect(o.ok, isTrue);
      expect(o.headline, contains('42'));
      expect(o.chars, 42);
      expect(o.lines, 5);
      expect(o.packageName, 'com.example.exam');
    });

    test('reportLine 不含文本正文（屏幕内容可能含隐私）', () {
      final o = QuizScreenReadOutcome.fromNative(payload(
        ok: true,
        reason: 'ok',
        chars: 30,
        lines: 2,
        text: '这是一段不应该出现在报告里的屏幕文字',
      ));
      expect(o.reportLine, contains('读屏探针'));
      expect(o.reportLine, contains('reason=ok'));
      expect(
        o.reportLine,
        isNot(contains('不应该出现在报告里')),
        reason: '报告会被用户贴进聊天，不能带屏幕正文',
      );
      expect(o.reportLine.contains('\n'), isFalse);
    });
  });

  group('从读到的文本猜题干', () {
    test('挑出问句，跳过选项行', () {
      final o = QuizScreenReadOutcome.fromNative(payload(
        ok: true,
        reason: 'ok',
        text: '第 12 题 单选题\n'
            '驾驶这种机动车上路行驶属于什么行为?\n'
            'A. 违规行为\nB. 违章行为\nC. 违法行为\nD. 犯罪行为',
      ));
      expect(o.suggestedQuestion, contains('机动车上路行驶'));
      expect(o.suggestedQuestion, isNot(startsWith('A.')));
    });

    test('判断题也能猜出来', () {
      final o = QuizScreenReadOutcome.fromNative(payload(
        ok: true,
        reason: 'ok',
        text: '机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。\nA. 正确\nB. 错误',
      ));
      expect(o.suggestedQuestion, contains('指示灯亮'));
    });

    test('抽不出题干时返回空串，而不是硬凑一行', () {
      final o = QuizScreenReadOutcome.fromNative(payload(
        ok: true,
        reason: 'ok',
        text: 'A. 正确\nB. 错误',
      ));
      expect(o.suggestedQuestion, isEmpty);
    });

    test('失败时不给题干建议', () {
      final o = QuizScreenReadOutcome.fromNative(payload(
        reason: 'service_not_running',
        text: '一些文字',
      ));
      expect(o.suggestedQuestion, isEmpty);
    });

    test('超长行不当题干（避免把整段说明塞进去）', () {
      final long = 'x' * 300;
      final o = QuizScreenReadOutcome.fromNative(payload(
        ok: true,
        reason: 'ok',
        text: '$long\n这是什么？',
      ));
      expect(o.suggestedQuestion.length, lessThanOrEqualTo(120));
    });
  });
}

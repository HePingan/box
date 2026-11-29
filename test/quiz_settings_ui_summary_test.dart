// 设置页 UI 回归：摘要不得重复题数、主开关要说明生效方式。
//
// ## 来源（2026-11-29 用户真机截图）
//
// 云端题库卡片当时把 7 个字段拼进一行：
//
//   2026-11-29 10:05 · 本地 3613 题 · 已订 1 类增量 · 新增 0 ·
//   补图 0 · 本地 3613 · 驾驶理论题库-20260719
//
// 两个具体缺陷：
//   1. **「本地 3613」出现两次** —— subtitle 拼了 `本地 ${localCount} 题`，
//      而 `summaryText` 末尾又拼了 `· 本地 $localCount`。同一行两个相同数字，
//      用户会怀疑哪个是真的。
//   2. 「已订 1 类增量」被粘在一起：「已订 1 类」和「增量」之间没有分隔符，
//      读起来像一个词组。
//
// ## 修法
//
//   - `summaryText` 只保留「本次动作的结果」（模式/新增/补图/缺口），
//     题数与分类交给 UI 单独展示；
//   - 新增 `scopeLabel` getter 承载分类，不再塞进摘要；
//   - 卡片改为「主数字 + 次要元信息 + 上次同步明细」三段结构。
//
// 本文件锁住这些契约，防止后续又往摘要里加回题数。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final pullSrc =
      File('lib/features/quiz_plugin/data/quiz_cloud_pull.dart');
  final cloudSrc =
      File('lib/features/quiz_plugin/presentation/quiz_plugin_cloud_widgets.part.dart');
  final configSrc = File(
    'lib/features/quiz_plugin/presentation/quiz_plugin_config_widgets.part.dart',
  );

  group('同步摘要不得重复题数', () {
    test('summaryText 里不再拼「本地 \$localCount」', () {
      final s = pullSrc.readAsStringSync();
      // ⚠️ 这个文件里有**两个** summaryText：
      //   - `QuizBankCoverage.summaryText`（覆盖率文案，本来就应该讲题数）
      //   - `QuizCloudPullResult.summaryText`（同步摘要，不该再讲题数）
      // 必须锚定到 `QuizCloudPullResult` 类里的那个。两个坑都踩过：
      //   1) 注释里有 `[summaryText]` 引用，indexOf 先命中注释；
      //   2) 只搜 `String get summaryText {` 会命中前一个类的方法体。
      final cls = s.indexOf('class QuizCloudPullResult');
      expect(cls, greaterThan(0), reason: '找不到 QuizCloudPullResult');
      final i = s.indexOf('String get summaryText {', cls);
      expect(i, greaterThan(cls), reason: 'QuizCloudPullResult 里没有 summaryText');
      final next = s.indexOf('String get scopeLabel', i);
      final body = s.substring(i, next > i ? next : i + 1200);
      // 只看**非注释行**：注释里为了说明为什么不再拼，会原样引用这段代码。
      final code = body
          .split('\n')
          .map((l) {
            final idx = l.indexOf('//');
            return idx >= 0 ? l.substring(0, idx) : l;
          })
          .join('\n');

      expect(
        code.contains('· 本地 \$localCount'),
        isFalse,
        reason: '卡片 subtitle 已经显示题数，摘要里再拼一次就是真机上'
            '「本地 3613 题 … 本地 3613」那种重复（用户截图）',
      );
      expect(
        code.contains('\$localCount'),
        isFalse,
        reason: 'summaryText 不应再引用 localCount',
      );
    });

    test('summaryText 仍保留本次动作的三个关键结果', () {
      final s = pullSrc.readAsStringSync();
      final i = s.indexOf('String get summaryText');
      final next = s.indexOf('String get scopeLabel', i);
      final body = s.substring(i, next > i ? next : i + 1200);
      // 这三项是用户判断「这次同步到底有没有变化」的唯一依据，不能丢。
      expect(body.contains('新增 \$inserted'), isTrue);
      expect(body.contains('补图 \$imagesCached'), isTrue);
      expect(body.contains('resetCursor ?'), isTrue,
          reason: '全量/增量模式必须还在');
    });

    test('scopeLabel 独立存在（分类不再混进摘要）', () {
      final s = pullSrc.readAsStringSync();
      expect(s.contains('String get scopeLabel'), isTrue);
    });
  });

  group('设置页主开关必须说明现状', () {
    test('主开关副标题随开启状态切换，开启时列出生效方式', () {
      final s = configSrc.readAsStringSync();
      expect(
        s.contains('_activeModesLabel()'),
        isTrue,
        reason: '主开关开着却不出答案时，用户需要直接看到「靠什么方式搜题」',
      );
      expect(
        s.contains('关闭时下面各项的设置会保留，但不会工作'),
        isTrue,
        reason: '主开关关闭 + 子开关打开是最容易让人以为在工作的组合',
      );
    });

    test('_activeModesLabel 覆盖三种搜题方式', () {
      final s = configSrc.readAsStringSync();
      final i = s.indexOf('String _activeModesLabel()');
      expect(i, greaterThan(0));
      final body = s.substring(i, i + 700);
      expect(body.contains('无障碍读屏'), isTrue);
      expect(body.contains('OCR 截图'), isTrue);
      expect(body.contains('AI 读屏'), isTrue);
      expect(
        body.contains('未选择任何搜题方式'),
        isTrue,
        reason: '三种都关时必须明说，而不是显示空字符串',
      );
    });

    test('子开关在主开关关闭时给出「暂不生效」说明', () {
      final s = configSrc.readAsStringSync();
      expect(
        s.contains('已打开设定，但「启用答题助手」关闭中，暂不生效'),
        isTrue,
      );
    });
  });

  group('云端题库卡片结构', () {
    test('存在主数字行，且题数用独立大字号展示', () {
      final s = cloudSrc.readAsStringSync();
      expect(s.contains('final headline ='), isTrue);
      expect(s.contains("'题'"), isTrue);
      expect(
        s.contains('fontSize: 26'),
        isTrue,
        reason: '题数是这个卡片的唯一主信息，应显著大于其它字段',
      );
    });

    test('三个次级动作等分而不是塞进 Wrap', () {
      final s = cloudSrc.readAsStringSync();
      expect(s.contains('Widget _cardAction('), isTrue);
      // 原来的 Wrap(spacing: 8) 会让三个按钮各带 16px 内边距、靠左堆叠。
      final i = s.indexOf('_cardAction(\'分类订阅\'');
      expect(i, greaterThan(0), reason: '分类订阅应走 _cardAction');
      final j = s.indexOf('_cardAction(\'仅补图\'');
      expect(j, greaterThan(0), reason: '仅补图应走 _cardAction');
    });

    test('卡片仍保留服务地址与自动更新开关', () {
      final s = cloudSrc.readAsStringSync();
      expect(s.contains('服务：'), isTrue,
          reason: '排查时要知道连的是哪个服务端');
      expect(s.contains('自动更新云端题库'), isTrue);
      expect(s.contains('QuizCloudAutoSync.instance.setEnabled'), isTrue,
          reason: '重构不得丢掉自动更新的持久化调用');
    });

    test('进行中文案 _progress 仍被使用（不能重构掉）', () {
      final s = cloudSrc.readAsStringSync();
      expect(
        s.contains('_progress ??'),
        isTrue,
        reason: '_progress 承载「准备全量重拉 / 补全题图」等即时动作，'
            '重构时曾漏掉导致 unused_field 警告',
      );
    });
  });
}

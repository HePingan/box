import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// ⚠️ 2026-12-04（458）：审计整条待确认链路（入队 → 显示 → 推送 → 清理）
/// 找到 5 个缺陷，其中 2 个是 456 引入的。
///
/// 这轮不再是"某个分支漏了"，而是**队列生命周期没人管**：
/// 只增不减、口径不一致、失败被当成成功消费掉。
void main() {
  late String page;
  late String store;
  late String widgets;
  late String entry;

  setUpAll(() {
    page = File(
      'lib/features/quiz_plugin/presentation/quiz_bank_view_page.dart',
    ).readAsStringSync();
    store = File(
      'lib/features/quiz_plugin/domain/quiz_learn_pending_store.dart',
    ).readAsStringSync();
    widgets = File(
      'lib/features/quiz_plugin/presentation/quiz_plugin_config_widgets.part.dart',
    ).readAsStringSync();
    entry = File(
      'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
    ).readAsStringSync();
  });

  group('★★ Bug 1（456 引入）：题库页角标必须只算 queued', () {
    test('pendingIds 只收 queued == true', () {
      // ⚠️ 定位要精确：`load()` 前面还有 `prune()` 和一大段注释，
      // 往前取窗口会取到别人的文字。直接找赋值那一句。
      final assignIdx = page.indexOf('pendingIds = pending');
      expect(assignIdx, greaterThan(0), reason: 'pendingIds 赋值处必须存在');
      final seg = page.substring(assignIdx, assignIdx + 300);
      expect(
        seg,
        contains('.where((e) => e.queued)'),
        reason: '★★ markPushed 只把 queued 置 false、记录还留在队列里。'
            '456 读全部 ⇒ 角标把已推送/已丢弃的也算进去，'
            '出现「题库页 15 / 设置页 2」这种对不上的数字，'
            '用户根本无法判断修复有没有生效。',
      );
    });

    test('设置页口径是 queued，两处必须一致', () {
      expect(
        widgets,
        contains('.where((e) => e.queued)'),
        reason: '这是设置页的口径基准，题库页必须对齐它',
      );
    });
  });

  group('★★ Bug 2（456 引入）：prune 必须真的被调用', () {
    test('prune() 有调用点', () {
      // 456 之前 prune 定义好了但**零调用** ⇒ 队列只增不减，
      // 直到撞 maxEntries=300 才静默丢最旧的。
      final calledInPage = page.contains('QuizLearnPendingStore.prune()');
      final calledElsewhere =
          widgets.contains('QuizLearnPendingStore.prune()');
      expect(
        calledInPage || calledElsewhere,
        isTrue,
        reason: '★★ 定义了不调用 = 队列永不清理。'
            '题库页打开即清理是最省事的位置（用户最常打开的地方）。',
      );
    });

    test('prune 只清已推送的旧记录，不能误删待确认', () {
      final idx = store.indexOf('static Future<int> prune(');
      expect(idx, greaterThan(0));
      final seg = store.substring(idx, idx + 400);
      expect(
        seg,
        contains('!e.queued && e.createdAt.isBefore(cutoff)'),
        reason: '★ 必须同时满足"已推送"和"超期"，否则会把用户还没确认的题删掉',
      );
    });
  });

  group('★★ Bug 3：推送失败不许消费队列项', () {
    test('失败走 markFailed 而不是 markPushed', () {
      final idx = widgets.indexOf('pushLearnedItem(e.questionId)');
      expect(idx, greaterThan(0));
      final seg = widgets.substring(idx, idx + 1200);
      expect(
        seg,
        contains('markFailed'),
        reason: '★★ 旧代码无论成败都 markPushed ⇒ queued=false ⇒ 失败项从列表消失'
            '（列表只显示 queued=true），用户看到"点了一下题没了"，'
            '错误信息存进 lastError 却永远显示不出来。',
      );
      expect(
        seg,
        contains('if (ok)'),
        reason: '必须按成败分流',
      );
    });

    test('markFailed 保留 queued=true', () {
      final idx = store.indexOf('static Future<void> markFailed(');
      expect(idx, greaterThan(0));
      final seg = store.substring(idx, idx + 400);
      expect(
        seg,
        contains('queued: true'),
        reason: '★ 失败必须留在队列里，用户才能重试',
      );
      expect(
        seg,
        contains('lastError'),
        reason: '错误原因要写进去，卡片上才看得到为什么失败',
      );
    });

    test('markPushed 仍置 queued=false（成功才消费）', () {
      final idx = store.indexOf('static Future<void> markPushed(');
      expect(idx, greaterThan(0));
      final seg = store.substring(idx, idx + 400);
      expect(seg, contains('queued: false'));
    });
  });

  group('★★ Bug 4：推送成功要回写本地 syncStatus', () {
    test('pushLearnedItem 成功后改状态', () {
      final idx = entry.indexOf('final result = await coordinator.pushItems(');
      expect(idx, greaterThan(0));
      final seg = entry.substring(idx, idx + 2000);
      expect(
        seg,
        contains('QuizSyncStatus.pendingReview'),
        reason: '★★ 旧代码只发数据不改本地状态 ⇒ 本地仍 local_only ⇒ '
            '下次云端同步把它当"本地新题"再推一遍，服务端产生重复投稿',
      );
      expect(
        seg,
        contains('QuizSyncStatus.published'),
        reason: 'merged（云端已有同题）应标 published',
      );
      expect(
        seg,
        contains('QuizBankStorage.upsertItem'),
        reason: '改状态要真写回库',
      );
    });

    test('只在服务端确实收了才回写', () {
      final idx = entry.indexOf('final result = await coordinator.pushItems(');
      final seg = entry.substring(idx, idx + 800);
      expect(
        seg,
        contains('accepted'),
        reason: '★ 失败不能改状态，否则这题永远不会再被推送',
      );
      expect(
        seg,
        contains('result.submitted + result.pending + result.merged > 0'),
        reason: '"服务端已收"的口径不能变',
      );
    });

    test('回写失败不吞掉"已推送"这个事实', () {
      final idx = entry.indexOf('final result = await coordinator.pushItems(');
      final seg = entry.substring(idx, idx + 2400);
      expect(
        seg,
        contains('catch'),
        reason: '回写是附带动作，失败要留痕但不能让用户以为没推上去',
      );
    });
  });

  group('★★ Bug 5：超限丢弃必须留痕', () {
    test('_save 超限时打日志', () {
      final idx = store.indexOf('static Future<void> _save(');
      expect(idx, greaterThan(0));
      final seg = store.substring(idx, idx + 900);
      expect(
        seg,
        contains('待确认队列超限'),
        reason: '★ 旧代码静默 sublist 砍掉最旧的，'
            '用户长期不处理时永远不知道丢了什么',
      );
      expect(
        seg,
        contains('dropped'),
        reason: '日志要带丢弃条数，才判断得出严重程度',
      );
    });
  });
}

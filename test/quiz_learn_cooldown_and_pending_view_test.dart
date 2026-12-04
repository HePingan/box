import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// ⚠️ 2026-12-04（456）：两个用户诉求的源码契约。
///
/// ## 诉求 ①「自动学习里面还是没有增加新题」
///
/// 真机日志（1.21.98+455，2026-12-04 18:51，考试模式）：
///
/// ```
/// 18:51:36 PARSE ... answer=(空) q="这个标志是何含义？"
/// 18:51:36 RESULT 本地题库有这题但拒绝作答（答案互斥），转读屏 tied=225
/// 18:51:36 RESULT 读屏跳过：同一屏冷却中 cooldownMs=10000 lastOk=true reason=上次已出答案
/// ```
///
/// **日志里既没有「AI 答案兜底判定」也没有「学习入库」**
/// ⇒ 学习链路挂在 `visionResult != null` 之后，AI 被冷却挡掉就永不执行。
///
/// 根因不是 455 的逻辑错，而是**冷却豁免条件太窄**：
/// 原来只有 `stemExplosion` 才豁免，而 `_lastVisionOk=true` 只代表
/// 「上次 AI 出过答案」，**不代表这题已入库**。用户装 455 之前
/// 从没收过学习结果，于是这题永远命中「上次成功」冷板凳。
///
/// 修法（456）：豁免条件扩到「题库里没有可采信的答案」——
/// `stemExplosion || refused || !isSuccess`。
///
/// ## 诉求 ②「把自动学习的题放入题库查看插件」
///
/// 题库查看页原来只有 全部/云端/本地/未推送 四个筛选，**没有待确认**。
/// 待确认的题本来就在题库里（upsertItem 先写库、后 add 到 pending store），
/// 所以只要一个 id 集合就能筛出来。
void main() {
  group('★★ ① 冷却豁免必须覆盖"题库没有可采信答案"的题', () {
    late String entry;

    setUpAll(() {
      entry = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart',
      ).readAsStringSync();
    });

    test('bypassRepeatCooldown 不再是"仅 stemExplosion"', () {
      // 旧代码：bypassRepeatCooldown: textPathResult?.stemExplosion ?? false,
      // 新代码引入了局部变量并合并三个条件
      expect(
        entry,
        contains('final bypassRepeatCooldown'),
        reason: '★ 必须提取成局部变量，才能组合多个条件。'
            '只放宽 stemExplosion 会让"题库真没有的新题"永远被冷却挡住。',
      );
      expect(
        entry,
        contains('!bankHasAnswer'),
        reason: '★★ 这是关键：题库没命中（新题）也必须豁免。'
            '否则 AI 出过答案一次后，这题再也问不到 AI，学习链路永不执行。',
      );
      expect(
        entry,
        contains('refused'),
        reason: '题库判了"拒绝作答"（答案互斥/爆炸）时本地永远无解，也要豁免',
      );
    });

    test('豁免变量要真的传给 _tryVisionFallback', () {
      // ⚠️ 不能 indexOf('_tryVisionFallback(')：那会命中函数**定义**。
      // 要定位带 `= await` 的**调用点**（本文件有 3 处调用，
      // 学习链路用的是 `final visionResult = await` 那处）。
      final idx = entry.indexOf('final visionResult = await _tryVisionFallback(');
      expect(idx, greaterThan(0), reason: 'AI 兜底调用点必须存在');
      final snippet = entry.substring(idx, idx + 700);
      expect(
        snippet,
        contains('bypassRepeatCooldown: bypassRepeatCooldown'),
        reason: '算了不用等于没算 —— 必须传进去',
      );
    });

    test('冷却是付费保护，不能一律关掉（防过度放宽）', () {
      // 反向断言：仍要保留 `Duration.zero : ...` 的分流，
      // 否则每拍都会调一次付费 AI。
      final src = entry;
      expect(
        src,
        contains('visionRepeatCooldown'),
        reason: '付费冷却机制本身必须保留，只是收窄适用范围',
      );
    });
  });

  group('★★ ② 题库查看插件必须有「待确认」筛选', () {
    late String page;

    setUpAll(() {
      page = File(
        'lib/features/quiz_plugin/presentation/quiz_bank_view_page.dart',
      ).readAsStringSync();
    });

    test('引入了 QuizLearnPendingStore', () {
      expect(
        page,
        contains("import '../domain/quiz_learn_pending_store.dart'"),
        reason: '不 import 就取不到待确认队列',
      );
    });

    test('有 _pendingIds 状态且从 store 载入', () {
      expect(page, contains('_pendingIds'));
      expect(
        page,
        contains('QuizLearnPendingStore.load()'),
        reason: '必须真的读队列，不能只加个空筛选器骗人',
      );
      // 载入失败不能把题库页弄挂
      expect(
        page,
        contains('catch (_)'),
        reason: '待确认只是附加维度，读取失败要降级成空集合而不是崩溃',
      );
    });

    test('筛选分支存在且按 id 匹配', () {
      expect(
        page,
        contains("_originFilter == 'pending'"),
        reason: '★★ 这就是用户要的那个筛选器',
      );
      expect(
        page,
        contains('_pendingIds.contains(e.id)'),
        reason: '按 id 筛：待确认的题本来就是题库里的条目',
      );
    });

    test('筛选器带数量角标（让用户一眼看待确认有没有增长）', () {
      expect(
        page,
        contains(r'待确认 ${_pendingIds.length}'),
        reason: '★ 用户报障就是"还是两道"，没有角标他没法判断修好没',
      );
    });
  });

  group('★ ③ 语义前提：待确认的题已在题库里（否则筛选器筛不出来）', () {
    test('recorder 先 upsertItem 再返回 outcome（add 才有 item）', () {
      final rec = File(
        'lib/features/quiz_plugin/domain/quiz_learn_recorder.dart',
      ).readAsStringSync();

      // ⚠️ 不能 indexOf('QuizLearnKind.newQuestion')：第 73 行是 enum 的
      // switch 分支（label），不是 newQuestion 的**返回点**。
      // 要找 `kind: QuizLearnKind.newQuestion`（构造 outcome 处）。
      final retIdx = rec.indexOf('kind: QuizLearnKind.newQuestion');
      expect(retIdx, greaterThan(0), reason: 'newQuestion 的返回点必须存在');

      final before = rec.substring(0, retIdx);
      expect(
        before.lastIndexOf('QuizBankStorage.upsertItem'),
        greaterThan(0),
        reason: '★ 新题必须先写进题库；'
            '否则 pending 里有 id、题库里没有该条目，'
            '「待确认」筛选器会显示 0 条（用户会以为又没生效）。',
      );
    });

    test('pending store 的 questionId 就是题库条目 id', () {
      final store = File(
        'lib/features/quiz_plugin/domain/quiz_learn_pending_store.dart',
      ).readAsStringSync();
      expect(
        store,
        contains('questionId: item.id'),
        reason: '待确认记录的 id 必须等于题库条目 id，筛选器才匹配得上',
      );
    });
  });
}

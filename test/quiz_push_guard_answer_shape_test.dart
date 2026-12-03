import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// ⚠️ 2026-12-03 真机事故：**「确认上传」把服务端的修正又覆盖回脏数据**。
///
/// 实测时间线：
///   · 12:15  服务端 70 条裸字母答案被修正（`C` → `最高速度` 等）；
///   · 12:47:48  用户点「确认上传」⇒ `q_qjYBmmPFclVg` **又被写回 `C`**；
///   · 12:48:08  `q_HFH_wZerVctG` **又被写回 `D`**。
///
/// 根因：手机本地 `QuizLearnPendingStore` 里攒的是 448 之前学到的脏数据，
/// `_pushOne` → `pushLearnedItem` **只按 id 找条目就直接推**，零形态校验。
/// 于是一按「确认上传」就把服务端刚修好的正文覆盖成字母。
///
/// 这条教训很贵：**入库校验（448 已加）和上传校验是两道独立的门**。
/// 只堵入库，历史脏数据仍会从上传路径回灌。
///
/// 本测试用源码契约锁定「上传前必须有 resolveAnswerText 校验」。
void main() {
  late String entry;

  setUpAll(() {
    final f = File('lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart');
    expect(f.existsSync(), isTrue);
    entry = f.readAsStringSync();
  });

  String pushBody() {
    final start = entry.indexOf('static Future<bool> pushLearnedItem(');
    expect(start, greaterThan(0), reason: '找不到 pushLearnedItem');
    // 取到下一个顶层 static 方法或类尾
    final end = entry.indexOf('\n  static ', start + 10);
    return entry.substring(start, end > 0 ? end : start + 6000);
  }

  group('★ 上传前必须校验答案形态（防历史脏数据回灌）', () {
    test('pushLearnedItem 内部调用了 resolveAnswerText', () {
      expect(
        pushBody(),
        contains('resolveAnswerText'),
        reason: '上传前必须把答案映射成选项正文；否则本地攒的裸字母会覆盖服务端修正',
      );
    });

    test('映射为空 / 选项不足时不推（提前 return false）', () {
      final body = pushBody();
      expect(
        body,
        contains('resolved.isEmpty'),
        reason: '映射不成功就必须拒推，而不是照推',
      );
      expect(
        body,
        contains('opts.length < 2'),
        reason: '选项少于 2 项的条目结构不完整，不该上传',
      );
      // 拒推分支必须有 return false（不能只 log 然后继续推）
      final rejectIdx = body.indexOf('resolved.isEmpty');
      final after = body.substring(rejectIdx, rejectIdx + 600);
      expect(after, contains('return false'));
    });

    test('推送用的是规范化后的答案，不是原始 correctAnswer', () {
      final body = pushBody();
      // 必须有"修正后重建条目"的路径
      expect(
        body.contains('correctAnswer: resolved') || body.contains('toPush'),
        isTrue,
        reason: '带 "A. 6分" 这类前缀的原文不该直接推给服务端，'
            '应先规范成正文再推',
      );
    });

    test('拒推时写日志且不含答案原文（防泄露/防超长）', () {
      final body = pushBody();
      final idx = body.indexOf('拒绝推送');
      expect(idx, greaterThan(0), reason: '拒推应有可诊断日志');
      final seg = body.substring(idx, idx + 500);
      expect(
        seg.contains('ansLen') || seg.contains("'qid'"),
        isTrue,
        reason: '日志应记录 qid/长度等诊断字段',
      );
      expect(
        seg.contains('item.correctAnswer}'),
        isFalse,
        reason: '不要把答案原文塞进日志（可能与题干一样长）',
      );
    });
  });

  group('★ 入库校验（448 已加）不能被回退', () {
    test('resolveAnswerText 仍拒绝裸字母', () {
      final f = File('lib/features/quiz_plugin/domain/quiz_learn_recorder.dart');
      final src = f.readAsStringSync();
      expect(src, contains('_pureLetter'), reason: '448 的裸字母防线不能被删');
      expect(
        src,
        contains("_pureLetter.hasMatch(opt) ? '' : opt"),
        reason: '映射结果仍是字母时必须返回空串',
      );
    });
  });

  group('两道门的关系（记录设计意图，防后人只留一道）', () {
    test('入库门与上传门都存在', () {
      final recorder =
          File('lib/features/quiz_plugin/domain/quiz_learn_recorder.dart')
              .readAsStringSync();
      // 入库门：record() 里调 resolveAnswerText
      expect(recorder, contains('final ans = resolveAnswerText('));
      // 上传门：pushLearnedItem 里也调
      expect(pushBody(), contains('resolveAnswerText'));
    });
  });
}

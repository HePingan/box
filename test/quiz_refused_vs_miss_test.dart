// 2026-11-29 真机日志暴露的三个缺陷，每个都必须有测试锁住。
//
// 那天的实际问题：同一道题（图中路段不允许掉头。）在 7 秒内被搜了 8 次，
// 每次都被护栏拒绝，日志却写「无结果：引擎未命中，悬浮窗停在检索中」，
// 用户看到的只是「检索中」不动 7 秒 → 以为插件坏了。
//
// 三个根因：
//   ① 拒绝被当成未命中（口径错）—— 用户会去补一批本来就存在的题
//   ② 题干尾部 OCR 噪音 ` i` 让指纹改变 —— 同一题被当成新题反复搜
//   ③ 拒绝后到读屏返回之间（实测 7.3s）没有任何解释性反馈
import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/data/quiz_engine.dart';
import 'package:box/features/quiz_plugin/domain/quiz_probe.dart';
import 'package:box/features/quiz_plugin/domain/quiz_search_policy.dart';

void main() {
  group('① 拒绝 ≠ 未命中', () {
    QuizResult refusedResult({int tied = 2, int cand = 4}) => QuizResult(
          question: '图中路段不允许掉头。',
          error: '该题在题库中有 $tied 种互斥答案（题干与选项完全相同，'
              '题库未存题图，无法区分），请对照题图作答',
          source: '本地题库',
          stemExplosion: true,
          stemExplosionCount: cand,
          refused: true,
          refusedAnswers: List.generate(
            tied,
            (i) => QuizAnswer(text: '答案$i', correctAnswer: '答案$i'),
          ),
        );

    test('引擎标记 refused 时，isRefused 为真、isSuccess 为假', () {
      final r = refusedResult();
      expect(r.isSuccess, isFalse);
      expect(r.isRefused, isTrue);
    });

    test('试搜结论必须是 refused，绝不能是 miss', () {
      final o = QuizProbeOutcome.from(refusedResult());
      expect(o.verdict, QuizProbeVerdict.refused);
      expect(
        o.verdict,
        isNot(QuizProbeVerdict.miss),
        reason: '判成 miss 会让用户以为题库缺题，去补一批本来就存在的题',
      );
      expect(o.headline, contains('矛盾'));
    });

    test('结论里要能看出有几种矛盾答案', () {
      final o = QuizProbeOutcome.from(refusedResult(tied: 3));
      expect(o.headline, contains('3'));
      expect(o.detail, contains('互斥答案'));
    });

    test('真未命中（无 refused 标记）仍然判 miss', () {
      final o = QuizProbeOutcome.from(const QuizResult(
        question: '库里没有的题',
        source: '本地题库',
      ));
      expect(o.verdict, QuizProbeVerdict.miss);
      expect(o.verdict, isNot(QuizProbeVerdict.refused));
    });

    test('只有 stemExplosion 但没有 refused 标记时，不能冒充拒绝', () {
      // 防止将来有人只设 stemExplosion 就以为表达了「拒绝」。
      final o = QuizProbeOutcome.from(const QuizResult(
        question: 'q',
        error: '某种错误',
        stemExplosion: true,
        stemExplosionCount: 5,
      ));
      expect(o.verdict, isNot(QuizProbeVerdict.refused),
          reason: 'isRefused 只认 refused 字段，不认 stemExplosion 推断');
    });
  });

  group('② 题干尾部 OCR 噪音不该改变指纹', () {
    test('真机那对题干必须同指纹', () {
      final clean = QuizSearchPolicy.stemFingerprint('图中路段不允许掉头。');
      final noisy = QuizSearchPolicy.stemFingerprint('图中路段不允许掉头。 i');
      expect(
        noisy,
        clean,
        reason: '2026-11-29 日志：这两个指纹不等 → 同题被搜了 8 次',
      );
    });

    test('连着几个噪音字母也要剥掉', () {
      expect(
        QuizSearchPolicy.stemFingerprint('图中路段不允许掉头。 i l 1'),
        QuizSearchPolicy.stemFingerprint('图中路段不允许掉头。'),
      );
    });

    test('没有空白分隔的内容不能被误剥', () {
      // 「答案是B」的 B 是题干的一部分，不是噪音。
      expect(
        QuizSearchPolicy.stemFingerprint('这道题答案是B'),
        isNot(QuizSearchPolicy.stemFingerprint('这道题答案是')),
      );
    });

    test('中文结尾不受影响', () {
      expect(
        QuizSearchPolicy.stemFingerprint('机动车不得随意掉头'),
        QuizSearchPolicy.stemFingerprint('机动车不得随意掉头'),
      );
    });

    test('纯英文题干不剥（避免把正常英文题目剥空）', () {
      const en = 'What does this sign mean AB';
      expect(QuizSearchPolicy.stemFingerprint(en), isNotEmpty);
    });

    test('剥完不能把题干剥空', () {
      // 全是噪音的情况：只剩噪音字母，没有中文 → 不剥
      final f = QuizSearchPolicy.stemFingerprint('AB');
      expect(f, isNotEmpty);
    });

    test('不同题目的指纹不能因此撞在一起', () {
      final a = QuizSearchPolicy.stemFingerprint('图中路段不允许掉头。');
      final b = QuizSearchPolicy.stemFingerprint('图中路段允许掉头。');
      expect(a, isNot(b));
    });
  });

  group('③ 拒绝时要给出解释性状态（不是只显示检索中）', () {
    test('拒绝结果带出矛盾答案列表，UI 才能说明"矛盾在哪"', () {
      final r = QuizResult(
        question: 'q',
        error: '互斥',
        refused: true,
        refusedAnswers: const [
          QuizAnswer(text: '允许掉头', correctAnswer: '允许掉头'),
          QuizAnswer(text: '不允许掉头', correctAnswer: '不允许掉头'),
        ],
      );
      expect(r.refusedAnswers.length, 2);
      final o = QuizProbeOutcome.from(r);
      expect(o.detail, contains('允许掉头'));
      expect(o.detail, contains('不允许掉头'));
    });
  });
}

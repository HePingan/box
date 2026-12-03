import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank.dart';
import 'package:box/features/quiz_plugin/domain/quiz_bank_quality.dart';

/// ⚠️ 2026-12-03：护栏 `QuizVisualOnlyStems` 漏掉 360 条题的修正。
///
/// ## 修前状态（全库实测 3461 published）
///
///   · 缺图题 895 条；
///   · 同题干且答案互斥的 37 组 / 376 条；
///   · 现护栏（题干+选项集都相同才触发）只覆盖 8 组 / **16 条**；
///   · **漏掉 29 组 / 360 条**。
///
/// ## 漏因
///
/// `_keyOf` 用「题干+选项集」当分组键。但「这个标志是何含义？」
/// 下面挂着 **234 条题、215 种答案、221 种选项组合** ——
/// 按「题干+选项」划分每组只有 1 条，`group.length < 2` 直接 `continue`，
/// 护栏永不触发 ⇒ 引擎按文字从 215 种答案里蒙一个。
///
/// ## 原注释的假设错在哪
///
/// 原注释写「选项不同的同题干题能凭选项区分，不能被误判成看图题」。
/// 但题干本身无区分度时，**选项不同恰恰说明它们是不同的题**（不同标志），
/// 不是"同一道题的不同选项排布"。文字层面无法确定考的是哪个。
///
/// ## 修正
///
/// 增加路径 2：题干本身无区分度（`quizStemNeedsImage`）且无图 → 也记账。
void main() {
  QuizBankItem mk({
    required String id,
    required String q,
    required List<String> opts,
    required String ans,
    String? imageUrl,
    String? regionHash,
  }) =>
      QuizBankItem(
        id: id,
        question: q,
        type: QuizQuestionType.singleChoice,
        options: opts,
        correctAnswer: ans,
        imageUrl: imageUrl,
        imageRegionHash: regionHash,
      );

  group('★ 路径1（原有）仍要工作：同题干+同选项+答案互斥', () {
    test('三项全同、答案相反 → 记账为需看图', () {
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'a',
          q: '机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。',
          opts: ['正确', '错误'],
          ans: '错误',
        ),
        mk(
          id: 'b',
          q: '机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。',
          opts: ['正确', '错误'],
          ans: '正确',
        ),
      ]);
      expect(s.contains('机动车仪表板上如图所示指示灯亮，提示右侧车门未关闭。'),
          isTrue);
    });
  });

  group('★★ 路径2（新增）：题干无区分度 + 无图，即使选项各不相同', () {
    test('「这个标志是何含义？」选项完全不同 → 现在也被记账', () {
      // 真实数据形态：234 条题共用这个题干，215 种答案
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'a',
          q: '这个标志是何含义？',
          opts: ['残疾人出入口', '注意残疾人', '残疾人专用通道', '残疾人专用停车位'],
          ans: '残疾人专用停车位',
        ),
        mk(
          id: 'b',
          q: '这个标志是何含义？',
          opts: ['边防检查', '禁止通行', '海关检查', '停车检查'],
          ans: '停车检查',
        ),
        mk(
          id: 'c',
          q: '这个标志是何含义？',
          opts: ['高速公路收费站', '高速公路领卡处', 'ETC收费车道', '人工收费车道'],
          ans: '人工收费车道',
        ),
      ]);
      expect(
        s.contains('这个标志是何含义？'),
        isTrue,
        reason: '题干纯指代、无实义，文字层面无法确定考的是哪个标志；'
            '修前因"题干+选项集"分组每组仅 1 条而永不触发 → 从 215 种答案里乱蒙',
      );
    });

    test('「图中指示灯亮起表示」这类题干无区分度的也覆盖', () {
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'a',
          q: '驾驶电动汽车，图中指示灯亮起表示（ ）。',
          opts: ['低荷电状态警告', '正在充电', '动力蓄电池故障', '系统故障'],
          ans: '低荷电状态警告',
        ),
        mk(
          id: 'b',
          q: '驾驶电动汽车，图中指示灯亮起表示（ ）。',
          opts: ['低荷电状态警告', '正在充电', '动力蓄电池故障', '系统故障'],
          ans: '正在充电',
        ),
      ]);
      expect(s.contains('驾驶电动汽车，图中指示灯亮起表示（ ）。'), isTrue);
    });
  });

  group('★ 不能误伤纯文字题（这是原注释担心的点，必须守住）', () {
    test('★★ 情境限定词「图中」不算纯指代（回归挂过 4 条的元凶）', () {
      // quiz_highway_speed_image_missing_test 的真实数据：
      // 「在图中高速公路行驶，车速不得高于（ ）。」选项 [100,110,120,90]
      // 选项本身就能唯一决胜（另外两条同前缀题选项集完全不同），不该推给 AI。
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'q_Dmd_nVL1hN4g',
          q: '在图中高速公路行驶，车速不得高于（ ）。',
          opts: ['100公里/小时', '110公里/小时', '120公里/小时', '90公里/小时'],
          ans: '110公里/小时',
        ),
      ]);
      expect(
        s.contains('在图中高速公路行驶，车速不得高于（ ）。'),
        isFalse,
        reason: '"图中"只是情境限定词，句子仍有实义；'
            '若误判成看图题，会把能正常决胜的限速题推给 AI（又慢又费额度）',
      );
    });

    test('校车/路口这类有实义情境题不记账', () {
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'a',
          q: '驾车遇前方校车在道路右侧停靠时，以下说法错误的是（ ）。',
          opts: ['同向只有一条机动车道，后方机动车应停车等待', '可以正常通行', '鸣喇叭催促', '加速通过'],
          ans: '同向只有一条机动车道，后方机动车应停车等待',
        ),
      ]);
      expect(
        s.contains('驾车遇前方校车在道路右侧停靠时，以下说法错误的是（ ）。'),
        isFalse,
      );
    });

    test('有实义的文字题即使同题干多答案也不记账', () {
      // 这类题选项不同 = 真的是不同题，但**题干本身有区分度**（含具体情境），
      // 判据应判 false。
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'a',
          q: '驾驶机动车在高速公路上倒车，一次记几分？',
          opts: ['3分', '6分', '9分', '12分'],
          ans: '12分',
        ),
        mk(
          id: 'b',
          q: '驾驶机动车在高速公路上倒车，一次记几分？',
          opts: ['3分', '6分', '9分', '12分'],
          ans: '12分',
        ),
      ]);
      expect(
        s.contains('驾驶机动车在高速公路上倒车，一次记几分？'),
        isFalse,
        reason: '纯文字题有实义，文字匹配可靠，不能被推给 AI（既慢又费额度）',
      );
    });

    test('普通法规题不受影响', () {
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'a',
          q: '饮酒后驾驶机动车的一次记6分。',
          opts: ['正确', '错误'],
          ans: '错误',
        ),
      ]);
      expect(s.contains('饮酒后驾驶机动车的一次记6分。'), isFalse);
    });
  });

  group('★ 有图的题不能被记账（匹配器能凭图区分）', () {
    test('题干无区分度但有 imageUrl → 不记账', () {
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'a',
          q: '这个标志是何含义？',
          opts: ['甲', '乙', '丙', '丁'],
          ans: '甲',
          imageUrl: '/api/quiz/images/x.png',
        ),
      ]);
      expect(s.contains('这个标志是何含义？'), isFalse,
          reason: '有图就能区分，不该推给 AI');
    });

    test('有 imageRegionHash 也算有图证据', () {
      final s = QuizVisualOnlyStems.fromItems([
        mk(
          id: 'a',
          q: '这个标志是何含义？',
          opts: ['甲', '乙', '丙', '丁'],
          ans: '甲',
          regionHash: 'abcdef',
        ),
      ]);
      expect(s.contains('这个标志是何含义？'), isFalse);
    });
  });

  group('规模核对：路径2 应显著扩大覆盖', () {
    test('混入 50 条「这个标志是何含义」后，记账数 ≥ 1 且不爆量', () {
      final items = <QuizBankItem>[
        for (var i = 0; i < 50; i++)
          mk(
            id: 'x$i',
            q: '这个标志是何含义？',
            opts: ['选项甲$i', '选项乙$i', '选项丙$i', '选项丁$i'],
            ans: '选项甲$i',
          ),
        mk(
          id: 'plain',
          q: '夜间行车时，前方若出现弯道，灯光照射会发生怎样的变化？',
          opts: ['变远', '变近', '不变', '无法判断'],
          ans: '变远',
        ),
      ];
      final s = QuizVisualOnlyStems.fromItems(items);
      // 同一题干只会记一条（按归一题干去重）
      expect(s.length, 1);
      expect(s.contains('这个标志是何含义？'), isTrue);
      expect(
        s.contains('夜间行车时，前方若出现弯道，灯光照射会发生怎样的变化？'),
        isFalse,
      );
    });
  });
}

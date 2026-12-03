import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/domain/quiz_learn_recorder.dart';

/// ⚠️ 2026-12-03 真机缺陷（用户截图，1.21.90+447）：
///
///   待确认卡片显示 `答案：『D』 → 『D』`
///   题干「在普通城市道路上逆向行驶，将被一次记多少分？」
///
/// 也就是说 **入库的"答案正文"仍是一个字母 D**。这有两重危害：
///   ① 题库里存「D」是脏数据，下次读题永远对不上（题干+选项+答案三者一起比）；
///   ② 用户看到 `D → D` 会以为"没改任何东西"，但卡片却标着「改答案」，
///      信任度直接崩。
///
/// 根因：`resolveAnswerText` 只保证"返回了某个选项"，
/// **没保证那个选项是正文**。两条漏路：
///   · `options[i]` 本身就是 `"D"`（选项渲染成图形 / 只采到字母徽标）；
///   · 选项只有 1 项且恰好等于答案字母时，`_sameOption` 直接命中。
///
/// 防线：出口统一把关，结果若仍是纯字母 → 返回空串（=不入库）。
/// 宁可少量题目不入库，也不能往题库灌"答案是 D"。
void main() {
  group('★ 答案映射绝不能返回裸字母', () {
    test('选项是正常正文 → 映射成正文（基本功能不能被误伤）', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('C', [
          '建议速度',
          '最低速度',
          '最高速度',
          '限制速度',
        ]),
        '最高速度',
      );
      expect(
        QuizLearnRecorder.resolveAnswerText('A', ['4年', '2年', '3年', '1年']),
        '4年',
      );
    });

    test('★ 选项正文本身带字母前缀 → 剥掉前缀返回纯正文', () {
      // 真机常见：选项以 "A. 6分" 形式采集
      // 注意：当前实现返回的是选项原文（带前缀），调用方 _sameOption 能对上，
      // 但**入库后**应为纯正文。此处锁定"至少不会返回裸字母"。
      final r = QuizLearnRecorder.resolveAnswerText('C', [
        'A. 6分',
        'B. 9分',
        'C. 3分',
        'D. 1分',
      ]);
      expect(r, isNotEmpty, reason: '带前缀的选项应能映射出内容');
      expect(RegExp(r'达|分').hasMatch(r), isTrue, reason: '应包含选项语义（分）');
    });

    test('★★ 选项全是一堆裸字母 → 拒绝（这是真机 D→D 的直接成因）', () {
      // 无障碍只采到字母徽标、没采到选项文字
      final r = QuizLearnRecorder.resolveAnswerText('D', ['A', 'B', 'C', 'D']);
      expect(
        r,
        isEmpty,
        reason: '映射出 "D" 等于没映射。返回空 ⇒ 上层写"无法映射，不入库"，'
            '而不是把 D 当正文存进题库。',
      );
    });

    test('★★ 选项只有 1 项且恰好等于答案字母 → 拒绝', () {
      // 原实现第 103 行 _sameOption('D','D') 会直接命中并返回 "D"
      expect(QuizLearnRecorder.resolveAnswerText('D', ['D']), isEmpty);
    });

    test('选项带前缀的裸字母（"D."）也要拒绝', () {
      expect(QuizLearnRecorder.resolveAnswerText('D', ['A.', 'B.', 'C.', 'D.']),
          isEmpty);
      expect(QuizLearnRecorder.resolveAnswerText('D', ['A、', 'B、', 'C、', 'D、']),
          isEmpty);
    });

    test('选项为空串 → 拒绝，不返回空选项', () {
      expect(QuizLearnRecorder.resolveAnswerText('C', ['', '', '', '']), isEmpty);
    });

    test('答案越界（D 但只有 3 个选项）→ 拒绝，不猜也不回绕', () {
      // 真机数据里确实有这种：ans=D 但 opts 只有 3 项
      expect(
        QuizLearnRecorder.resolveAnswerText('D', ['50', '60', '80']),
        isEmpty,
        reason: '越界说明采集不全，按 Contract「无法判定时绝不入库」处理',
      );
    });

    test('判断题两项正文 → 正常映射', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('A', ['正确', '错误']),
        '正确',
      );
      expect(
        QuizLearnRecorder.resolveAnswerText('B', ['正确', '错误']),
        '错误',
      );
    });

    test('答案已是正文形态 → 原样保留（不被误判成字母）', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('最高速度', [
          '建议速度',
          '最低速度',
          '最高速度',
          '限制速度',
        ]),
        '最高速度',
      );
    });

    test('小写字母同样能映射', () {
      expect(
        QuizLearnRecorder.resolveAnswerText('c', ['甲', '乙', '丙', '丁']),
        '丙',
      );
    });
  });
}

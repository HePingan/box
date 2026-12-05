package top.hpa888.box

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 2026-12-05「未命中态泄漏答案」缺陷的 Kotlin 侧护栏测试。
 *
 * 真机事故：徽章灰「未命中」，正文却是「答案：C」，而 C 是卷面上
 * 「答案 A 您选择 C」里**用户选择**的字母。missDisplayAnswer 会把上游
 * 送来的 reason 原样拼进正文，只要上游送来一个像答案的字符串，就会出现
 * 「未命中 + 答案：C」这种自相矛盾的展示。
 *
 * 因此在 missDisplayAnswer 里立不变量：看起来在断言答案的原因一律丢弃，
 * 退化成「未搜到答案」。宁可少给信息，也绝不把可能是错的东西当答案。
 */
class QuizMissAnswerGuardTest {

    @Test
    fun `答案冒号字母 属于答案断言`() {
        assertTrue(looksLikeAnswerAssertion("答案：C"))
        assertTrue(looksLikeAnswerAssertion("答案:C"))
        assertTrue(looksLikeAnswerAssertion("答案 C"))
        assertTrue(looksLikeAnswerAssertion("答案C"))
        assertTrue(looksLikeAnswerAssertion("正确答案A"))
        assertTrue(looksLikeAnswerAssertion("正确答案：B"))
    }

    @Test
    fun `整段只有单个字母 属于答案断言`() {
        assertTrue(looksLikeAnswerAssertion("C"))
        assertTrue(looksLikeAnswerAssertion(" a "))
    }

    @Test
    fun `答案断言混在长文案里也要拦下`() {
        // 真机就是这样：reason 后面被 missDisplayAnswer 拼上 steps。
        assertTrue(looksLikeAnswerAssertion("答案：C · 点右上角紫色 AI 重试"))
    }

    @Test
    fun `正常未命中文案 绝不能误伤`() {
        assertFalse(looksLikeAnswerAssertion(""))
        assertFalse(looksLikeAnswerAssertion("   "))
        assertFalse(looksLikeAnswerAssertion("未搜到答案"))
        assertFalse(looksLikeAnswerAssertion("未搜到答案。点右上角紫色 AI 按钮，用 AI 联网搜题。"))
        assertFalse(looksLikeAnswerAssertion("AI 读屏未成功：timeout"))
        assertFalse(looksLikeAnswerAssertion("读屏失败"))
    }

    @Test
    fun `答案后跟英文单词不算字母答案`() {
        // 「答案：Confidence」不是字母 C 的答案断言，不能被误判成脏数据。
        assertFalse(looksLikeAnswerAssertion("答案：Confidence 低"))
        assertFalse(looksLikeAnswerAssertion("答案：Timeout"))
    }

    @Test
    fun `不含答案字的普通文本放行`() {
        assertFalse(looksLikeAnswerAssertion("本题解析：B 选项正确"))
        assertFalse(looksLikeAnswerAssertion("选项 A 是 30 日"))
    }
}

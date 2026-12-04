package top.hpa888.box

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 解析页/技巧页帧判定。
 *
 * 真机故障（用户 2026-12-03 21:27 日志，考试模式翻页）：
 * `text="本题技巧 进环岛，逆时针。 - 试题详解 有问题 视频讲解"`
 * 被当成题目投递上来 ⇒ 题干为空 ⇒ 垃圾指纹进节流状态
 * ⇒ 真正的新题被「同题冷却」挡住（表现为"采集落后一题"）。
 *
 * 核心权衡：**宁可放过解析页（Dart 侧还有拦截），也不能丢真实题干**。
 * 丢题干是直接丢题，比多跑一轮严重得多。
 */
class AnalysisHintFramePolicyTest {

    @Test
    fun `纯解析页帧必须拦下`() {
        // 用户 21:27 日志原文
        assertTrue(
            AnalysisHintFramePolicy.isHintFrame(
                "本题技巧 进环岛，逆时针。 - 试题详解 有问题 视频讲解",
            ),
        )
    }

    @Test
    fun `全是区块标题的帧要拦`() {
        assertTrue(
            AnalysisHintFramePolicy.isHintFrame(
                "本题技巧\n试题详解\n视频讲解\n相关问题",
            ),
        )
    }

    @Test
    fun `带冒号内容的技巧行也算标题`() {
        assertTrue(
            AnalysisHintFramePolicy.isHintFrame(
                "本题技巧：进环岛逆时针\n试题详解：\n视频讲解：",
            ),
        )
    }

    @Test
    fun `真实判断题不能误伤`() {
        // 真机那道环岛题（有题干有选项，只是没答案 —— 那是考试模式正常形态）
        val frame = """
            驾驶机动车在进入环岛路口时应按顺时针方向行驶，必要时减速或停车让行。
            A 正确
            B 错误
        """.trimIndent()
        assertFalse(
            "这条是真实题干，若被当解析页丢掉就是直接丢题",
            AnalysisHintFramePolicy.isHintFrame(frame),
        )
    }

    @Test
    fun `真实单选题不能误伤`() {
        val frame = """
            红圈内路面标记表示该车道（ ）。
            A 解除80公里/小时限速
            B 最低限速为80公里/小时
            C 平均速度为80公里/小时
            D 最高限速为80公里/小时
            本题技巧
        """.trimIndent()
        assertFalse(
            "题干+选项齐全，末尾挂了个「本题技巧」也是正常卷面",
            AnalysisHintFramePolicy.isHintFrame(frame),
        )
    }

    @Test
    fun `题干加解析面板不能误伤`() {
        // 非考试模式下卷面底部就会显示解析，这是最有价值的学习场景
        val frame = """
            驾驶机动车进入环岛路口时，应顺时针方向行驶，必要时减速或停车让行。
            A 正确
            B 错误
            答案：错误
            解析：进入环岛应逆时针行驶。
            本题技巧
            视频讲解
        """.trimIndent()
        assertFalse(
            "这是带答案和解析的完整帧，正是要采集的",
            AnalysisHintFramePolicy.isHintFrame(frame),
        )
    }

    @Test
    fun `空帧按解析页处理（没什么可投递的）`() {
        assertTrue(AnalysisHintFramePolicy.isHintFrame(""))
        assertTrue(AnalysisHintFramePolicy.isHintFrame("   \n  \n"))
    }

    @Test
    fun `两行里一行标题一行正文 也算解析页`() {
        // ⚠️ 2026-12-03 修正：这条断言原先写反了。
        //
        // 早期设计是「≥3 行才触发比例规则」，所以两行不判。改判据后
        // （整帧没有任何一段像题干 ⇒ 解析页）这个帧必须被拦：
        //   「进环岛逆时针行驶」是**技巧正文**，不是题干 —— 它 9 个字、
        //   没有疑问词/选项前缀/括号，达不到题干量级。
        // 若放它过去，下游只会得到 `题干为空`，白白污染节流状态。
        assertTrue(
            AnalysisHintFramePolicy.isHintFrame("本题技巧\n进环岛逆时针行驶"),
        )
    }

    @Test
    fun `短纯文字题不能误伤`() {
        assertFalse(
            AnalysisHintFramePolicy.isHintFrame(
                "图中标志表示什么？\nA 注意行人\nB 人行横道",
            ),
        )
    }

    @Test
    fun `题干很长但只有句号（判断题典型形态）不能误伤`() {
        // 判断题题干常常既无疑问词也无选项前缀，只有句末句号。
        // 第一版判据（只认疑问词/括号/选项前缀）会把这类整类误杀。
        assertFalse(
            AnalysisHintFramePolicy.isHintFrame(
                "机动车驾驶人饮酒后驾驶机动车的一次记12分并暂扣六个月驾驶证。\nA 正确\nB 错误",
            ),
        )
    }
}

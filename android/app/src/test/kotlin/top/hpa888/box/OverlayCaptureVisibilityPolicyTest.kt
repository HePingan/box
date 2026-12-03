package top.hpa888.box

import android.view.View
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 截图前隐藏悬浮窗的决策测试。
 *
 * 背景（用户 20:31 截图 + 20:32 自检日志）：
 *   悬浮窗压在卷面底部「答案 A / 回答正确」一栏上，
 *   而 takeScreenshot 截的是整屏合成结果（含浮层），
 *   于是 OCR `answer=(空)` → verdict=unknown → 新题一条都不入库。
 *   用户看到的就是「答了很多新题，待确认还是那两道」。
 */
class OverlayCaptureVisibilityPolicyTest {

    @Test
    fun `浮层不存在时不做任何事`() {
        assertEquals(
            OverlayCaptureVisibilityPolicy.Action.NOOP,
            OverlayCaptureVisibilityPolicy.decide(null),
        )
    }

    @Test
    fun `浮层可见时必须隐藏`() {
        assertEquals(
            OverlayCaptureVisibilityPolicy.Action.HIDE_AND_RESTORE,
            OverlayCaptureVisibilityPolicy.decide(View.VISIBLE),
        )
    }

    @Test
    fun `浮层本来就不可见时不重复隐藏`() {
        // 关键：用户可能主动把浮层收起来了，此时去设 INVISIBLE 再恢复
        // 会把它强行弹出来，属于打扰
        assertEquals(
            OverlayCaptureVisibilityPolicy.Action.NOOP,
            OverlayCaptureVisibilityPolicy.decide(View.INVISIBLE),
        )
        assertEquals(
            OverlayCaptureVisibilityPolicy.Action.NOOP,
            OverlayCaptureVisibilityPolicy.decide(View.GONE),
        )
    }

    @Test
    fun `恢复时回到原状态而不是硬编码 VISIBLE`() {
        // 若这里返回 VISIBLE，用户手动隐藏的浮层会在每次截图后被弹出来
        assertEquals(View.VISIBLE, OverlayCaptureVisibilityPolicy.restoreTo(View.VISIBLE))
        assertEquals(View.INVISIBLE, OverlayCaptureVisibilityPolicy.restoreTo(View.INVISIBLE))
        assertEquals(View.GONE, OverlayCaptureVisibilityPolicy.restoreTo(View.GONE))
    }

    @Test
    fun `原状态丢失时保守恢复为不可见`() {
        // 宁可让浮层暂时不显示，也不能让它挡答案 ——
        // 挡答案会让整条学习链路失效（本次修的就是这个）
        assertEquals(
            View.INVISIBLE,
            OverlayCaptureVisibilityPolicy.restoreTo(null),
        )
    }
}

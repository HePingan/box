package top.hpa888.box

/**
 * ⚠️ 2026-12-03：截图前要不要先隐藏悬浮窗。
 *
 * ## 真机故障（用户 20:31 截图 + 20:32 自检日志）
 *
 * 用户问「答了很多新题了，为啥子还是两道」，同时反映「图一悬浮窗提示优化一下」。
 *
 * 自检日志里的关键证据：
 *
 * ```
 * PARSE  type=true_false qLen=17 opts=2 answer=(空) sawOpt=true
 * RESULT 学习入库：跳过 kind=skipped verdict=unknown
 *        reason=没读到「答案：」行，无法确定正确答案，不入库
 * ```
 *
 * `sawOpt=true` 说明**题干和选项都读到了**，唯独 `answer=(空)`。
 * 而同一张截图里，AI 悬浮窗正好压在卷面底部「答案 A / 回答正确」那一栏上。
 *
 * 根因：`takeScreenshot(DEFAULT_DISPLAY)` 截的是**整个屏幕合成结果**，
 * 包括我们自己的无障碍悬浮窗。悬浮窗压住答案区 ⇒ 答案区像素被覆盖
 * ⇒ OCR 读不到「答案」行 ⇒ verdict 只能判 unknown ⇒
 * 新题一条都进不了待确认（这也是"答了很多新题却还是两道"的直接原因）。
 *
 * 修法：**截图前把浮层设为 INVISIBLE，截图完成后立即恢复**。
 * 顺序必须是「隐藏 → 发起截图 → 在回调里恢复」，
 * 因为 takeScreenshot 是异步的，提前恢复会把浮层又拍进去。
 *
 * ## 为什么要单独抽成纯函数
 *
 * 「什么时候需要隐藏」有三种边界，Service 里带状态不好测：
 *   1. 浮层不存在（用户还没开过） → 不用隐藏；
 *   2. 浮层本来就是 INVISIBLE/GONE → 不用重复隐藏，也不需要恢复；
 *   3. 浮层可见 → 必须隐藏，且**必须记住原状态**，恢复时不能想当然设成 VISIBLE
 *      （否则会把用户主动隐藏的浮层又强行弹出来）。
 */
object OverlayCaptureVisibilityPolicy {

    /** 截图前应当怎么处理浮层。 */
    enum class Action {
        /** 浮层本就不可见 —— 什么都不用做，也不需要恢复。 */
        NOOP,

        /** 浮层可见 —— 截图前设为 INVISIBLE，截图后恢复为原可见性。 */
        HIDE_AND_RESTORE,
    }

    /**
     * 根据当前可见性决定动作。
     *
     * @param currentVisibility 浮层当前的 `View.getVisibility()`；
     *        `null` 表示浮层视图不存在（还没创建）。
     */
    fun decide(currentVisibility: Int?): Action {
        // 浮层不存在 ⇒ 没什么可挡的
        if (currentVisibility == null) return Action.NOOP
        // 已经不可见 ⇒ 截图本来就不会拍到它，别去动用户的隐藏状态
        if (currentVisibility != android.view.View.VISIBLE) return Action.NOOP
        return Action.HIDE_AND_RESTORE
    }

    /**
     * 恢复时的目标可见性。
     *
     * 恒等于截图前的原值 —— **绝不能** 硬编码 VISIBLE。
     * 用户可能手动把浮层折叠/隐藏了，恢复时弹出来会显得很突兀。
     */
    fun restoreTo(originalVisibility: Int?): Int {
        return originalVisibility ?: android.view.View.INVISIBLE
    }
}

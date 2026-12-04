package top.hpa888.box

/**
 * ⚠️ 2026-12-03（问题 C）：解析页/技巧页帧的判定。
 *
 * ## 真机故障（用户 21:27 日志，考试模式翻页）
 *
 * ```
 * PARSE parsed rawLines=6 lines=4 qLen=0 opts=0 sawOpt=false q=""
 * PARSE 题干为空：题库必然查不到，属解析器/采集问题
 * text="本题技巧 进环岛，逆时针。 - 试题详解 有问题 视频讲解"
 * ```
 *
 * 用户当时在**做题**，屏幕上有题干和 A/B 选项，采集却抓到了解析页的
 * 「本题技巧」区块。原因是翻页瞬间无障碍树还停留在上一次的解析页，
 * 而这份文本含「题」字，通过了 `QUIZ_KEYWORDS` 粗过滤，被当成题目投递。
 *
 * ## 后果不只是浪费一轮
 *
 * 垃圾指纹进 Dart 侧节流状态后，真正的新题会被「同题冷却」挡在门外 ——
 * 用户看到的就是「采集落后一题」。
 *
 * ## 判定思路
 *
 * 解析/技巧页与真实题目的结构差异：
 *   · 解析页：文字**几乎全是**区块标题（本题技巧/试题详解/视频讲解/相关问题），
 *     正文很少或没有；
 *   · 真实题目：一定有题干正文（哪怕短），区块标题只是附属。
 *
 * 所以判据是「区块标题行占比高」而不是「含不含标题」——
 * 真实题目的解析面板也会含这些字样，不能一刀切。
 */
object AnalysisHintFramePolicy {

    /** 解析/技巧页的区块标题（整行只可能是这些，或带标点）。 */
    private val BLOCK_TITLES = listOf(
        "本题技巧",
        "本题口诀",
        "试题详解",
        "题目解析",
        "答案解析",
        "视频讲解",
        "相关问题",
        "答题技巧",
        "技巧",
        "详解",
        "解析",
    )

    /**
     * 整帧是否只是「解析页/技巧页」。
     *
     * @param text 采集到的清洗后文本（可能多行）
     * @return true = 这帧不是题目，不该投递
     */
    fun isHintFrame(text: String): Boolean {
        val lines = text.lines()
            .map { it.trim() }
            .filter { it.isNotEmpty() }
        if (lines.isEmpty()) return true

        // ⚠️ 2026-12-03：真机那帧是**单行空格分隔**的：
        //   "本题技巧 进环岛，逆时针。 - 试题详解 有问题 视频讲解"
        // 只按换行切分的话整帧只有 1 行，永远判不出。
        // 所以先按换行切，再对每行按分隔符二次切开。
        val segments = lines
            .flatMap { splitSegments(it) }
            .map { it.trim() }
            .filter { it.isNotEmpty() }
        if (segments.isEmpty()) return true

        var blockTitleSegments = 0
        var stemishSegments = 0
        for (seg in segments) {
            if (isBlockTitleLine(seg)) blockTitleSegments++
            if (looksLikeStem(seg)) stemishSegments++
        }

        // 全部都是区块标题 ⇒ 一定是解析/技巧页
        if (blockTitleSegments == segments.size) return true

        // ⚠️ 2026-12-03 第二版判据（第一版用「标题占比 ≥80%」判不出真机那帧）：
        //
        // 真机那帧切成 5 段是：
        //   ["本题技巧", "进环岛，逆时针。", "试题详解", "有问题", "视频讲解"]
        // 标题只占 3/5 = 60%，不够 80% ⇒ 漏判。
        //
        // 但「进环岛，逆时针。」「有问题」是**技巧正文**，不是题干：
        // 它们没有疑问词、没有选项前缀、没有填空括号，也没有足够长度。
        //
        // 所以真正的判据是「**整帧没有任何一段像题干**」：
        // 真实题目必然有题干正文，而解析页只有标题 + 短语。
        // 这比比例阈值稳，也不会因为解析页多一行文字就漏判。
        if (blockTitleSegments > 0 && stemishSegments == 0) return true

        return false
    }

    /**
     * 把一行按常见分隔符**递归**切成片段。
     *
     * ⚠️ 真机那帧是：
     *   "本题技巧 进环岛，逆时针。 - 试题详解 有问题 视频讲解"
     * 第一版只切一次（按 `-`）得到两段，每段里标题和正文还是粘在一起：
     *   ["本题技巧 进环岛，逆时针。", "试题详解 有问题 视频讲解"]
     * 于是 `isBlockTitleLine` 判不出（段首虽是标题但整段不等于标题），
     * 整帧被当成"有正文"放过去了 —— 测试因此失败。
     *
     * 现在每段继续往下切，直到切不动为止，让每个标题独立成段。
     */
    private fun splitSegments(line: String): List<String> {
        val out = mutableListOf<String>()
        val queue = ArrayDeque(listOf(line))
        while (queue.isNotEmpty()) {
            val cur = queue.removeFirst().trim()
            if (cur.isEmpty()) continue
            val next = splitOnce(cur)
            if (next.size <= 1) {
                out.add(cur)
            } else {
                queue.addAll(next)
            }
        }
        return out
    }

    /** 切一刀。返回 size <= 1 表示切不动。 */
    private fun splitOnce(s: String): List<String> {
        // 「- 」是解析页里区块之间的显式分隔符
        val byDash = s.split(Regex("\\s+-\\s+|\\s+[·•]\\s+|\\s{2,}"))
        if (byDash.size > 1) return byDash
        // 空格：只在「每段都短」时才切，避免把题干正文切碎
        val bySpace = s.split(Regex("\\s+"))
        if (bySpace.size >= 2 && bySpace.all { it.length <= 8 }) {
            return bySpace
        }
        return listOf(s)
    }

    /**
     * 该行是否只是区块标题（允许前后标点/分隔符）。
     *
     * 例：「本题技巧」「- 试题详解」「视频讲解」→ true
     *     「进环岛，逆时针。」→ false（这是正文）
     */
    private fun isBlockTitleLine(line: String): Boolean {
        val stripped = line.trim().trim('-', '·', '•', '.', '。', '：', ':', '、', ' ')
        if (stripped.isEmpty()) return true
        // 精确等于某个标题
        if (BLOCK_TITLES.any { stripped == it }) return true
        // 「本题技巧：xxx」这种带内容的，也算标题行（内容归解析，不是题干）
        if (BLOCK_TITLES.any { stripped.startsWith("$it：") || stripped.startsWith("$it:") }) {
            return true
        }
        return false
    }

    /**
     * 该段像不像题干正文。
     *
     * ⚠️ 2026-12-03：判据要**宽松**——宁可放过解析页（Dart 侧还有一道拦截），
     * 也不能把真实题干当解析页丢掉（那是直接丢题）。
     *
     * 真机实证（判断题）：
     *   「驾驶机动车在进入环岛路口时应按顺时针方向行驶，必要时减速或停车让行。」
     * 这段话**没有疑问词、没有选项前缀、没有括号**，只有句末句号 ——
     * 若只认疑问词/选项/括号，判断题整类都会被误杀。
     */
    private fun looksLikeStem(line: String): Boolean {
        val s = line.trim()
        if (s.isEmpty()) return false
        // 题干一定有相当长度（选项、"有问题"这类 UI 短语都很短）
        if (s.length < 12) return false
        // 疑问 / 填空 / 选项前缀：最典型的题干特征
        if (s.contains('？') || s.contains('?')) return true
        if (s.contains("（ ）") || s.contains("（  ）") || s.contains("()")) return true
        if (Regex("^[A-HＡ-Ｈ][.、．:：)]").containsMatchIn(s)) return true
        // 长句子：含中文标点且达到题干量级 ⇒ 是正文而不是 UI 短语。
        // 「进环岛，逆时针。」只有 8 字，达不到 12；「有问题」3 字也不行。
        if (s.length >= 15 && (s.contains('，') || s.contains('。') || s.contains('、'))) {
            return true
        }
        return false
    }
}

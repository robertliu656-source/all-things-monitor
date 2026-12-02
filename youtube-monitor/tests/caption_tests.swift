import Foundation

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected {
        fputs("FAIL [\(label)]: expected \(expected), got \(actual)\n", stderr)
        exit(1)
    }
}

func runTests() {
    let t0 = Date(timeIntervalSince1970: 1000)

    // 1. 中英文智能拼接与增量提取
    assertEqual(normalizeCaption("奇怪\n的\n是\n，\n他们\n是\n怎么"), "奇怪的是，他们是怎么", "cjk joined without extra spaces")
    assertEqual(normalizeCaption("Hello\nworld\ntoday"), "Hello world today", "english joined with single space")
    assertEqual(extractCaptionDelta(previous: "这是一对双子摩天大楼，", current: "这是一对双子摩天大楼，高度超过五百米"), "高度超过五百米", "prefix growth delta")
    assertEqual(extractCaptionDelta(previous: "这是一对双子摩天大楼，高度超过五百米", current: "高度超过五百米建在沙漠中央"), "建在沙漠中央", "rolling overlap delta")
    assertEqual(extractCaptionDelta(previous: "完全不同的上一句", current: "全新的下一句"), "全新的下一句", "fresh sentence delta")

    // 2. 默认按需模式：不主动播报，但随时可读当前句与空档回退句
    do {
        var tracker = CaptionTracker(settleSeconds: 0.35)
        assertEqual(tracker.observe("这是一对双子摩天大楼，", now: t0, liveFollowEnabled: false), nil, "on-demand stays silent")
        assertEqual(tracker.currentCaptionForRead(now: t0), "这是一对双子摩天大楼，", "reads current live caption")
        assertEqual(tracker.observe("", now: t0.addingTimeInterval(1.0), liveFollowEnabled: false), nil, "blank stays silent")
        assertEqual(tracker.currentCaptionForRead(now: t0.addingTimeInterval(2.0)), "这是一对双子摩天大楼，", "falls back to recent caption on blank gap")
    }

    // 3. 双击连读上下文：合并最近几句并去重叠
    do {
        var tracker = CaptionTracker(settleSeconds: 0.35)
        _ = tracker.observe("第一句话说到这里", now: t0, liveFollowEnabled: false)
        _ = tracker.observe("第一句话说到这里，紧接着第二句", now: t0.addingTimeInterval(1.0), liveFollowEnabled: false)
        _ = tracker.observe("紧接着第二句，最后是第三句。", now: t0.addingTimeInterval(2.0), liveFollowEnabled: false)
        assertEqual(tracker.recentContextForRead(now: t0.addingTimeInterval(2.5), maxEntries: 3), "第一句话说到这里，紧接着第二句，最后是第三句。", "merges recent context without repeating overlap")
    }

    // 4. 实时跟读模式（整句字幕）：稳定 0.35 秒后播报且只读增量
    do {
        var tracker = CaptionTracker(settleSeconds: 0.35)
        assertEqual(tracker.observe("第一句内容", now: t0, liveFollowEnabled: true), nil, "settle starts")
        assertEqual(tracker.observe("第一句内容", now: t0.addingTimeInterval(0.4), liveFollowEnabled: true), "第一句内容", "emits after settle")
        assertEqual(tracker.observe("第一句内容", now: t0.addingTimeInterval(0.8), liveFollowEnabled: true), nil, "no duplicate")
        assertEqual(tracker.observe("第一句内容\n第二句内容", now: t0.addingTimeInterval(1.0), liveFollowEnabled: true), nil, "growth settles")
        assertEqual(tracker.observe("第一句内容\n第二句内容", now: t0.addingTimeInterval(1.4), liveFollowEnabled: true), "第二句内容", "emits only delta")
    }

    // 5. 实时跟读模式（逐词滚动字幕）：遇到标点或超时立刻分段直出，不再憋 10 秒
    do {
        var tracker = CaptionTracker(settleSeconds: 0.35, maxStreamWaitSeconds: 1.2, maxStreamChars: 16)
        assertEqual(tracker.observe("奇怪", now: t0, liveFollowEnabled: true), nil, "word 1")
        assertEqual(tracker.observe("奇怪\n的", now: t0.addingTimeInterval(0.2), liveFollowEnabled: true), nil, "word 2")
        // 遇到逗号且满 4 字，立刻直出标点前小句
        assertEqual(tracker.observe("奇怪\n的\n是\n，\n他们", now: t0.addingTimeInterval(0.4), liveFollowEnabled: true), "奇怪的是，", "punctuation flush emits immediately")
        // 后续无标点连续逐词蹦字，超过 1.2 秒立刻直出
        assertEqual(tracker.observe("奇怪\n的\n是\n，\n他们\n是", now: t0.addingTimeInterval(0.7), liveFollowEnabled: true), nil, "accumulating")
        assertEqual(tracker.observe("奇怪\n的\n是\n，\n他们\n是\n怎么", now: t0.addingTimeInterval(1.0), liveFollowEnabled: true), nil, "accumulating 2")
        assertEqual(tracker.observe("奇怪\n的\n是\n，\n他们\n是\n怎么\n做到", now: t0.addingTimeInterval(1.7), liveFollowEnabled: true), "他们是怎么做到", "timeout flush emits without waiting for pause")
    }

    // 5. 电视直播/自动翻译微调：清理 >> 前缀，不因中段微调重读整句
    assertEqual(normalizeCaption(">> 我觉得是安德鲁开枪了。"), "我觉得是安德鲁开枪了。", "strip >> marker")
    let revisedDelta = extractCaptionDelta(
        previous: "我觉得是安德鲁开枪了。或许。",
        current: ">> 我以为是安德鲁开枪了。或许。\n好的。这是安德鲁吗"
    )
    assertEqual(revisedDelta, "好的。这是安德鲁吗", "anchor match avoids re-reading revised line 1")

    let minorTweak = extractCaptionDelta(
        previous: "我觉得是安德鲁开枪了。",
        current: "我以为是安德鲁开枪了。"
    )
    assertEqual(minorTweak, "", "skip high-overlap minor translation tweak")

    print("ALL CAPTION TESTS PASSED")
}

@main
struct CaptionTests {
    static func main() {
        runTests()
    }
}

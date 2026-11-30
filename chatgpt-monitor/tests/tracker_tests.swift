import Foundation

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected {
        fputs("FAIL [\(label)]: expected \(expected), got \(actual)\n", stderr)
        exit(1)
    }
}

func appendLine(_ line: String, to url: URL) {
    let data = Data((line + "\n").utf8)
    if FileManager.default.fileExists(atPath: url.path) {
        let handle = try! FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        handle.write(data)
        try! handle.close()
    } else {
        try! data.write(to: url)
    }
}

func runTests() {
    let t0 = Date(timeIntervalSince1970: 1000)

    // 1. UI ReplyTracker 首次启动跳过旧回复
    do {
        var tracker = ReplyTracker(settleSeconds: 0.5)
        let old = CapturedReply(text: "历史回复内容", ordinal: 2, complete: true)
        assertEqual(tracker.observe(title: "对话A", reply: old, now: t0), nil, "initial baseline skipped")
        assertEqual(tracker.observe(title: "对话A", reply: old, now: t0.addingTimeInterval(1.0)), nil, "baseline stays silent")
    }

    // 2. UI ReplyTracker 生成中 -> 完成 -> 稳定后播报
    do {
        var tracker = ReplyTracker(settleSeconds: 0.5)
        _ = tracker.observe(title: "对话A", reply: CapturedReply(text: "旧回复", ordinal: 2, complete: true), now: t0)
        assertEqual(tracker.observe(title: "对话A", reply: CapturedReply(text: "正在生成", ordinal: 4, complete: false), now: t0.addingTimeInterval(1.0)), nil, "streaming not spoken")
        let done = CapturedReply(text: "这是新的完整回复。", ordinal: 4, complete: true)
        assertEqual(tracker.observe(title: "对话A", reply: done, now: t0.addingTimeInterval(2.0)), nil, "first complete starts settle")
        assertEqual(tracker.observe(title: "对话A", reply: done, now: t0.addingTimeInterval(2.6)), "这是新的完整回复。", "spoken after settle")
        assertEqual(tracker.observe(title: "对话A", reply: done, now: t0.addingTimeInterval(3.5)), nil, "no duplicate speak")

        // 新对话自动改标题，不应重复播报同一条回复
        tracker.renameContext(to: "对话A（自动标题）")
        assertEqual(tracker.observe(title: "对话A（自动标题）", reply: done, now: t0.addingTimeInterval(4.5)), nil, "rename context keeps delivered")
    }

    // 2b. 手动重读刷新后，不应再次自动触发同一条回复
    do {
        var tracker = ReplyTracker(settleSeconds: 0.5)
        let r = CapturedReply(text: "当前对话最新回复", ordinal: 2, complete: true)
        tracker.markCurrentDelivered(title: "对话B", reply: r)
        assertEqual(tracker.observe(title: "对话B", reply: r, now: t0.addingTimeInterval(1.0)), nil, "marked delivered stays silent")
    }

    // 3. CodexRolloutWatcher 增量监听 + 过滤 ::browser-complete
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex_test_\(UUID().uuidString)", isDirectory: true)
        let dayDir = dir.appendingPathComponent("2026/11/27", isDirectory: true)
        try! FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rollout = dayDir.appendingPathComponent("rollout-2026-11-27T21-00-00-test.jsonl")
        appendLine(#"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"历史 Codex 回复"}]}}"#, to: rollout)

        let watcher = CodexRolloutWatcher(sessionsDir: dir, recentLimit: 8)
        assertEqual(watcher.poll(), [], "rollout bootstrap skips old")
        assertEqual(watcher.latestReply?.text, "历史 Codex 回复", "rollout caches latest")

        appendLine(#"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"::browser-complete{title=\"done\"}"}]}}"#, to: rollout)
        assertEqual(watcher.poll(), [], "browser-complete ignored")

        appendLine(#"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"新的 **Codex** 回复。"}]}}"#, to: rollout)
        let r = watcher.poll()
        assertEqual(r.count, 1, "new rollout reply emitted")
        assertEqual(r.first?.text, "新的 **Codex** 回复。", "new rollout text matches")
        assertEqual(watcher.poll(), [], "no duplicate rollout")
    }

    // 4. 朗读清洗与分段
    do {
        assertEqual(sanitizeForSpeech("## 标题\n**重点**和`代码`与[说明](https://example.com)"), "标题\n重点和代码与说明", "markdown sanitized")
        let longText = String(repeating: "这是一段用来测试自动分段朗读的中文句子。", count: 15)
        let segs = splitSegments(longText, maxChars: 120)
        assertEqual(segs.count > 1, true, "long text splits")
        assertEqual(segs.joined(), longText, "segments preserve full text")
    }

    print("ALL TRACKER TESTS PASSED")
}

@main
struct TrackerTests {
    static func main() {
        runTests()
    }
}

import Foundation

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected {
        fputs("FAIL [\(label)]: expected \(expected), got \(actual)\n", stderr)
        exit(1)
    }
}

func makeTempDir() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("agy_monitor_test_\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func transcriptURL(brain: URL, conv: String) -> URL {
    let dir = brain
        .appendingPathComponent(conv, isDirectory: true)
        .appendingPathComponent(".system_generated/logs", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("transcript_full.jsonl")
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

@main
struct TranscriptTests {
    static func main() {
        let root = makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let brain = root.appendingPathComponent("brain", isDirectory: true)
        let annotations = root.appendingPathComponent("annotations", isDirectory: true)
        try! FileManager.default.createDirectory(at: brain, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: annotations, withIntermediateDirectories: true)

        // 1. 准备两个主对话 + 一个子代理对话
        let logA = transcriptURL(brain: brain, conv: "conv-a")
        appendLine(#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"A问题"}"#, to: logA)
        appendLine(#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"对话A最后一条"}"#, to: logA)

        let logB = transcriptURL(brain: brain, conv: "conv-b")
        appendLine(#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"B问题"}"#, to: logB)
        appendLine(#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"对话B最后一条"}"#, to: logB)

        // 2. annotations 决定当前打开的是 conv-a
        try! #"title:"对话A"  last_user_view_time:{seconds:2000  nanos:500000000}"#
            .write(to: annotations.appendingPathComponent("conv-a.pbtxt"), atomically: true, encoding: .utf8)
        try! #"title:"对话B"  last_user_view_time:{seconds:1500  nanos:100000000}"#
            .write(to: annotations.appendingPathComponent("conv-b.pbtxt"), atomically: true, encoding: .utf8)

        let active1 = resolveActiveConversation(annotationsDir: annotations)
        assertEqual(active1?.conversationID, "conv-a", "active conversation is conv-a")
        assertEqual(active1?.title, "对话A", "active title is 对话A")

        let watcher = TranscriptWatcher(brainDir: brain, recentLimit: 16, includeSubagents: false)
        assertEqual(watcher.poll(activeConversationID: "conv-a"), [], "bootstrap skips old")

        // 3. 后台对话 conv-b 产生新回复时，当前在 conv-a 不应朗读 conv-b
        appendLine(#"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"对话B的新后台回复"}"#, to: logB)
        assertEqual(watcher.poll(activeConversationID: "conv-a"), [], "background conv-b reply ignored while viewing conv-a")

        // 4. 当前对话 conv-a 产生新回复 -> 立即返回
        appendLine(#"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"对话A的新回复"}"#, to: logA)
        let rA = watcher.poll(activeConversationID: "conv-a")
        assertEqual(rA.count, 1, "active conv-a reply emitted")
        assertEqual(rA.first?.text, "对话A的新回复", "active conv-a text matches")

        // 5. 切到 conv-b 后，latestReplyForConversation 返回 conv-b 的最后一条，且不会误回放 conv-a
        try! #"title:"对话B"  last_user_view_time:{seconds:3000  nanos:0}"#
            .write(to: annotations.appendingPathComponent("conv-b.pbtxt"), atomically: true, encoding: .utf8)
        let active2 = resolveActiveConversation(annotationsDir: annotations)
        assertEqual(active2?.conversationID, "conv-b", "switched to conv-b")
        assertEqual(watcher.latestReplyForConversation("conv-b")?.text, "对话B的新后台回复", "replay targets current conv-b")
        assertEqual(watcher.latestReplyForConversation("conv-a")?.text, "对话A的新回复", "conv-a latest intact")

        // 6. 朗读清洗与分段
        let sanitized = sanitizeForSpeech("## 标题\n**重要**内容和`代码`与[链接文字](https://example.com)")
        assertEqual(sanitized, "标题\n重要内容和代码与链接文字", "markdown sanitized")

        // 7. 中间进展播报（update_focus）实时返回，但不覆盖 latestReplyForConversation 的正式回复
        appendLine(#"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"update_focus","args":{"focus":"发布 X 帖子并核对主页显示"}}]}"#, to: logB)
        let rProgress = watcher.poll(activeConversationID: "conv-b")
        assertEqual(rProgress.count, 1, "update_focus progress emitted")
        assertEqual(rProgress.first?.text, "发布 X 帖子并核对主页显示", "progress text matches")
        assertEqual(rProgress.first?.isProgress, true, "progress flag set")
        assertEqual(watcher.latestReplyForConversation("conv-b")?.text, "对话B的新后台回复", "replay still targets formal reply")

        // 8. 复现漏读场景：conv-a 的 last_user_view_time 未更新（仍落后于 conv-b=3000），
        //    但用户在 conv-a 发送了新消息（step_index > 0），同轮或随后收到的回复必须切回 conv-a 并朗读
        appendLine(#"{"step_index":3,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"1970-01-01T00:58:20Z","content":"用户回到A继续提问"}"#, to: logA)
        appendLine(#"{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"对话A在未刷新view_time后的新回复"}"#, to: logA)
        var resolvedConv = "conv-b"
        let rStaleView = watcher.poll(activeConversationID: resolvedConv) { activity in
            if let active = resolveActiveConversation(annotationsDir: annotations, extraActivity: activity) {
                resolvedConv = active.conversationID
            }
            return resolvedConv
        }
        assertEqual(resolvedConv, "conv-a", "interactive USER_INPUT switches active to conv-a despite stale last_user_view_time")
        assertEqual(rStaleView.count, 1, "reply in conv-a emitted in same poll tick")
        assertEqual(rStaleView.first?.text, "对话A在未刷新view_time后的新回复", "reply text matches conv-a")

        // 9. 后台定时自动化任务（只有 step_index=0 且 pbtxt 无 last_user_view_time）不应抢占当前活跃对话
        let logAuto = transcriptURL(brain: brain, conv: "conv-auto")
        try! #"title:"后台定时任务""#
            .write(to: annotations.appendingPathComponent("conv-auto.pbtxt"), atomically: true, encoding: .utf8)
        appendLine(#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"1970-01-01T01:06:40Z","content":"定时任务提示词"}"#, to: logAuto)
        appendLine(#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"定时任务回复不应朗读"}"#, to: logAuto)
        let rAuto = watcher.poll(activeConversationID: resolvedConv) { activity in
            if let active = resolveActiveConversation(annotationsDir: annotations, extraActivity: activity) {
                resolvedConv = active.conversationID
            }
            return resolvedConv
        }
        assertEqual(resolvedConv, "conv-a", "background automation must not hijack active conversation")
        assertEqual(rAuto, [], "background automation reply must not be spoken")

        // 10. 小数点与自然断句测试：6.3、17.25、1,200.50、14:53、版本 0.1.5 绝不能被拆断
        let decimalText = "今天盘后数据显示，公司季度营收同比增长了 6.3%，每股收益达到 17.25 美元，同时活跃用户数突破 1,200.50 万，会议定于 14:53 开始，软件版本升级到 0.1.5，整体表现超出市场预期。"
        let decimalSegs = splitSegments(decimalText, maxChars: 95, firstMaxChars: 60)
        assertEqual(decimalSegs.count >= 2, true, "long decimal text splits into multiple segments")
        for token in ["6.3%", "17.25", "1,200.50", "14:53", "0.1.5"] {
            assertEqual(decimalSegs.contains { $0.contains(token) }, true, "token \(token) must remain intact across segments: \(decimalSegs)")
        }
        // 无标点长文本也不应撕裂小数 17.25%
        let noPunct = String(repeating: "测", count: 58) + "17.25%" + String(repeating: "试", count: 40)
        let noPunctSegs = splitSegments(noPunct, maxChars: 60, firstMaxChars: 60)
        assertEqual(noPunctSegs.contains { $0.contains("17.25%") }, true, "17.25% must not be torn even without punctuation: \(noPunctSegs)")

        // 11. 流式追读按句切分测试：完整句子立刻切出，小数点 17.25 绝不切开，未写完的半句留待下次
        let stream1 = extractStreamableSentences(from: "第一句已经写完。第二句价格是 17.")
        assertEqual(stream1.chunks, ["第一句已经写完。"], "only completed sentence emitted, trailing 17. held back")
        let stream2 = extractStreamableSentences(from: "第二句价格是 17.25 美元。第三句还在写")
        assertEqual(stream2.chunks, ["第二句价格是 17.25 美元。"], "17.25 stays intact and emits on Chinese period")

        // 12. 去重尾巴测试：DOM 与 Markdown 仅因空行/空格导致总字数不同但结尾一致时，绝不能重复朗读最后一句
        let domStreamed = "体验馆树林设计方案如下。\n第一部分是入口动线。\n最后一句是整体预算控制在一百万元以内。"
        let mdFull = "体验馆树林设计方案如下。\n\n   第一部分是入口动线。   \n\n\n最后一句是整体预算控制在一百万元以内。"
        assertEqual(unspokenTailAfterStream(fullText: mdFull, streamedText: domStreamed), "", "same ending with extra whitespace must not repeat last sentence")
        let partialStreamed = "体验馆树林设计方案如下。第一部分是入口动线。"
        assertEqual(unspokenTailAfterStream(fullText: mdFull, streamedText: partialStreamed), "最后一句是整体预算控制在一百万元以内。", "genuinely unspoken tail is extracted accurately")

        // 13. 窗口标题优先识别活跃对话测试：即使多个对话 last_user_view_time 相同或滞后，按当前窗口标题也必须精准命中
        try! #"title:"对话A"  last_user_view_time:{seconds:5000  nanos:123000000}"#
            .write(to: annotations.appendingPathComponent("conv-a.pbtxt"), atomically: true, encoding: .utf8)
        try! #"title:"对话B"  last_user_view_time:{seconds:5000  nanos:123000000}"#
            .write(to: annotations.appendingPathComponent("conv-b.pbtxt"), atomically: true, encoding: .utf8)
        let byWinA = resolveActiveConversation(annotationsDir: annotations, preferredWindowTitle: "对话A - Outside of ...")
        assertEqual(byWinA?.conversationID, "conv-a", "window title picks conv-a on tied timestamp")
        let byWinB = resolveActiveConversation(annotationsDir: annotations, preferredWindowTitle: "对话B - Out...")
        assertEqual(byWinB?.conversationID, "conv-b", "window title picks conv-b on tied timestamp")
        let byWinAuto = resolveActiveConversation(annotationsDir: annotations, preferredWindowTitle: "后台定时任...")
        assertEqual(byWinAuto?.conversationID, "conv-auto", "truncated window title matches pbtxt even without last_user_view_time")

        // 14. 多步拼接去重测试（复现 14:06:44Z 与 14:26:33Z）：
        //     DOM 拼接了同一轮的 step1 + step2，日志分两条到达时，双向都不能重读
        let step1 = "第一阶段分析已经完成，整体架构方案没有问题，接下来进入第二阶段核查。"
        let step2 = "第二阶段也全部核实完毕，可以直接开始执行。"
        let domCombined = step1 + "\n" + step2
        assertEqual(unspokenTailAfterStream(fullText: step2, streamedText: domCombined), "", "log step2 contained in combined DOM stream must not replay")
        assertEqual(streamSkipCountFromRecentLogs(liveText: domCombined, recentLogTexts: [step1, step2]), domCombined.count, "combined DOM already spoken by log step1+step2 must skip completely")
        let partialSkip = streamSkipCountFromRecentLogs(liveText: domCombined, recentLogTexts: [step1])
        assertEqual(partialSkip > 0 && partialSkip < domCombined.count, true, "DOM with spoken step1 + new step2 must advance past step1 only")

        // 15. 切换到此前未纳入游标的旧对话时，不应自动朗读该对话的最后一条历史回复，但后续新回复仍应正常朗读
        let logOld = transcriptURL(brain: brain, conv: "conv-old")
        appendLine(#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"很久以前的问题"}"#, to: logOld)
        appendLine(#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"很久以前的最后一条回复"}"#, to: logOld)
        let oldDate = Date().addingTimeInterval(-3600)
        try! FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: logOld.path)
        let switchWatcher = TranscriptWatcher(brainDir: brain, recentLimit: 1, includeSubagents: false)
        assertEqual(switchWatcher.poll(activeConversationID: "conv-a"), [], "bootstrap only indexes top 1 recent file")
        switchWatcher.seedCursorIfMissing(for: "conv-old")
        assertEqual(switchWatcher.poll(activeConversationID: "conv-old"), [], "switching to unbootstrapped old conversation must not auto-read its last reply")
        appendLine(#"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"切过来之后的新回复"}"#, to: logOld)
        let newAfterSwitch = switchWatcher.poll(activeConversationID: "conv-old")
        assertEqual(newAfterSwitch.count, 1, "new reply after switching to old conversation is emitted")
        assertEqual(newAfterSwitch.first?.text, "切过来之后的新回复", "emitted text matches new reply")

        print("ALL TRANSCRIPT TESTS PASSED")
    }
}

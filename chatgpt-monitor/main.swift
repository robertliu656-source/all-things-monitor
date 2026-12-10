import Cocoa
import ApplicationServices
import Carbon

let appVersion = "0.1.3"
let targetBundleIDs = ["com.openai.codex", "com.openai.chat"]

func axAttr(_ element: AXUIElement, _ key: String) -> AnyObject? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &value)
    return value
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    axAttr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func axRole(_ element: AXUIElement) -> String {
    axAttr(element, kAXRoleAttribute) as? String ?? ""
}

func axLabel(_ element: AXUIElement) -> String {
    for key in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
        if let text = axAttr(element, key) as? String, !text.isEmpty {
            return text
        }
    }
    if axRole(element) == "AXHeading" {
        return axChildren(element)
            .compactMap { axAttr($0, kAXValueAttribute) as? String }
            .joined()
    }
    return ""
}

let excludedRoles = Set(["AXButton", "AXPopUpButton", "AXMenuBar", "AXStaticText", "AXTextArea", "AXImage"])
let userHeadings = Set(["你说：", "You said:"])
let assistantHeadings = Set(["ChatGPT 说：", "ChatGPT said:", "Assistant said:"])
let endHeadings = Set(["最新一条回复", "Latest reply"])
let explicitMessageCopyLabels = Set(["复制回复", "Copy response"])
let genericCopyLabels = Set(["复制", "Copy"])

func findConversation(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    let kind = axRole(element)
    guard depth < 45, !excludedRoles.contains(kind) else { return nil }
    if kind == "AXGroup", ["对话", "Conversation"].contains(axLabel(element)) {
        return element
    }
    for child in axChildren(element) {
        if let found = findConversation(child, depth: depth + 1) {
            return found
        }
    }
    return nil
}

struct ConversationScanner {
    var sections = [String]()
    var ordinal = 0
    var capturing = false
    var complete = false
    var assistantHeadingDepth: Int?

    var text: String {
        sections.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func scan(_ element: AXUIElement, depth: Int = 0) {
        guard depth < 55 else { return }
        let kind = axRole(element)
        if kind == "AXHeading" {
            let name = axLabel(element)
            if userHeadings.contains(name) || assistantHeadings.contains(name) {
                ordinal += 1
                sections.removeAll(keepingCapacity: true)
                let isAssistant = assistantHeadings.contains(name)
                capturing = isAssistant
                assistantHeadingDepth = isAssistant ? depth : nil
                complete = false
                return
            }
            if endHeadings.contains(name) {
                capturing = false
                return
            }
        }
        if kind == "AXButton", capturing {
            let label = axLabel(element)
            let isExplicitCopy = explicitMessageCopyLabels.contains(label)
            let isMessageLevelCopy = genericCopyLabels.contains(label) && depth <= (assistantHeadingDepth ?? depth) + 1
            if isExplicitCopy || isMessageLevelCopy {
                if let enabled = axAttr(element, kAXEnabledAttribute) as? Bool, !enabled {
                    return
                }
                complete = true
                capturing = false
                return
            }
        }
        if kind == "AXStaticText" {
            if capturing, let text = axAttr(element, kAXValueAttribute) as? String, !text.isEmpty {
                sections.append(text)
            }
            return
        }
        if excludedRoles.contains(kind) || kind == "AXCheckBox" || kind == "AXMenu" {
            return
        }
        for child in axChildren(element) {
            scan(child, depth: depth + 1)
        }
    }
}

enum SnapshotResult {
    case noPermission
    case appNotRunning
    case noWindow
    case noConversation
    case conversationChanged
    case ok(title: String, reply: CapturedReply)
}

func captureChatGPT() -> SnapshotResult {
    guard AXIsProcessTrusted() else { return .noPermission }
    let runningApp = targetBundleIDs.compactMap {
        NSRunningApplication.runningApplications(withBundleIdentifier: $0).first
    }.first
    guard let app = runningApp else { return .appNotRunning }

    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(axApp, 1.0)

    let window: AXUIElement
    if let focused = axAttr(axApp, kAXFocusedWindowAttribute),
       CFGetTypeID(focused) == AXUIElementGetTypeID() {
        window = focused as! AXUIElement
    } else if let first = (axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement])?.first {
        window = first
    } else {
        return .noWindow
    }

    let title = axAttr(window, kAXTitleAttribute) as? String ?? ""
    guard let conversation = findConversation(window) else {
        return .noConversation
    }

    var scanner = ConversationScanner()
    scanner.scan(conversation)

    let titleAfter = axAttr(window, kAXTitleAttribute) as? String ?? ""
    guard titleAfter == title else {
        return .conversationChanged
    }

    return .ok(
        title: title.isEmpty ? "ChatGPT" : title,
        reply: CapturedReply(text: scanner.text, ordinal: scanner.ordinal, complete: scanner.complete)
    )
}

final class ChatGPTMonitor: NSObject, NSApplicationDelegate {
    var speechEngine: HybridSpeechEngine!
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let stateItem = NSMenuItem()
    let engineItem = NSMenuItem()
    var timer: Timer?

    var tracker = ReplyTracker()
    var latestRawText = ""
    var muted = false
    var paused = false
    var currentContext = ""
    var hotkeys = [EventHotKeyRef?]()
    var slashAt: TimeInterval?
    var pendingPauseWorkItem: DispatchWorkItem?
    var lastScan = Date.distantPast
    var lastStatusWrite = Date.distantPast
    var maxSegmentChars = 220

    let supportDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/OpenClose/ChatGPT Monitor")
    let logDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/OpenClose/ChatGPT Monitor")

    func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("chatgpt_monitor.log")
        if !FileManager.default.fileExists(atPath: logFile.path) {
            try? Data().write(to: logFile)
        }
        if let handle = try? FileHandle(forWritingTo: logFile) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let configURL = supportDir.appendingPathComponent("config.txt")
        if !FileManager.default.fileExists(atPath: configURL.path) {
            let defaults = """
            tts_engine=system
            voice=system
            wpm=700
            volume=1.0
            poll_seconds=0.4
            settle_seconds=0.6
            max_chars=220
            edge_voice=zh-CN-YunxiNeural
            edge_rate=+75%
            edge_volume=+50%
            edge_timeout_seconds=5.0
            """
            try? (defaults + "\n").write(to: configURL, atomically: true, encoding: .utf8)
        }

        var settings = [String: String]()
        if let raw = try? String(contentsOf: configURL, encoding: .utf8) {
            for line in raw.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    settings[parts[0].trimmingCharacters(in: .whitespaces)] =
                        parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
        }

        tracker.settleSeconds = max(0.3, Double(settings["settle_seconds"] ?? "0.6") ?? 0.6)
        let pollSeconds = max(0.2, Double(settings["poll_seconds"] ?? "0.4") ?? 0.4)
        maxSegmentChars = max(80, Int(settings["max_chars"] ?? "220") ?? 220)

        let voiceQuery = (settings["voice"] ?? "system").trimmingCharacters(in: .whitespacesAndNewlines)
        let engineRaw = (settings["tts_engine"] ?? "system").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ttsEngine: TTSEngine = engineRaw == "edge" ? .edge : .system
        let edgeVoice = (settings["edge_voice"] ?? "zh-CN-YunxiNeural").trimmingCharacters(in: .whitespacesAndNewlines)
        let edgeRate = (settings["edge_rate"] ?? "+75%").trimmingCharacters(in: .whitespacesAndNewlines)
        let edgeVolume = (settings["edge_volume"] ?? "+50%").trimmingCharacters(in: .whitespacesAndNewlines)
        let edgeTimeout = max(1.0, Double(settings["edge_timeout_seconds"] ?? "5.0") ?? 5.0)
        let edgePython = (settings["edge_python"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let ttsConfig = EdgeTTSConfig(
            engine: ttsEngine,
            edgeVoice: edgeVoice.isEmpty ? "zh-CN-YunxiNeural" : edgeVoice,
            edgeRate: edgeRate.isEmpty ? "+75%" : edgeRate,
            edgeVolume: edgeVolume.isEmpty ? "+50%" : edgeVolume,
            edgeTimeoutSeconds: edgeTimeout,
            edgePythonPath: edgePython,
            systemVoiceQuery: voiceQuery,
            systemWPM: Float(settings["wpm"] ?? "700") ?? 700,
            volume: Float(settings["volume"] ?? "1.0") ?? 1.0,
            cacheSubdirName: "chatgpt-monitor-tts"
        )
        speechEngine = HybridSpeechEngine(config: ttsConfig) { [weak self] msg in
            self?.log(msg)
        }
        speechEngine.onStateChanged = { [weak self] in
            self?.updateEngineMenuTitle()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "ChatGPT 朗读"
        statusItem.button?.setAccessibilityLabel("ChatGPT Monitor 朗读控制")

        stateItem.title = "监听中：ChatGPT"
        stateItem.isEnabled = false
        menu.addItem(stateItem)

        engineItem.target = self
        engineItem.action = #selector(toggleEngine)
        updateEngineMenuTitle()
        menu.addItem(engineItem)
        menu.addItem(NSMenuItem.separator())

        let actions: [(String, Selector)] = [
            ("暂停／继续", #selector(togglePause)),
            ("静音／取消静音", #selector(toggleMute)),
            ("重读当前对话最新回复", #selector(replayLatest)),
            ("复制当前对话最新回复", #selector(copyLatest)),
            ("跳过当前朗读", #selector(skipCurrent)),
            ("打开使用说明", #selector(openHelp)),
            ("退出 ChatGPT Monitor", #selector(quitApp)),
        ]
        for (title, selector) in actions {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        statusItem.menu = menu

        registerHotkeys()

        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }

        timer = Timer(timeInterval: pollSeconds, repeats: true) { [weak self] _ in
            self?.scan()
        }
        RunLoop.main.add(timer!, forMode: .common)
        log("started version=\(appVersion) engine=\(ttsEngine.rawValue) edge_voice=\(ttsConfig.edgeVoice) edge_rate=\(ttsConfig.edgeRate) edge_volume=\(ttsConfig.edgeVolume) edge_timeout=\(ttsConfig.edgeTimeoutSeconds) fallback_voice=\(voiceQuery) poll=\(pollSeconds) settle=\(tracker.settleSeconds)")
        scan()
    }

    func registerHotkeys() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, ptr in
                var hotKeyID = EventHotKeyID()
                GetEventParameter(
                    event!,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                let monitor = Unmanaged<ChatGPTMonitor>.fromOpaque(ptr!).takeUnretainedValue()
                switch hotKeyID.id {
                case 1: monitor.handleSlashPress()
                case 2: monitor.toggleMute()
                case 3: monitor.copyLatest()
                default: monitor.skipCurrent()
                }
                return noErr
            },
            1,
            &spec,
            selfPtr,
            nil
        )

        // Control + Shift（二号主力双修饰键，与 Antigravity 的 Control + Command 错开）
        let modifiers = UInt32(controlKey | shiftKey)
        let bindings: [(UInt32, UInt32)] = [
            (1, UInt32(kVK_ANSI_Slash)),
            (2, UInt32(kVK_ANSI_M)),
            (3, UInt32(kVK_ANSI_C)),
            (4, UInt32(kVK_ANSI_K)),
        ]
        for (id, keyCode) in bindings {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                keyCode,
                modifiers,
                EventHotKeyID(signature: 0x43475054, id: id),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            hotkeys.append(ref)
            log("hotkey id=\(id) status=\(status)")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        stopSpeechAndClearQueue()
        muted = false
        paused = false
        scan()
        log("reopen resumed=true")
        return false
    }

    func updateEngineMenuTitle() {
        engineItem.title = speechEngine.currentEngine == .edge
            ? "语音引擎：微软云希（点击切本地）"
            : "语音引擎：本地语音（点击切云希）"
    }

    @objc func toggleEngine() {
        let next: TTSEngine = speechEngine.currentEngine == .edge ? .system : .edge
        speechEngine.setEngine(next)
        updateEngineMenuTitle()
    }

    func stopSpeechAndClearQueue() {
        speechEngine.stop()
    }

    func startSpeakingText(_ rawText: String, reason: String) {
        let spoken = sanitizeForSpeech(rawText)
        let segments: [String]
        if speechEngine.currentEngine == .edge {
            segments = splitSpeechSegments(spoken, maxChars: min(maxSegmentChars, 150), firstMaxChars: 85)
        } else {
            segments = splitSegments(spoken, maxChars: maxSegmentChars)
        }
        guard !segments.isEmpty else { return }

        let fp = digest(spoken)
        log("\(reason) id=\(fp.prefix(16)) chars=\(spoken.count) segments=\(segments.count)")
        speechEngine.play(segments: segments)
    }

    func enqueueSpeech(rawText: String, source: String) {
        latestRawText = rawText
        guard !muted else {
            log("skipped_muted source=\(source) chars=\(rawText.count)")
            return
        }
        if paused {
            paused = false
            log("auto_resumed_on_new_reply=true")
        }
        startSpeakingText(rawText, reason: "queued_reply source=\(source)")
    }

    func writeStatus(scanMs: Int) {
        let now = Date()
        guard now.timeIntervalSince(lastStatusWrite) >= 1.0 else { return }
        lastStatusWrite = now
        let payload: [String: Any] = [
            "version": appVersion,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "permission": AXIsProcessTrusted(),
            "tts_engine": speechEngine.currentEngine.rawValue,
            "paused": paused,
            "muted": muted,
            "queue": speechEngine.remainingCount,
            "speaking": speechEngine.isSpeaking,
            "context": currentContext,
            "status": stateItem.title,
            "scan_ms": scanMs,
            "updatedAt": now.timeIntervalSince1970,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: supportDir.appendingPathComponent("status.json"), options: .atomic)
        }
    }

    func refreshCurrentReplyFromUI() {
        if case .ok(let title, let reply) = captureChatGPT() {
            currentContext = title
            if !reply.text.isEmpty {
                latestRawText = reply.text
                tracker.markCurrentDelivered(title: title, reply: reply)
            }
        }
    }

    func scan() {
        let started = Date()
        defer {
            lastScan = Date()
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            writeStatus(scanMs: ms)
        }

        // 单一数据源：仅监听 ChatGPT 桌面版当前打开的对话（含云端与本地 Codex 对话）
        switch captureChatGPT() {
        case .noPermission:
            stateItem.title = muted ? "已静音" : (paused ? "已暂停" : "需要允许辅助功能权限")
            tracker.resetPending()
        case .appNotRunning:
            stateItem.title = muted ? "已静音" : (paused ? "已暂停" : "等待打开 ChatGPT")
            tracker.resetPending()
        case .noWindow, .noConversation:
            stateItem.title = muted ? "已静音" : (paused ? "已暂停" : "当前窗口没有可读对话")
            tracker.resetPending()
        case .conversationChanged:
            tracker.resetPending()
        case .ok(let title, let reply):
            if currentContext != title {
                let sameReply = !latestRawText.isEmpty &&
                    !reply.text.isEmpty &&
                    digest(sanitizeForSpeech(latestRawText)) == digest(sanitizeForSpeech(reply.text))
                currentContext = title
                if sameReply {
                    // 新对话生成后 ChatGPT 自动改标题，不打断正在进行的朗读
                    tracker.renameContext(to: title)
                    log("context_renamed_same_reply title=\(title)")
                } else {
                    stopSpeechAndClearQueue()
                    latestRawText = reply.text
                }
            } else if !reply.text.isEmpty {
                latestRawText = reply.text
            }

            stateItem.title = muted ? "已静音" : (paused ? "已暂停" : "监听中：\(title)")

            if let newReply = tracker.observe(title: title, reply: reply, now: Date()) {
                enqueueSpeech(rawText: newReply, source: "chatgpt_ui")
            }
        }
    }

    func handleSlashPress() {
        let now = ProcessInfo.processInfo.systemUptime
        if let prev = slashAt, now - prev <= 0.45 {
            pendingPauseWorkItem?.cancel()
            pendingPauseWorkItem = nil
            slashAt = nil
            replayLatest()
            log("double_slash replay=true")
        } else {
            slashAt = now
            if speechEngine.isSpeaking && !paused {
                // 正在朗读时第一下立刻静音暂停，手感最干脆；若 0.45 秒内接第二下则直接重读
                togglePause()
            } else {
                // 当前未在发声或已暂停时，延迟 0.38 秒再切换暂停，避免双击重读时第一下先播一遍
                pendingPauseWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingPauseWorkItem = nil
                    self.togglePause()
                }
                pendingPauseWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: work)
            }
        }
    }

    @objc func togglePause() {
        paused.toggle()
        if paused {
            speechEngine.pause()
        } else {
            speechEngine.resume()
        }
        log("paused=\(paused)")
    }

    @objc func toggleMute() {
        pendingPauseWorkItem?.cancel()
        pendingPauseWorkItem = nil
        muted.toggle()
        if muted {
            stopSpeechAndClearQueue()
        }
        log("muted=\(muted)")
    }

    @objc func replayLatest() {
        pendingPauseWorkItem?.cancel()
        pendingPauseWorkItem = nil
        refreshCurrentReplyFromUI()
        guard !latestRawText.isEmpty else {
            log("replay empty=true")
            return
        }
        muted = false
        paused = false
        startSpeakingText(latestRawText, reason: "replay")
    }

    @objc func copyLatest() {
        refreshCurrentReplyFromUI()
        guard !latestRawText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(latestRawText, forType: .string)
        log("copied chars=\(latestRawText.count)")
    }

    @objc func skipCurrent() {
        speechEngine.skipCurrent()
        log("skipped=true")
    }

    @objc func openHelp() {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("使用说明.txt") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func quitApp() {
        speechEngine.shutdown()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = ChatGPTMonitor()
app.delegate = delegate
app.run()

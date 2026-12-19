import Cocoa
import Carbon
import ApplicationServices

let appVersion = "0.2.7"

final class AntigravityMonitor: NSObject, NSApplicationDelegate {
    var speechEngine: HybridSpeechEngine!
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let stateItem = NSMenuItem()
    let engineItem = NSMenuItem()
    let streamItem = NSMenuItem()
    var timer: Timer?

    var watcher: TranscriptWatcher!
    let streamReader = AntigravityStreamReader()
    var streamEnabled = true
    var streamBaselineInitialized = false
    var streamWindowTitle = ""
    var streamTurnKey = ""
    var streamLastRawText = ""
    var streamSpokenChars = 0
    var streamLastGrowthAt = Date.distantPast
    var streamActive = false
    var streamTurnLocked = false
    var streamCompletedSpokenText = ""
    var streamCompletedAt = Date.distantPast
    var recentTranscriptSpoken = [(text: String, at: Date)]()

    var currentConversationID = ""
    var currentConversationTitle = ""
    var currentConversationReply = ""
    var muted = false
    var paused = false
    var hotkeys = [EventHotKeyRef?]()
    var slashAt: TimeInterval?
    var lastStatusWrite = Date.distantPast
    var maxSegmentChars = 220

    let supportDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/OpenClose/Antigravity Monitor")
    let logDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/OpenClose/Antigravity Monitor")
    let defaultBrainDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".gemini/antigravity/brain")
    let defaultAnnotationsDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".gemini/antigravity/annotations")

    func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("antigravity_monitor.log")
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
            system_volume=0.8
            poll_seconds=0.3
            recent_files=16
            max_chars=220
            include_subagents=false
            speak_progress=true
            edge_voice=zh-CN-YunxiNeural
            edge_rate=+75%
            edge_volume=+0%
            edge_timeout_seconds=3.0
            hybrid_fast_start=true
            stream_mode=true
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

        let pollSeconds = max(0.15, Double(settings["poll_seconds"] ?? "0.3") ?? 0.3)
        let recentFiles = max(1, Int(settings["recent_files"] ?? "16") ?? 16)
        maxSegmentChars = max(80, Int(settings["max_chars"] ?? "220") ?? 220)
        let includeSubagents = (settings["include_subagents"] ?? "false").lowercased() == "true"
        let speakProgress = (settings["speak_progress"] ?? "true").lowercased() != "false"
        streamEnabled = (settings["stream_mode"] ?? "true").lowercased() != "false"

        watcher = TranscriptWatcher(
            brainDir: defaultBrainDir,
            recentLimit: recentFiles,
            includeSubagents: includeSubagents,
            includeProgress: speakProgress
        )

        let voiceQuery = (settings["voice"] ?? "system").trimmingCharacters(in: .whitespacesAndNewlines)
        let engineRaw = (settings["tts_engine"] ?? "system").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ttsEngine: TTSEngine = engineRaw == "edge" ? .edge : .system
        let edgeVoice = (settings["edge_voice"] ?? "zh-CN-YunxiNeural").trimmingCharacters(in: .whitespacesAndNewlines)
        let edgeRate = (settings["edge_rate"] ?? "+75%").trimmingCharacters(in: .whitespacesAndNewlines)
        let edgeVolume = (settings["edge_volume"] ?? "+0%").trimmingCharacters(in: .whitespacesAndNewlines)
        let edgeTimeout = max(1.0, Double(settings["edge_timeout_seconds"] ?? "3.0") ?? 3.0)
        let edgePython = (settings["edge_python"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let baseVolume = Float(settings["volume"] ?? "1.0") ?? 1.0
        let systemVolume = Float(settings["system_volume"] ?? "") ?? (baseVolume * 0.8)
        let hybridFastStart = (settings["hybrid_fast_start"] ?? "true").lowercased() != "false"

        let ttsConfig = EdgeTTSConfig(
            engine: ttsEngine,
            edgeVoice: edgeVoice.isEmpty ? "zh-CN-YunxiNeural" : edgeVoice,
            edgeRate: edgeRate.isEmpty ? "+75%" : edgeRate,
            edgeVolume: edgeVolume.isEmpty ? "+0%" : edgeVolume,
            edgeTimeoutSeconds: edgeTimeout,
            edgePythonPath: edgePython,
            systemVoiceQuery: voiceQuery,
            systemWPM: Float(settings["wpm"] ?? "700") ?? 700,
            volume: baseVolume,
            systemVolume: systemVolume,
            hybridFastStart: hybridFastStart
        )
        speechEngine = HybridSpeechEngine(config: ttsConfig) { [weak self] msg in
            self?.log(msg)
        }
        speechEngine.onStateChanged = { [weak self] in
            self?.updateStateTitle()
        }

        if streamEnabled && !streamReader.isTrusted {
            let promptMarker = supportDir.appendingPathComponent("ax_prompted_v2")
            if !FileManager.default.fileExists(atPath: promptMarker.path) {
                try? Data("1".utf8).write(to: promptMarker)
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                AXIsProcessTrustedWithOptions(opts)
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "AGY 朗读"
        statusItem.button?.setAccessibilityLabel("Antigravity Monitor 朗读控制")

        stateItem.title = "监听中：等待当前对话"
        stateItem.isEnabled = false
        menu.addItem(stateItem)

        engineItem.target = self
        engineItem.action = #selector(toggleEngine)
        menu.addItem(engineItem)

        streamItem.target = self
        streamItem.action = #selector(handleStreamMenuClick)
        menu.addItem(streamItem)
        menu.addItem(NSMenuItem.separator())

        let actions: [(String, Selector)] = [
            ("暂停／继续", #selector(togglePause)),
            ("静音／取消静音", #selector(toggleMute)),
            ("重读当前对话最新回复", #selector(replayLatest)),
            ("复制当前对话最新回复", #selector(copyLatest)),
            ("跳过当前朗读", #selector(skipCurrent)),
            ("打开使用说明", #selector(openHelp)),
            ("退出 Antigravity Monitor", #selector(quitApp)),
        ]
        for (title, selector) in actions {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        statusItem.menu = menu

        registerHotkeys()

        timer = Timer(timeInterval: pollSeconds, repeats: true) { [weak self] _ in
            self?.scan()
        }
        RunLoop.main.add(timer!, forMode: .common)
        log("started version=\(appVersion) engine=\(ttsEngine.rawValue) edge_voice=\(ttsConfig.edgeVoice) edge_rate=\(ttsConfig.edgeRate) edge_volume=\(ttsConfig.edgeVolume) edge_timeout=\(ttsConfig.edgeTimeoutSeconds) hybrid_fast_start=\(hybridFastStart) fallback_voice=\(voiceQuery) system_volume=\(systemVolume) poll=\(pollSeconds) recent=\(recentFiles)")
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
                let monitor = Unmanaged<AntigravityMonitor>.fromOpaque(ptr!).takeUnretainedValue()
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

        // Control + Command（主力双修饰键）
        let modifiers = UInt32(controlKey | cmdKey)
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
                EventHotKeyID(signature: 0x4147594D, id: id),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            hotkeys.append(ref)
            log("hotkey id=\(id) status=\(status)")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        speechEngine.stop()
        muted = false
        paused = false
        scan()
        log("reopen resumed=true")
        return false
    }

    func refreshActiveConversation(extraActivity: [String: TimeInterval]? = nil, preferredWindowTitle: String? = nil) {
        let activity = extraActivity ?? watcher?.lastInteractiveInputAt ?? [:]
        let winTitle = preferredWindowTitle ?? (streamReader.isTrusted ? streamReader.focusedWindowTitle() : nil)
        guard let active = resolveActiveConversation(
            annotationsDir: defaultAnnotationsDir,
            extraActivity: activity,
            preferredWindowTitle: winTitle
        ) else {
            return
        }
        if active.conversationID != currentConversationID {
            let switchedFromEmpty = currentConversationID.isEmpty
            currentConversationID = active.conversationID
            currentConversationTitle = active.title
            watcher.seedCursorIfMissing(for: active.conversationID)
            if !switchedFromEmpty {
                speechEngine.stop()
                paused = false
                streamCompletedSpokenText = ""
                recentTranscriptSpoken.removeAll()
            }
            currentConversationReply = watcher.latestReplyForConversation(active.conversationID)?.text ?? ""
            log("active_changed conv=\(active.conversationID.prefix(8)) title=\(active.title.prefix(24)) has_reply=\(!currentConversationReply.isEmpty)")
        } else if active.title != currentConversationTitle {
            currentConversationTitle = active.title
        }
    }

    func updateStateTitle() {
        engineItem.title = speechEngine.currentEngine == .edge
            ? "语音引擎：微软云希（点击切本地）"
            : "语音引擎：本地语音（点击切云希）"
        if !streamEnabled {
            streamItem.title = "流式追读：已关闭（点击开启）"
        } else if streamReader.isTrusted {
            streamItem.title = "流式追读：已开启（出一句读一句）"
        } else {
            streamItem.title = "流式追读：点击开启辅助功能权限"
        }
        if muted {
            stateItem.title = "已静音"
        } else if paused {
            stateItem.title = "已暂停"
        } else if !FileManager.default.fileExists(atPath: defaultBrainDir.path) {
            stateItem.title = "等待 Antigravity 日志目录"
        } else if speechEngine.isSpeaking {
            stateItem.title = currentConversationTitle.isEmpty ? "正在朗读当前对话" : "朗读中：\(currentConversationTitle)"
        } else {
            stateItem.title = currentConversationTitle.isEmpty ? "监听中：当前对话" : "监听中：\(currentConversationTitle)"
        }
    }

    func writeStatus(scanMs: Int) {
        let now = Date()
        guard now.timeIntervalSince(lastStatusWrite) >= 1.0 else { return }
        lastStatusWrite = now
        let payload: [String: Any] = [
            "version": appVersion,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "brain_dir_exists": FileManager.default.fileExists(atPath: defaultBrainDir.path),
            "active_conversation": currentConversationID,
            "active_title": currentConversationTitle,
            "tts_engine": speechEngine.currentEngine.rawValue,
            "stream_enabled": streamEnabled,
            "stream_permission": streamReader.isTrusted,
            "paused": paused,
            "muted": muted,
            "queue": speechEngine.remainingCount,
            "speaking": speechEngine.isSpeaking,
            "status": stateItem.title,
            "scan_ms": scanMs,
            "updatedAt": now.timeIntervalSince1970,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: supportDir.appendingPathComponent("status.json"), options: .atomic)
        }
    }

    private func pollLiveStream() {
        guard streamEnabled, streamReader.isTrusted else { return }
        guard let snap = streamReader.captureSnapshot() else { return }

        let turnKey = "\(snap.windowTitle)#\(snap.youSaidCount)#\(snap.agentSaidCount)"
        let sanitized = sanitizeForSpeech(snap.agentText)

        if !streamBaselineInitialized {
            streamBaselineInitialized = true
            streamWindowTitle = snap.windowTitle
            streamTurnKey = turnKey
            streamLastRawText = snap.agentText
            streamSpokenChars = sanitized.count
            streamActive = false
            streamTurnLocked = true
            log("stream_baseline title=\(snap.windowTitle.prefix(24)) chars=\(sanitized.count)")
            return
        }

        if snap.windowTitle != streamWindowTitle {
            streamWindowTitle = snap.windowTitle
            streamTurnKey = turnKey
            streamLastRawText = snap.agentText
            streamSpokenChars = sanitized.count
            streamActive = false
            streamTurnLocked = true
            return
        }

        if !snap.isAfterLastUser {
            streamTurnKey = turnKey
            streamLastRawText = ""
            streamSpokenChars = 0
            streamActive = false
            streamTurnLocked = false
            return
        }

        if turnKey != streamTurnKey {
            streamTurnKey = turnKey
            streamLastRawText = ""
            streamSpokenChars = 0
            streamActive = false
            streamTurnLocked = false
            streamLastGrowthAt = Date()
        }

        if streamTurnLocked {
            return
        }

        // 如果日志通道刚才已经抢先播报了同一条或多步回复，跳过已读部分（全部已读则直接锁定当前轮次）
        let now = Date()
        recentTranscriptSpoken.removeAll { now.timeIntervalSince($0.at) > 120.0 }
        if !recentTranscriptSpoken.isEmpty {
            let skipChars = streamSkipCountFromRecentLogs(
                liveText: sanitized,
                recentLogTexts: recentTranscriptSpoken.map { $0.text }
            )
            if skipChars > streamSpokenChars {
                streamSpokenChars = skipChars
                streamCompletedSpokenText = String(sanitized.prefix(skipChars))
                streamCompletedAt = now
                if skipChars >= sanitized.count {
                    streamActive = true
                    streamTurnLocked = true
                    log("stream_skip_already_spoken_by_log chars=\(sanitized.count)")
                    return
                } else {
                    log("stream_advanced_past_log skipped=\(skipChars)/\(sanitized.count)")
                }
            }
        }

        if snap.agentText != streamLastRawText {
            streamLastRawText = snap.agentText
            streamLastGrowthAt = Date()
        }

        if sanitized.count < streamSpokenChars {
            streamSpokenChars = sanitized.count
            return
        }

        guard sanitized.count > streamSpokenChars else { return }

        let startIdx = sanitized.index(sanitized.startIndex, offsetBy: streamSpokenChars)
        let unspoken = String(sanitized[startIdx...])
        let (chunks, consumed) = extractStreamableSentences(from: unspoken, clauseFlushThreshold: 60)

        if !chunks.isEmpty {
            if !muted {
                if paused {
                    paused = false
                    log("auto_resumed_on_stream=true")
                }
                if !streamActive {
                    speechEngine.play(segments: chunks)
                    streamActive = true
                } else {
                    speechEngine.enqueue(segments: chunks)
                }
            }
            streamSpokenChars += consumed
            streamCompletedSpokenText = String(sanitized.prefix(streamSpokenChars))
            streamCompletedAt = Date()
            currentConversationReply = snap.agentText
            log("stream_enqueued chunks=\(chunks.count) spoken=\(streamSpokenChars)/\(sanitized.count)")
            return
        }

        let idleSeconds = Date().timeIntervalSince(streamLastGrowthAt)
        if idleSeconds >= 0.9 {
            let tail = unspoken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty && tcHasSpeakableContent(tail) {
                if !muted {
                    if paused {
                        paused = false
                    }
                    if !streamActive {
                        speechEngine.play(segments: [tail])
                        streamActive = true
                    } else {
                        speechEngine.enqueue(segments: [tail])
                    }
                }
                streamSpokenChars = sanitized.count
                streamCompletedSpokenText = sanitized
                streamCompletedAt = Date()
                currentConversationReply = snap.agentText
                log("stream_flushed_tail chars=\(tail.count) total=\(sanitized.count)")
            } else {
                streamSpokenChars = sanitized.count
            }
        }
    }

    private func normalizedForDedup(_ s: String) -> String {
        s.filter { !$0.isWhitespace && !$0.isNewline }
    }

    func scan() {
        let started = Date()
        defer {
            updateStateTitle()
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            writeStatus(scanMs: ms)
        }

        pollLiveStream()

        refreshActiveConversation()
        let activeID = currentConversationID.isEmpty ? nil : currentConversationID
        let newReplies = watcher.poll(activeConversationID: activeID) { [weak self] inputActivity in
            guard let self else { return activeID }
            self.refreshActiveConversation(extraActivity: inputActivity)
            return self.currentConversationID.isEmpty ? nil : self.currentConversationID
        }

        guard let latest = newReplies.last else { return }
        if let latestFormal = newReplies.last(where: { !$0.isProgress }) {
            currentConversationReply = latestFormal.text
        }

        guard !muted else {
            log("skipped_muted conv=\(latest.conversationID.prefix(8)) step=\(latest.stepIndex) progress=\(latest.isProgress) chars=\(latest.text.count)")
            return
        }

        if latest.isProgress && streamActive && Date().timeIntervalSince(streamLastGrowthAt) < 3.0 {
            log("skipped_progress_during_stream")
            return
        }

        let spoken = sanitizeForSpeech(latest.text)
        if !latest.isProgress && !streamCompletedSpokenText.isEmpty && Date().timeIntervalSince(streamCompletedAt) < 120.0 {
            if let tailText = unspokenTailAfterStream(fullText: spoken, streamedText: streamCompletedSpokenText) {
                if tailText.isEmpty {
                    log("dedup_stream_done conv=\(latest.conversationID.prefix(8)) chars=\(spoken.count)")
                } else if tcHasSpeakableContent(tailText) {
                    let tailSegs = splitSegments(tailText, maxChars: max(maxSegmentChars, 240), firstMaxChars: 95)
                    if !tailSegs.isEmpty {
                        speechEngine.enqueue(segments: tailSegs)
                        log("dedup_stream_tail conv=\(latest.conversationID.prefix(8)) tail_chars=\(tailText.count)")
                    }
                }
                if spoken.count >= streamCompletedSpokenText.count {
                    streamCompletedSpokenText = spoken
                }
                streamCompletedAt = Date()
                streamTurnLocked = true
                recentTranscriptSpoken.append((text: spoken, at: Date()))
                if recentTranscriptSpoken.count > 10 {
                    recentTranscriptSpoken.removeFirst(recentTranscriptSpoken.count - 10)
                }
                return
            }
        }

        let segMax = speechEngine.currentEngine == .edge ? max(maxSegmentChars, 240) : maxSegmentChars
        let firstMax: Int? = speechEngine.currentEngine == .edge ? 95 : nil
        let segments = splitSegments(spoken, maxChars: segMax, firstMaxChars: firstMax)
        guard !segments.isEmpty else { return }

        if paused {
            paused = false
            log("auto_resumed_on_new_reply=true")
        }
        if !latest.isProgress {
            recentTranscriptSpoken.append((text: spoken, at: Date()))
            if recentTranscriptSpoken.count > 10 {
                recentTranscriptSpoken.removeFirst(recentTranscriptSpoken.count - 10)
            }
        }
        log("queued_reply conv=\(latest.conversationID.prefix(8)) step=\(latest.stepIndex) progress=\(latest.isProgress) chars=\(spoken.count) segments=\(segments.count)")
        speechEngine.play(segments: segments)
    }

    @objc func handleStreamMenuClick() {
        if !streamEnabled {
            streamEnabled = true
            streamBaselineInitialized = false
            updateStateTitle()
            return
        }
        if !streamReader.isTrusted {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        } else {
            streamEnabled = false
            streamActive = false
            updateStateTitle()
        }
    }

    @objc func toggleEngine() {
        let next: TTSEngine = speechEngine.currentEngine == .edge ? .system : .edge
        speechEngine.setEngine(next)
        updateStateTitle()
    }

    func handleSlashPress() {
        let now = ProcessInfo.processInfo.systemUptime
        if let prev = slashAt, now - prev <= 0.45 {
            slashAt = nil
            replayLatest()
            log("double_slash replay=true")
        } else {
            slashAt = now
            togglePause()
        }
    }

    @objc func togglePause() {
        paused.toggle()
        if paused {
            speechEngine.pause()
        } else {
            speechEngine.resume()
        }
        updateStateTitle()
        log("paused=\(paused)")
    }

    @objc func toggleMute() {
        muted.toggle()
        if muted {
            speechEngine.stop()
        }
        updateStateTitle()
        log("muted=\(muted)")
    }

    private func resolveCurrentReplyText() -> (text: String, source: String) {
        let winTitle = streamReader.isTrusted ? streamReader.focusedWindowTitle() : nil
        refreshActiveConversation(preferredWindowTitle: winTitle)

        let windowMatchedCurrent = winTitle.map {
            windowTitleMatchScore(windowTitle: $0, conversationTitle: currentConversationTitle) > 0
        } ?? false

        if !currentConversationID.isEmpty,
           let fresh = watcher.latestReplyForConversation(currentConversationID)?.text,
           !fresh.isEmpty {
            currentConversationReply = fresh
        }

        // 如果当前窗口标题明确指向某个已识别对话，优先返回该对话的正式回复；
        // 如果窗口标题未匹配到任何已存档对话（例如新建未命名对话），则优先读取当前屏幕上的最新回复，避免错播其他对话。
        if !windowMatchedCurrent, streamReader.isTrusted,
           let snap = streamReader.captureSnapshot(),
           snap.isAfterLastUser, !snap.agentText.isEmpty {
            return (snap.agentText, "screen")
        }

        if !currentConversationReply.isEmpty {
            return (currentConversationReply, "transcript")
        }

        if streamReader.isTrusted,
           let snap = streamReader.captureSnapshot(),
           !snap.agentText.isEmpty {
            return (snap.agentText, "screen_fallback")
        }

        return ("", "none")
    }

    @objc func replayLatest() {
        let (replyText, source) = resolveCurrentReplyText()
        guard !replyText.isEmpty else { return }
        muted = false
        paused = false
        let spoken = sanitizeForSpeech(replyText)
        let segMax = speechEngine.currentEngine == .edge ? max(maxSegmentChars, 240) : maxSegmentChars
        let firstMax: Int? = speechEngine.currentEngine == .edge ? 95 : nil
        let segments = splitSegments(spoken, maxChars: segMax, firstMaxChars: firstMax)
        guard !segments.isEmpty else { return }
        log("replay conv=\(currentConversationID.prefix(8)) source=\(source) chars=\(spoken.count)")
        speechEngine.play(segments: segments)
    }

    @objc func copyLatest() {
        let (replyText, source) = resolveCurrentReplyText()
        guard !replyText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(replyText, forType: .string)
        log("copied conv=\(currentConversationID.prefix(8)) source=\(source) chars=\(replyText.count)")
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
let delegate = AntigravityMonitor()
app.delegate = delegate
app.run()

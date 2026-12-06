import Cocoa
import Carbon

let appVersion = "0.1.3"

final class AntigravityMonitor: NSObject, NSApplicationDelegate, NSSpeechSynthesizerDelegate {
    let synth = NSSpeechSynthesizer()
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let stateItem = NSMenuItem()
    var timer: Timer?

    var watcher: TranscriptWatcher!
    var queue = [String]()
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
            voice=system
            wpm=260
            volume=1.0
            poll_seconds=0.3
            recent_files=16
            max_chars=220
            include_subagents=false
            speak_progress=true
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

        watcher = TranscriptWatcher(
            brainDir: defaultBrainDir,
            recentLimit: recentFiles,
            includeSubagents: includeSubagents,
            includeProgress: speakProgress
        )

        let voiceQuery = (settings["voice"] ?? "system").trimmingCharacters(in: .whitespacesAndNewlines)
        if !voiceQuery.isEmpty && voiceQuery.lowercased() != "system" {
            let matchedVoice = NSSpeechSynthesizer.availableVoices.first {
                (NSSpeechSynthesizer.attributes(forVoice: $0)[.name] as? String ?? "")
                    .localizedCaseInsensitiveContains(voiceQuery)
            }
            if let voice = matchedVoice {
                synth.setVoice(voice)
            }
        }
        synth.rate = Float(settings["wpm"] ?? "260") ?? 260
        synth.volume = Float(settings["volume"] ?? "1.0") ?? 1.0
        synth.delegate = self

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "AGY 朗读"
        statusItem.button?.setAccessibilityLabel("Antigravity Monitor 朗读控制")

        stateItem.title = "监听中：等待当前对话"
        stateItem.isEnabled = false
        menu.addItem(stateItem)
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
        log("started version=\(appVersion) voice=\(voiceQuery) poll=\(pollSeconds) recent=\(recentFiles)")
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
        queue.removeAll()
        synth.stopSpeaking()
        muted = false
        paused = false
        scan()
        log("reopen resumed=true")
        return false
    }

    func refreshActiveConversation() {
        guard let active = resolveActiveConversation(annotationsDir: defaultAnnotationsDir) else {
            return
        }
        if active.conversationID != currentConversationID {
            let switchedFromEmpty = currentConversationID.isEmpty
            currentConversationID = active.conversationID
            currentConversationTitle = active.title
            if !switchedFromEmpty {
                queue.removeAll()
                synth.stopSpeaking()
                paused = false
            }
            currentConversationReply = watcher.latestReplyForConversation(active.conversationID)?.text ?? ""
            log("active_changed conv=\(active.conversationID.prefix(8)) has_reply=\(!currentConversationReply.isEmpty)")
        } else if active.title != currentConversationTitle {
            currentConversationTitle = active.title
        }
    }

    func updateStateTitle() {
        if muted {
            stateItem.title = "已静音"
        } else if paused {
            stateItem.title = "已暂停"
        } else if !FileManager.default.fileExists(atPath: defaultBrainDir.path) {
            stateItem.title = "等待 Antigravity 日志目录"
        } else if synth.isSpeaking {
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
            "paused": paused,
            "muted": muted,
            "queue": queue.count,
            "speaking": synth.isSpeaking,
            "status": stateItem.title,
            "scan_ms": scanMs,
            "updatedAt": now.timeIntervalSince1970,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: supportDir.appendingPathComponent("status.json"), options: .atomic)
        }
    }

    func scan() {
        let started = Date()
        defer {
            updateStateTitle()
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            writeStatus(scanMs: ms)
        }

        refreshActiveConversation()
        let activeID = currentConversationID.isEmpty ? nil : currentConversationID
        let newReplies = watcher.poll(activeConversationID: activeID)

        guard let latest = newReplies.last else { return }
        if let latestFormal = newReplies.last(where: { !$0.isProgress }) {
            currentConversationReply = latestFormal.text
        }

        guard !muted else {
            log("skipped_muted conv=\(latest.conversationID.prefix(8)) step=\(latest.stepIndex) progress=\(latest.isProgress) chars=\(latest.text.count)")
            return
        }

        let spoken = sanitizeForSpeech(latest.text)
        let segments = splitSegments(spoken, maxChars: maxSegmentChars)
        guard !segments.isEmpty else { return }

        if paused {
            paused = false
            log("auto_resumed_on_new_reply=true")
        }
        queue.removeAll()
        synth.stopSpeaking()
        queue.append(contentsOf: segments)
        log("queued_reply conv=\(latest.conversationID.prefix(8)) step=\(latest.stepIndex) progress=\(latest.isProgress) chars=\(spoken.count) segments=\(segments.count)")
        DispatchQueue.main.async { self.playNext() }
    }

    func playNext() {
        guard !muted, !paused, !synth.isSpeaking, !queue.isEmpty else { return }
        let nextText = queue.removeFirst()
        let accepted = synth.startSpeaking(nextText)
        log("speech_start accepted=\(accepted) chars=\(nextText.count)")
        updateStateTitle()
    }

    func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedSpeaking: Bool) {
        log("speech_finish complete=\(finishedSpeaking)")
        DispatchQueue.main.async {
            self.playNext()
            self.updateStateTitle()
        }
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
            synth.pauseSpeaking(at: .immediateBoundary)
        } else {
            synth.continueSpeaking()
            playNext()
        }
        updateStateTitle()
        log("paused=\(paused)")
    }

    @objc func toggleMute() {
        muted.toggle()
        if muted {
            queue.removeAll()
            synth.stopSpeaking()
        }
        updateStateTitle()
        log("muted=\(muted)")
    }

    @objc func replayLatest() {
        refreshActiveConversation()
        if !currentConversationID.isEmpty,
           let fresh = watcher.latestReplyForConversation(currentConversationID)?.text,
           !fresh.isEmpty {
            currentConversationReply = fresh
        }
        guard !currentConversationReply.isEmpty else { return }
        muted = false
        paused = false
        queue.removeAll()
        synth.stopSpeaking()
        let spoken = sanitizeForSpeech(currentConversationReply)
        queue.append(contentsOf: splitSegments(spoken, maxChars: maxSegmentChars))
        log("replay conv=\(currentConversationID.prefix(8)) chars=\(spoken.count)")
        DispatchQueue.main.async { self.playNext() }
    }

    @objc func copyLatest() {
        refreshActiveConversation()
        if !currentConversationID.isEmpty,
           let fresh = watcher.latestReplyForConversation(currentConversationID)?.text,
           !fresh.isEmpty {
            currentConversationReply = fresh
        }
        guard !currentConversationReply.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(currentConversationReply, forType: .string)
        log("copied conv=\(currentConversationID.prefix(8)) chars=\(currentConversationReply.count)")
    }

    @objc func skipCurrent() {
        synth.stopSpeaking()
        DispatchQueue.main.async { self.playNext() }
        log("skipped=true")
    }

    @objc func openHelp() {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("使用说明.txt") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func quitApp() {
        synth.stopSpeaking()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AntigravityMonitor()
app.delegate = delegate
app.run()

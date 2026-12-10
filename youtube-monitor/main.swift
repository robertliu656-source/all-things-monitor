import Cocoa
import ApplicationServices
import Carbon

let appVersion = "0.1.3"
let youtubePWABundleID = "com.google.Chrome.app.agimnkijcaahngcdmfeangaknmldooml"
let chromeBundleID = "com.google.Chrome"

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

func axStr(_ element: AXUIElement, _ key: String) -> String {
    axAttr(element, key) as? String ?? ""
}

func axClasses(_ element: AXUIElement) -> [String] {
    axAttr(element, "AXDOMClassList") as? [String] ?? []
}

let skipSearchRoles = Set(["AXButton", "AXPopUpButton", "AXMenuBar", "AXStaticText", "AXTextArea", "AXImage", "AXCheckBox", "AXMenu", "AXScrollBar"])

func collectStaticTexts(_ element: AXUIElement, depth: Int = 0) -> [String] {
    guard depth < 12 else { return [] }
    if axRole(element) == "AXStaticText" {
        let val = axStr(element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        return val.isEmpty ? [] : [val]
    }
    var out = [String]()
    for child in axChildren(element) {
        out.append(contentsOf: collectStaticTexts(child, depth: depth + 1))
    }
    return out
}

func findCaptionContainer(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    guard depth < 32 else { return nil }
    let domId = axStr(element, "AXDOMIdentifier")
    if domId == "ytp-caption-window-container" {
        return element
    }
    let classes = axClasses(element)
    if classes.contains("ytp-caption-window-container") {
        return element
    }
    let role = axRole(element)
    if skipSearchRoles.contains(role) {
        return nil
    }
    for child in axChildren(element) {
        if let found = findCaptionContainer(child, depth: depth + 1) {
            return found
        }
    }
    return nil
}

enum CaptionCaptureResult {
    case noPermission
    case appNotRunning
    case noPlayer
    case ok(appName: String, text: String)
}

final class YouTubeAXReader {
    private var cachedContainer: AXUIElement?
    private var cachedPID: pid_t = 0
    private var cachedAppName: String = ""
    private var lastFullSearch = Date.distantPast
    private var enhancedPIDs = Set<pid_t>()

    private func candidateApps() -> [NSRunningApplication] {
        var apps = [NSRunningApplication]()
        let front = NSWorkspace.shared.frontmostApplication

        let allRunning = NSWorkspace.shared.runningApplications
        let ytPWAs = allRunning.filter { app in
            let bid = app.bundleIdentifier ?? ""
            let name = app.localizedName ?? ""
            return bid == youtubePWABundleID || (bid.hasPrefix("com.google.Chrome.app.") && name.localizedCaseInsensitiveContains("youtube"))
        }
        let chromes = NSRunningApplication.runningApplications(withBundleIdentifier: chromeBundleID)

        if let front {
            if ytPWAs.contains(where: { $0.processIdentifier == front.processIdentifier }) {
                apps.append(front)
            } else if chromes.contains(where: { $0.processIdentifier == front.processIdentifier }) {
                apps.append(front)
            }
        }
        for app in ytPWAs where !apps.contains(where: { $0.processIdentifier == app.processIdentifier }) {
            apps.append(app)
        }
        for app in chromes where !apps.contains(where: { $0.processIdentifier == app.processIdentifier }) {
            apps.append(app)
        }
        return apps
    }

    private func ensureEnhanced(_ axApp: AXUIElement, pid: pid_t) {
        if !enhancedPIDs.contains(pid) {
            AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            enhancedPIDs.insert(pid)
        }
    }

    private func readFromCachedContainer() -> String? {
        guard let container = cachedContainer else { return nil }
        let domId = axStr(container, "AXDOMIdentifier")
        let classes = axClasses(container)
        guard domId == "ytp-caption-window-container" || classes.contains("ytp-caption-window-container") else {
            cachedContainer = nil
            return nil
        }
        let texts = collectStaticTexts(container)
        return texts.joined(separator: "\n")
    }

    func capture(forceSearch: Bool = false) -> CaptionCaptureResult {
        guard AXIsProcessTrusted() else { return .noPermission }

        let apps = candidateApps()
        guard !apps.isEmpty else {
            cachedContainer = nil
            return .appNotRunning
        }

        // 如果前台切换到了另一个候选应用（例如从 YouTube PWA 切到 Chrome 里的 YouTube），优先重搜
        if let front = NSWorkspace.shared.frontmostApplication,
           apps.contains(where: { $0.processIdentifier == front.processIdentifier }),
           cachedPID != 0,
           cachedPID != front.processIdentifier {
            cachedContainer = nil
        }

        // 1. 优先复用缓存的字幕容器（毫秒级读取，不遍历整棵树）
        if !forceSearch, let text = readFromCachedContainer() {
            return .ok(appName: cachedAppName, text: text)
        }
        if forceSearch, let text = readFromCachedContainer(), !text.isEmpty {
            return .ok(appName: cachedAppName, text: text)
        }

        // 2. 限流全树搜索，避免后台空转占用 CPU；热键触发时 forceSearch = true 立刻搜索
        let now = Date()
        if !forceSearch, now.timeIntervalSince(lastFullSearch) < 1.5 {
            return .noPlayer
        }
        lastFullSearch = now

        for app in apps {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 1.0)
            ensureEnhanced(axApp, pid: app.processIdentifier)

            var windows = [AXUIElement]()
            if let focused = axAttr(axApp, kAXFocusedWindowAttribute),
               CFGetTypeID(focused) == AXUIElementGetTypeID() {
                windows.append(focused as! AXUIElement)
            }
            if let allWins = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] {
                for w in allWins {
                    if !windows.contains(where: { CFEqual($0, w) }) {
                        windows.append(w)
                    }
                }
            }

            for win in windows {
                if let container = findCaptionContainer(win) {
                    cachedContainer = container
                    cachedPID = app.processIdentifier
                    cachedAppName = app.localizedName ?? "YouTube"
                    let texts = collectStaticTexts(container)
                    return .ok(appName: cachedAppName, text: texts.joined(separator: "\n"))
                }
            }
        }

        cachedContainer = nil
        return .noPlayer
    }
}

final class YouTubeMonitor: NSObject, NSApplicationDelegate {
    var speechEngine: HybridSpeechEngine!
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let stateItem = NSMenuItem()
    let engineItem = NSMenuItem()
    let liveModeItem = NSMenuItem()
    var timer: Timer?

    let reader = YouTubeAXReader()
    var tracker = CaptionTracker()
    var liveFollowEnabled = false
    var liveQueue = [String]()
    var speechGeneration = 0
    var hotkeys = [EventHotKeyRef?]()
    var periodAt: TimeInterval?
    var pendingSingleReadWork: DispatchWorkItem?
    var lastStatusWrite = Date.distantPast
    var currentAppName = ""

    let supportDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/OpenClose/YouTube Monitor")
    let logDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/OpenClose/YouTube Monitor")

    func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("youtube_monitor.log")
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
            poll_seconds=0.25
            settle_seconds=0.35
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

        tracker.settleSeconds = max(0.15, Double(settings["settle_seconds"] ?? "0.35") ?? 0.35)
        let pollSeconds = max(0.15, Double(settings["poll_seconds"] ?? "0.25") ?? 0.25)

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
            cacheSubdirName: "youtube-monitor-tts"
        )
        speechEngine = HybridSpeechEngine(config: ttsConfig) { [weak self] msg in
            self?.log(msg)
        }
        speechEngine.onStateChanged = { [weak self] in
            self?.updateEngineMenuTitle()
        }
        speechEngine.onAllFinished = { [weak self] in
            guard let self else { return }
            let gen = self.speechGeneration
            DispatchQueue.main.async {
                self.playNextLive(expectedGeneration: gen)
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "YT 字幕"
        statusItem.button?.setAccessibilityLabel("YouTube Monitor 字幕朗读控制")

        stateItem.title = "待命：等待 YouTube 字幕"
        stateItem.isEnabled = false
        menu.addItem(stateItem)

        engineItem.target = self
        engineItem.action = #selector(toggleEngine)
        updateEngineMenuTitle()
        menu.addItem(engineItem)
        menu.addItem(NSMenuItem.separator())

        let readNowItem = NSMenuItem(title: "朗读当前字幕（Control+Command+.）", action: #selector(readCurrentCaption), keyEquivalent: "")
        readNowItem.target = self
        menu.addItem(readNowItem)

        let readContextItem = NSMenuItem(title: "连读最近两句字幕（双击 .）", action: #selector(readRecentContext), keyEquivalent: "")
        readContextItem.target = self
        menu.addItem(readContextItem)

        liveModeItem.title = "开启实时跟读模式（Control+Command+,）"
        liveModeItem.action = #selector(toggleLiveFollow)
        liveModeItem.target = self
        menu.addItem(liveModeItem)

        let copyItem = NSMenuItem(title: "复制当前字幕（Control+Command+;）", action: #selector(copyCurrentCaption), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let stopItem = NSMenuItem(title: "停止当前朗读（Control+Command+'）", action: #selector(stopSpeech), keyEquivalent: "")
        stopItem.target = self
        menu.addItem(stopItem)

        menu.addItem(NSMenuItem.separator())

        let helpItem = NSMenuItem(title: "打开使用说明", action: #selector(openHelp), keyEquivalent: "")
        helpItem.target = self
        menu.addItem(helpItem)

        let quitItem = NSMenuItem(title: "退出 YouTube Monitor", action: #selector(quitApp), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu

        registerHotkeys()

        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }

        timer = Timer(timeInterval: pollSeconds, repeats: true) { [weak self] _ in
            self?.scan(forceSearch: false)
        }
        RunLoop.main.add(timer!, forMode: .common)
        log("started version=\(appVersion) engine=\(ttsEngine.rawValue) edge_voice=\(ttsConfig.edgeVoice) edge_rate=\(ttsConfig.edgeRate) edge_volume=\(ttsConfig.edgeVolume) edge_timeout=\(ttsConfig.edgeTimeoutSeconds) fallback_voice=\(voiceQuery) poll=\(pollSeconds) settle=\(tracker.settleSeconds)")
        scan(forceSearch: true)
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
                let monitor = Unmanaged<YouTubeMonitor>.fromOpaque(ptr!).takeUnretainedValue()
                switch hotKeyID.id {
                case 1: monitor.handlePeriodPress()
                case 2: monitor.toggleLiveFollow()
                case 3: monitor.copyCurrentCaption()
                default: monitor.stopSpeech()
                }
                return noErr
            },
            1,
            &spec,
            selfPtr,
            nil
        )

        // Control + Command + . / , / ; / '（紧邻 ChatGPT Monitor 的 /，零冲突、避开 VoiceOver）
        let modifiers = UInt32(controlKey | cmdKey)
        let bindings: [(UInt32, UInt32)] = [
            (1, UInt32(kVK_ANSI_Period)),
            (2, UInt32(kVK_ANSI_Comma)),
            (3, UInt32(kVK_ANSI_Semicolon)),
            (4, UInt32(kVK_ANSI_Quote)),
        ]
        for (id, keyCode) in bindings {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                keyCode,
                modifiers,
                EventHotKeyID(signature: 0x59544D4E, id: id),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            hotkeys.append(ref)
            log("hotkey id=\(id) status=\(status)")
        }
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

    func speakImmediate(_ text: String, reason: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        speechGeneration += 1
        liveQueue.removeAll()
        let segs = speechEngine.currentEngine == .edge
            ? splitSpeechSegments(cleaned, maxChars: 150, firstMaxChars: 85)
            : [cleaned]
        log("speak reason=\(reason) chars=\(cleaned.count) segments=\(segs.count)")
        speechEngine.play(segments: segs)
    }

    func enqueueLiveSpeech(_ text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        // 仅保留 1 个待播槽位：短片段智能合并，长片段直接替换为最新字幕，彻底杜绝积压延迟
        if let pending = liveQueue.last {
            if pending.count <= 14 && (pending.count + cleaned.count) <= 28 {
                let mergedDelta = extractCaptionDelta(previous: pending, current: cleaned)
                if !mergedDelta.isEmpty {
                    liveQueue[liveQueue.count - 1] = joinCaptionSegments([pending, mergedDelta])
                }
            } else {
                liveQueue = [cleaned]
            }
        } else {
            liveQueue.append(cleaned)
        }
        log("queued_live chars=\(cleaned.count) queue=\(liveQueue.count)")
        playNextLive(expectedGeneration: speechGeneration)
    }

    func playNextLive(expectedGeneration: Int) {
        guard expectedGeneration == speechGeneration else { return }
        guard !speechEngine.isSpeaking, !liveQueue.isEmpty else { return }
        let next = liveQueue.removeFirst()
        log("speak reason=live_follow chars=\(next.count)")
        speechEngine.play(segments: [next])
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
            "live_follow": liveFollowEnabled,
            "speaking": speechEngine.isSpeaking,
            "app": currentAppName,
            "has_live_caption": !tracker.liveText.isEmpty,
            "history_count": tracker.history.count,
            "status": stateItem.title,
            "scan_ms": scanMs,
            "updatedAt": now.timeIntervalSince1970,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: supportDir.appendingPathComponent("status.json"), options: .atomic)
        }
    }

    func scan(forceSearch: Bool) {
        let started = Date()
        defer {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            writeStatus(scanMs: ms)
        }

        let now = Date()
        switch reader.capture(forceSearch: forceSearch) {
        case .noPermission:
            stateItem.title = "需要允许辅助功能权限"
        case .appNotRunning:
            currentAppName = ""
            stateItem.title = "等待打开 YouTube"
        case .noPlayer:
            stateItem.title = liveFollowEnabled ? "实时跟读：未检测到字幕区" : "待命：未检测到字幕区"
        case .ok(let appName, let text):
            currentAppName = appName
            let modePrefix = liveFollowEnabled ? "实时跟读中" : "按需待命中"
            stateItem.title = "\(modePrefix)：\(appName)"
            if let delta = tracker.observe(text, now: now, liveFollowEnabled: liveFollowEnabled) {
                enqueueLiveSpeech(delta)
            }
        }
    }

    func handlePeriodPress() {
        let now = ProcessInfo.processInfo.systemUptime
        if let prev = periodAt, now - prev <= 0.42 {
            pendingSingleReadWork?.cancel()
            pendingSingleReadWork = nil
            periodAt = nil
            readRecentContext()
            log("double_period context_read=true")
        } else {
            periodAt = now
            // 立刻刷新当前字幕，延迟 0.28 秒以区分单击与双击（极短几乎无感，且避免双击时先读一遍单句）
            pendingSingleReadWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingSingleReadWork = nil
                self.readCurrentCaption()
            }
            pendingSingleReadWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
        }
    }

    @objc func readCurrentCaption() {
        scan(forceSearch: true)
        let now = Date()
        if let text = tracker.currentCaptionForRead(now: now) {
            speakImmediate(text, reason: "read_current")
        } else if !AXIsProcessTrusted() {
            speakImmediate("请先开启辅助功能权限", reason: "no_permission")
        } else {
            speakImmediate("当前没有检测到字幕", reason: "empty_caption")
        }
    }

    @objc func readRecentContext() {
        scan(forceSearch: true)
        let now = Date()
        if let text = tracker.recentContextForRead(now: now, maxEntries: 3) {
            speakImmediate(text, reason: "read_context")
        } else if !AXIsProcessTrusted() {
            speakImmediate("请先开启辅助功能权限", reason: "no_permission")
        } else {
            speakImmediate("当前没有检测到字幕", reason: "empty_context")
        }
    }

    @objc func toggleLiveFollow() {
        liveFollowEnabled.toggle()
        liveModeItem.title = liveFollowEnabled
            ? "关闭实时跟读模式（Control+Command+,）"
            : "开启实时跟读模式（Control+Command+,）"
        if liveFollowEnabled {
            tracker.markLiveFollowBaseline()
            speakImmediate("实时跟读已开启", reason: "live_on")
        } else {
            speakImmediate("实时跟读已关闭", reason: "live_off")
        }
        log("live_follow=\(liveFollowEnabled)")
    }

    @objc func copyCurrentCaption() {
        scan(forceSearch: true)
        let now = Date()
        guard let text = tracker.currentCaptionForRead(now: now) else {
            speakImmediate("当前没有可复制的字幕", reason: "copy_empty")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        speakImmediate("已复制字幕", reason: "copied")
        log("copied chars=\(text.count)")
    }

    @objc func stopSpeech() {
        pendingSingleReadWork?.cancel()
        pendingSingleReadWork = nil
        speechGeneration += 1
        liveQueue.removeAll()
        speechEngine.stop()
        log("stopped=true")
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
let delegate = YouTubeMonitor()
app.delegate = delegate
app.run()

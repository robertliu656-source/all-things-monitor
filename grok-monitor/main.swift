import Cocoa
import ApplicationServices
import Carbon
import CryptoKit

let appVersion = "0.1.5"

func attr(_ e: AXUIElement, _ k: String) -> AnyObject? {
    var v: CFTypeRef?
    AXUIElementCopyAttributeValue(e, k as CFString, &v)
    return v
}
func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func role(_ e: AXUIElement) -> String { attr(e, kAXRoleAttribute) as? String ?? "" }
func texts(_ e: AXUIElement, _ d: Int = 0) -> [String] {
    if d > 35 { return [] }
    if role(e) == "AXStaticText" { return [attr(e, kAXValueAttribute) as? String ?? ""] }
    return children(e).flatMap { texts($0, d + 1) }
}
func digest(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

struct Row { let speaker: String; let text: String }
struct LatestReply { let key: String; let text: String }

let userSpeakerNames = Set(["你", "You"])
let systemSpeakerNames = Set(["自动审核", "Auto-moderation", "Moderation"])

func latestReply(_ rows: [Row], _ title: String) -> LatestReply? {
    var user = ""
    var latest: LatestReply?
    for row in rows {
        if userSpeakerNames.contains(row.speaker) {
            user = row.text
        } else if row.speaker == title {
            latest = LatestReply(key: digest(title + "\n" + user), text: row.text)
        }
    }
    return latest
}

struct LatestTracker {
    var settleSeconds: TimeInterval = 0.8
    var context = ""
    var initialized = false
    var seen = Set<String>()
    var delivered = ""
    var key = ""
    var pending = ""
    var since = Date.distantPast

    mutating func observe(_ title: String, _ reply: LatestReply, now: Date) -> (String, Bool)? {
        let fingerprint = digest(reply.text)
        if !initialized || context != title {
            context = title
            initialized = true
            key = reply.key
            delivered = reply.text
            seen.insert(fingerprint)
            pending = ""
            return nil
        }
        if reply.text == delivered || seen.contains(fingerprint) { return nil }
        let candidate = reply.key + fingerprint
        if pending != candidate {
            pending = candidate
            since = now
            return nil
        }
        guard now.timeIntervalSince(since) >= settleSeconds else { return nil }
        let same = key == reply.key && reply.text.hasPrefix(delivered)
        let delta = same ? String(reply.text.dropFirst(delivered.count)) : reply.text
        key = reply.key
        delivered = reply.text
        pending = ""
        seen.insert(fingerprint)
        return (delta, !same)
    }
}

func extract(_ root: AXUIElement) -> (String, [Row]) {
    var title = ""
    var rows = [Row]()
    func walk(_ e: AXUIElement, _ d: Int) {
        if d > 35 { return }
        let cs = children(e)
        if role(e) == "AXHeading" && title.isEmpty { title = texts(e).joined() }
        if cs.count >= 2, role(e) == "AXGroup", role(cs[0]) == "AXGroup", role(cs[1]) == "AXGroup" {
            let hs = children(cs[0])
            if hs.count == 1, role(hs[0]) == "AXStaticText" {
                let speaker = texts(cs[0]).joined()
                if !speaker.isEmpty && (speaker == title || userSpeakerNames.contains(speaker) || systemSpeakerNames.contains(speaker)) {
                    let body = texts(cs[1]).joined(separator: "\n")
                    if !body.isEmpty {
                        rows.append(Row(speaker: speaker, text: body))
                        return
                    }
                }
            }
        }
        for c in cs { walk(c, d + 1) }
    }
    walk(root, 0)
    return (title, rows)
}

final class Monitor: NSObject, NSApplicationDelegate {
    var speechEngine: HybridSpeechEngine!
    var item: NSStatusItem!
    var menu = NSMenu()
    var stateItem = NSMenuItem()
    var engineItem = NSMenuItem()
    var timer: Timer?
    var last = ""
    var muted = false
    var paused = false
    var context = ""
    var tracker = LatestTracker()
    var hotkeys = [EventHotKeyRef?]()
    var slashAt: TimeInterval?
    var lastScan = Date.distantPast
    var lastStatusWrite = Date.distantPast

    let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/OpenClose/Grok Monitor")
    let logDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/OpenClose/Grok Monitor")

    func log(_ s: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let p = logDir.appendingPathComponent("grok_monitor.log")
        if !FileManager.default.fileExists(atPath: p.path) { try? Data().write(to: p) }
        if let h = try? FileHandle(forWritingTo: p) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        }
    }

    func updateEngineMenuTitle() {
        engineItem.title = speechEngine.currentEngine == .edge
            ? "语音引擎：微软云希（点击切本地）"
            : "语音引擎：本地语音（点击切云希）"
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let config = support.appendingPathComponent("config.txt")
        if !FileManager.default.fileExists(atPath: config.path) {
            let defaults = """
            tts_engine=system
            voice=system
            wpm=700
            volume=1.0
            poll_seconds=0.4
            settle_seconds=0.8
            edge_voice=zh-CN-YunxiNeural
            edge_rate=+75%
            edge_volume=+50%
            edge_timeout_seconds=5.0
            """
            try? (defaults + "\n").write(to: config, atomically: true, encoding: .utf8)
        }

        var settings = [String: String]()
        for l in ((try? String(contentsOf: config, encoding: .utf8)) ?? "").split(separator: "\n") {
            let kv = l.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                settings[kv[0].trimmingCharacters(in: .whitespaces)] = kv[1].trimmingCharacters(in: .whitespaces)
            }
        }

        tracker.settleSeconds = max(0.3, Double(settings["settle_seconds"] ?? "0.8") ?? 0.8)
        let pollSeconds = max(0.2, Double(settings["poll_seconds"] ?? "0.4") ?? 0.4)
        let vq = (settings["voice"] ?? "system").trimmingCharacters(in: .whitespacesAndNewlines)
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
            systemVoiceQuery: vq,
            systemWPM: Float(settings["wpm"] ?? "700") ?? 700,
            volume: Float(settings["volume"] ?? "1.0") ?? 1.0,
            cacheSubdirName: "grok-monitor-tts"
        )
        speechEngine = HybridSpeechEngine(config: ttsConfig) { [weak self] msg in
            self?.log(msg)
        }
        speechEngine.onStateChanged = { [weak self] in
            self?.updateEngineMenuTitle()
        }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Grok 朗读"
        item.button?.setAccessibilityLabel("Grok Monitor 朗读控制")
        stateItem.title = "正在连接 Grok Bot"
        stateItem.isEnabled = false
        menu.addItem(stateItem)
        engineItem.target = self
        engineItem.action = #selector(toggleEngine)
        updateEngineMenuTitle()
        menu.addItem(engineItem)
        menu.addItem(NSMenuItem.separator())

        for (t, a) in [
            ("暂停／继续", #selector(pause)),
            ("静音／取消静音", #selector(mute)),
            ("重读上一条", #selector(replay)),
            ("复制上一条", #selector(copyLast)),
            ("跳过当前朗读", #selector(skip)),
            ("打开使用说明", #selector(help)),
            ("退出 Grok Monitor", #selector(quit)),
        ] {
            let m = NSMenuItem(title: t, action: a, keyEquivalent: "")
            m.target = self
            menu.addItem(m)
        }
        item.menu = menu

        let me = Unmanaged.passUnretained(self).toOpaque()
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ptr in
            var id = EventHotKeyID()
            GetEventParameter(event!, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let obj = Unmanaged<Monitor>.fromOpaque(ptr!).takeUnretainedValue()
            switch id.id {
            case 1: obj.slashPress()
            case 2: obj.mute()
            case 4: obj.copyLast()
            default: obj.skip()
            }
            return noErr
        }, 1, &spec, me, nil)

        for (i, key) in [(1, UInt32(kVK_ANSI_Slash)), (5, UInt32(kVK_ANSI_K))] {
            var ref: EventHotKeyRef?
            let result = RegisterEventHotKey(key, UInt32(optionKey | cmdKey), EventHotKeyID(signature: 0x47524f4b, id: UInt32(i)), GetApplicationEventTarget(), 0, &ref)
            hotkeys.append(ref)
            log("hotkey \(i) result=\(result)")
        }

        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }

        timer = Timer(timeInterval: pollSeconds, repeats: true) { [weak self] _ in self?.scan() }
        RunLoop.main.add(timer!, forMode: .common)
        log("started version=\(appVersion) engine=\(ttsEngine.rawValue) edge_voice=\(ttsConfig.edgeVoice) edge_rate=\(ttsConfig.edgeRate) edge_volume=\(ttsConfig.edgeVolume) edge_timeout=\(ttsConfig.edgeTimeoutSeconds) fallback_voice=\(vq)")
        scan()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        speechEngine.stop()
        muted = false
        paused = false
        scan()
        log("reopen resumed=true")
        return false
    }

    func speakText(_ text: String) {
        let segs = speechEngine.currentEngine == .edge
            ? splitSpeechSegments(text, maxChars: 150, firstMaxChars: 85)
            : splitSpeechSegments(text, maxChars: 220, firstMaxChars: nil)
        guard !segs.isEmpty else { return }
        speechEngine.play(segments: segs)
    }

    func scan() {
        let started = Date()
        defer {
            lastScan = Date()
            if Date().timeIntervalSince(lastStatusWrite) >= 1 {
                lastStatusWrite = Date()
                let state: [String: Any] = [
                    "scan_ms": Int(Date().timeIntervalSince(started) * 1000),
                    "version": appVersion,
                    "pid": ProcessInfo.processInfo.processIdentifier,
                    "permission": AXIsProcessTrusted(),
                    "tts_engine": speechEngine.currentEngine.rawValue,
                    "paused": paused,
                    "muted": muted,
                    "queue": speechEngine.remainingCount,
                    "speaking": speechEngine.isSpeaking,
                    "status": stateItem.title,
                    "updatedAt": Date().timeIntervalSince1970,
                ]
                if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted]) {
                    try? data.write(to: support.appendingPathComponent("status.json"), options: .atomic)
                }
            }
        }

        guard AXIsProcessTrusted() else { stateItem.title = "需要允许辅助功能权限"; return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.anysphere.sand").first else {
            stateItem.title = "等待打开 Grok Bot"
            return
        }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard let windows = attr(ax, kAXWindowsAttribute) as? [AXUIElement], let win = windows.first else { return }
        let (title, rows) = extract(win)
        guard !title.isEmpty, !rows.isEmpty else { stateItem.title = "当前窗口没有可读对话"; return }

        if context != title {
            context = title
            speechEngine.stop()
        }
        stateItem.title = muted ? "已静音" : paused ? "已暂停" : "监听中：\(title)"
        guard let latest = latestReply(rows, title) else { return }
        last = latest.text
        if let (delta, isNew) = tracker.observe(title, latest, now: Date()),
           !muted,
           !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            paused = false
            log("queued_latest id=\(digest(latest.text).prefix(16)) chars=\(delta.count) new=\(isNew)")
            speakText(delta)
        }
    }

    @objc func toggleEngine() {
        let next: TTSEngine = speechEngine.currentEngine == .edge ? .system : .edge
        speechEngine.setEngine(next)
        updateEngineMenuTitle()
    }

    func slashPress() {
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = slashAt, now - previous <= 0.45 {
            slashAt = nil
            replay()
            log("double_slash replay=true")
        } else {
            slashAt = now
            pause()
        }
    }

    @objc func pause() {
        paused.toggle()
        if paused { speechEngine.pause() } else { speechEngine.resume() }
        log("paused=\(paused)")
    }

    @objc func mute() {
        muted.toggle()
        if muted { speechEngine.stop() }
        log("muted=\(muted)")
    }

    @objc func replay() {
        if Date().timeIntervalSince(lastScan) > 1 { scan() }
        if !last.isEmpty {
            muted = false
            paused = false
            speakText(last)
        }
    }

    @objc func copyLast() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(last, forType: .string)
    }

    @objc func skip() {
        speechEngine.skipCurrent()
    }

    @objc func help() {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("使用说明.txt") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func quit() {
        speechEngine.shutdown()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Monitor()
app.delegate = delegate
app.run()

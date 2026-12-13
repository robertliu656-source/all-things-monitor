import Cocoa
import ApplicationServices

struct LiveStreamSnapshot {
    let windowTitle: String
    let youSaidCount: Int
    let agentSaidCount: Int
    let isAfterLastUser: Bool
    let agentText: String
}

final class AntigravityStreamReader {
    private var cachedPID: pid_t = 0
    private var cachedMessageList: AXUIElement?
    private var cachedWindowTitle: String = ""
    private var lastTreeSearchAt: TimeInterval = 0

    var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    func resetCache() {
        cachedMessageList = nil
        cachedWindowTitle = ""
        cachedPID = 0
        lastTreeSearchAt = 0
    }

    private func activeWindow(for axApp: AXUIElement) -> (mainWin: AXUIElement, allWindows: [AXUIElement])? {
        let allWindows = (getAttr(axApp, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        if let focused = getAttr(axApp, kAXFocusedWindowAttribute) {
            return (focused as! AXUIElement, allWindows)
        }
        if let main = getAttr(axApp, kAXMainWindowAttribute) {
            return (main as! AXUIElement, allWindows)
        }
        guard let first = allWindows.first else { return nil }
        return (first, allWindows)
    }

    /// 轻量读取当前聚焦的 Antigravity 窗口标题（不遍历 AX 树），用于准确识别用户当前所在的对话。
    func focusedWindowTitle() -> String? {
        guard AXIsProcessTrusted() else { return nil }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity").first else {
            return nil
        }
        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        guard let (mainWin, _) = activeWindow(for: axApp) else { return nil }
        let title = (getAttr(mainWin, kAXTitleAttribute) as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    private func getAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var val: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success ? val : nil
    }

    private func collectText(_ el: AXUIElement, depth: Int = 0) -> String {
        if depth > 14 { return "" }
        let role = getAttr(el, kAXRoleAttribute) as? String ?? ""
        if role == "AXStaticText" {
            return getAttr(el, kAXValueAttribute) as? String ?? ""
        }
        if role == "AXButton" {
            return ""
        }
        guard let children = getAttr(el, kAXChildrenAttribute) as? [AXUIElement] else { return "" }
        var parts = [String]()
        for child in children {
            let t = collectText(child, depth: depth + 1)
            if !t.isEmpty {
                parts.append(t)
            }
        }
        return parts.joined(separator: "")
    }

    private func isActionBarGroup(_ el: AXUIElement) -> Bool {
        let cls = getAttr(el, "AXDOMClassList") as? [String] ?? []
        if cls.contains("min-w-0") {
            if let subKids = getAttr(el, kAXChildrenAttribute) as? [AXUIElement] {
                for sk in subKids.prefix(4) {
                    let scls = getAttr(sk, "AXDOMClassList") as? [String] ?? []
                    if scls.contains("agy-button") || scls.contains("agy-button-icon") {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func isMessageList(_ el: AXUIElement) -> Bool {
        let cls = getAttr(el, "AXDOMClassList") as? [String] ?? []
        guard cls.contains("gap-y-3") && cls.contains("flex-col") && cls.contains("relative") else {
            return false
        }
        guard let kids = getAttr(el, kAXChildrenAttribute) as? [AXUIElement], !kids.isEmpty else {
            return false
        }
        for k in kids.suffix(20) {
            let role = getAttr(k, kAXRoleAttribute) as? String ?? ""
            if role == "AXHeading" {
                let txt = collectText(k, depth: 0).trimmingCharacters(in: .whitespacesAndNewlines)
                if txt == "You said" || txt == "Agent said" || txt == "Agent working" {
                    return true
                }
            }
        }
        return false
    }

    private func findMessageList(in el: AXUIElement, depth: Int = 0) -> AXUIElement? {
        if depth > 42 { return nil }
        if isMessageList(el) {
            return el
        }
        guard let children = getAttr(el, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children {
            if let found = findMessageList(in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    func captureSnapshot() -> LiveStreamSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity").first else {
            resetCache()
            return nil
        }

        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        if pid != cachedPID {
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            cachedPID = pid
            cachedMessageList = nil
        }

        guard let (mainWin, windows) = activeWindow(for: axApp) else {
            return nil
        }
        let windowTitle = (getAttr(mainWin, kAXTitleAttribute) as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if !cachedWindowTitle.isEmpty && windowTitle != cachedWindowTitle {
            cachedMessageList = nil
        }
        cachedWindowTitle = windowTitle

        var listEl = cachedMessageList
        if let existing = listEl {
            if !isMessageList(existing) {
                listEl = nil
                cachedMessageList = nil
            }
        }

        if listEl == nil {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastTreeSearchAt < 0.4 {
                return nil
            }
            lastTreeSearchAt = now
            var searchOrder = [mainWin]
            for w in windows where !CFEqual(w, mainWin) {
                searchOrder.append(w)
            }
            for w in searchOrder {
                if let found = findMessageList(in: w) {
                    listEl = found
                    cachedMessageList = found
                    break
                }
            }
        }

        guard let messageList = listEl,
              let kids = getAttr(messageList, kAXChildrenAttribute) as? [AXUIElement],
              !kids.isEmpty else {
            return nil
        }

        var youSaidCount = 0
        var agentSaidCount = 0
        var lastYouSaidIdx = -1
        var lastAgentSaidIdx = -1

        for (i, k) in kids.enumerated() {
            let role = getAttr(k, kAXRoleAttribute) as? String ?? ""
            guard role == "AXHeading" else { continue }
            let txt = collectText(k, depth: 0).trimmingCharacters(in: .whitespacesAndNewlines)
            if txt == "You said" {
                youSaidCount += 1
                lastYouSaidIdx = i
            } else if txt == "Agent said" {
                agentSaidCount += 1
                lastAgentSaidIdx = i
            }
        }

        let isAfterLastUser = lastAgentSaidIdx > lastYouSaidIdx && lastAgentSaidIdx >= 0
        guard isAfterLastUser else {
            return LiveStreamSnapshot(
                windowTitle: windowTitle,
                youSaidCount: youSaidCount,
                agentSaidCount: agentSaidCount,
                isAfterLastUser: false,
                agentText: ""
            )
        }

        var paragraphs = [String]()
        if lastAgentSaidIdx + 1 < kids.count {
            for i in (lastAgentSaidIdx + 1)..<kids.count {
                let k = kids[i]
                let role = getAttr(k, kAXRoleAttribute) as? String ?? ""
                if role == "AXHeading" {
                    break
                }
                if role == "AXButton" {
                    continue
                }
                if isActionBarGroup(k) {
                    break
                }
                let text = collectText(k, depth: 0).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    paragraphs.append(text)
                }
            }
        }

        return LiveStreamSnapshot(
            windowTitle: windowTitle,
            youSaidCount: youSaidCount,
            agentSaidCount: agentSaidCount,
            isAfterLastUser: true,
            agentText: paragraphs.joined(separator: "\n")
        )
    }
}

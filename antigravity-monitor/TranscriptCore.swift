import Foundation
import CryptoKit

func digest(_ text: String) -> String {
    let normalized = text.split(whereSeparator: { $0.isWhitespace }).joined()
    return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
}

struct TranscriptReply: Equatable {
    let conversationID: String
    let stepIndex: Int
    let text: String
    let isProgress: Bool

    init(conversationID: String, stepIndex: Int, text: String, isProgress: Bool = false) {
        self.conversationID = conversationID
        self.stepIndex = stepIndex
        self.text = text
        self.isProgress = isProgress
    }
}

struct ActiveConversation: Equatable {
    let conversationID: String
    let title: String
    let viewedAt: TimeInterval
}

/// 解析 annotations/<conv-id>.pbtxt 中的 title 与可选的 last_user_view_time。
func parseAnnotation(_ content: String, conversationID: String, fallbackViewedAt: TimeInterval? = nil) -> ActiveConversation? {
    var viewedAt: TimeInterval? = nil
    if let secRegex = try? NSRegularExpression(pattern: #"last_user_view_time:\s*\{[^}]*seconds:\s*(\d+)"#),
       let match = secRegex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
       let r1 = Range(match.range(at: 1), in: content),
       let sec = Double(content[r1]) {
        var nanos: Double = 0
        if let nanoRegex = try? NSRegularExpression(pattern: #"last_user_view_time:\s*\{[^}]*nanos:\s*(\d+)"#),
           let nMatch = nanoRegex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
           let nr1 = Range(nMatch.range(at: 1), in: content),
           let ns = Double(content[nr1]) {
            nanos = ns
        }
        viewedAt = sec + nanos / 1_000_000_000.0
    }

    let effectiveTime: TimeInterval
    switch (viewedAt, fallbackViewedAt) {
    case let (v?, f?): effectiveTime = max(v, f)
    case let (v?, nil): effectiveTime = v
    case let (nil, f?): effectiveTime = f
    case (nil, nil): return nil
    }

    var title = ""
    if let titleRegex = try? NSRegularExpression(pattern: #"title:\s*"((?:\\.|[^"\\])*)""#),
       let match = titleRegex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
       let r1 = Range(match.range(at: 1), in: content) {
        let escaped = String(content[r1])
        if let unescaped = try? JSONSerialization.jsonObject(with: Data("\"\(escaped)\"".utf8)) as? String {
            title = unescaped
        } else {
            title = escaped
        }
    }

    return ActiveConversation(
        conversationID: conversationID,
        title: title.isEmpty ? String(conversationID.prefix(8)) : title,
        viewedAt: effectiveTime
    )
}

/// 计算 Antigravity 窗口标题与对话标题的匹配度（0 表示不匹配，数值越大越精确）。
func windowTitleMatchScore(windowTitle: String, conversationTitle: String) -> Int {
    let win = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    let conv = conversationTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !win.isEmpty, !conv.isEmpty else { return 0 }

    if win == conv {
        return 1000 + conv.count
    }
    if win.hasPrefix(conv + " - ") || win.hasPrefix(conv + " — ") || win.hasPrefix(conv + " – ") {
        return 900 + conv.count
    }

    func stripEllipsis(_ s: String) -> String? {
        if s.hasSuffix("...") {
            return String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.hasSuffix("…") {
            return String(s.dropLast(1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    if let stripped = stripEllipsis(win), stripped.count >= 4, conv.hasPrefix(stripped) {
        return 700 + stripped.count
    }

    for sep in [" - ", " — ", " – "] {
        if let range = win.range(of: sep) {
            let head = String(win[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if head == conv {
                return 950 + conv.count
            }
            if let stripped = stripEllipsis(head), stripped.count >= 4, conv.hasPrefix(stripped) {
                return 650 + stripped.count
            }
        }
    }
    return 0
}

func resolveActiveConversation(
    annotationsDir: URL,
    extraActivity: [String: TimeInterval] = [:],
    preferredWindowTitle: String? = nil
) -> ActiveConversation? {
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(
        at: annotationsDir,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
    )) ?? []

    var seen = Set<String>()
    var bestByTime: ActiveConversation?
    var bestByWindow: (score: Int, conv: ActiveConversation)?
    let trimmedWindow = preferredWindowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    for file in files where file.pathExtension == "pbtxt" {
        guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
        let convID = file.deletingPathExtension().lastPathComponent
        seen.insert(convID)
        let parsed = parseAnnotation(content, conversationID: convID, fallbackViewedAt: extraActivity[convID])
        if let parsed {
            if bestByTime == nil || parsed.viewedAt > bestByTime!.viewedAt {
                bestByTime = parsed
            }
        }

        if !trimmedWindow.isEmpty {
            let candidate = parsed ?? parseAnnotation(content, conversationID: convID, fallbackViewedAt: 0)
            if let candidate {
                let score = windowTitleMatchScore(windowTitle: trimmedWindow, conversationTitle: candidate.title)
                if score > 0 {
                    if let cur = bestByWindow {
                        if score > cur.score || (score == cur.score && candidate.viewedAt > cur.conv.viewedAt) {
                            bestByWindow = (score, candidate)
                        }
                    } else {
                        bestByWindow = (score, candidate)
                    }
                }
            }
        }
    }

    if let matched = bestByWindow {
        return matched.conv
    }

    for (convID, ts) in extraActivity where !seen.contains(convID) {
        let candidate = ActiveConversation(
            conversationID: convID,
            title: String(convID.prefix(8)),
            viewedAt: ts
        )
        if bestByTime == nil || candidate.viewedAt > bestByTime!.viewedAt {
            bestByTime = candidate
        }
    }
    return bestByTime
}

/// 轻度清洗朗读文本：去掉常见 Markdown 装饰符，保留完整语义；不影响复制原文。
func sanitizeForSpeech(_ text: String) -> String {
    var result = text
    let lines = result.components(separatedBy: .newlines).filter { line in
        !line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
    }
    result = lines.joined(separator: "\n")
    if let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#) {
        let range = NSRange(result.startIndex..., in: result)
        result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "$1")
    }
    if let regex = try? NSRegularExpression(pattern: #"(?m)^\s{0,3}(#{1,6}\s+|[-*]\s+)"#) {
        let range = NSRange(result.startIndex..., in: result)
        result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
    }
    for token in ["**", "__", "`"] {
        result = result.replacingOccurrences(of: token, with: "")
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func tcIsASCIIAlphaNumOrDecimal(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    let v = scalar.value
    if (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v) { return true }
    return ch == "." || ch == "_" || ch == "%"
}

private func tcIsASCIIDigit(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    return (48...57).contains(scalar.value)
}

private func tcFindNaturalSplitIndex(in text: Substring, limit: Int) -> Substring.Index {
    let endIdx = text.index(text.startIndex, offsetBy: min(limit, text.count))
    let window = text[..<endIdx]
    let minSentencePos = max(20, limit / 4)
    let minClausePos = max(24, limit / 3)
    let closingPunct: Set<Character> = ["”", "」", "’", "）", ")", "》", "】", "\""]

    func includeTrailingClosing(after idx: Substring.Index) -> Substring.Index {
        var cur = idx
        while cur < text.endIndex && closingPunct.contains(text[cur]) {
            cur = text.index(after: cur)
        }
        return cur
    }

    let strongEnds: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "…", "\n"]
    var idx = window.endIndex
    while idx > window.startIndex {
        idx = window.index(before: idx)
        let ch = window[idx]
        var isBoundary = strongEnds.contains(ch)
        if ch == "." {
            let prevIsDigit = idx > text.startIndex && tcIsASCIIDigit(text[text.index(before: idx)])
            let nextIdx = text.index(after: idx)
            let nextIsSpaceOrEnd = nextIdx == text.endIndex || text[nextIdx].isWhitespace || text[nextIdx] == "\n"
            isBoundary = !prevIsDigit && nextIsSpaceOrEnd
        }
        if isBoundary {
            let after = includeTrailingClosing(after: text.index(after: idx))
            if text.distance(from: text.startIndex, to: after) >= minSentencePos {
                return after
            }
        }
    }

    let clauseEnds: Set<Character> = ["，", ",", "、", "：", ":"]
    idx = window.endIndex
    while idx > window.startIndex {
        idx = window.index(before: idx)
        let ch = window[idx]
        guard clauseEnds.contains(ch) else { continue }
        if ch == "," || ch == ":" {
            let prevIsDigit = idx > text.startIndex && tcIsASCIIDigit(text[text.index(before: idx)])
            let nextIdx = text.index(after: idx)
            let nextIsDigit = nextIdx < text.endIndex && tcIsASCIIDigit(text[nextIdx])
            if prevIsDigit && nextIsDigit { continue }
        }
        let after = includeTrailingClosing(after: text.index(after: idx))
        if text.distance(from: text.startIndex, to: after) >= minClausePos {
            return after
        }
    }

    if let lastSpace = window.lastIndex(where: { $0.isWhitespace }) {
        let after = text.index(after: lastSpace)
        if text.distance(from: text.startIndex, to: after) >= minClausePos {
            return after
        }
    }

    if endIdx < text.endIndex && tcIsASCIIAlphaNumOrDecimal(text[endIdx]) {
        var back = endIdx
        var steps = 0
        while back > text.startIndex && steps < 20 && tcIsASCIIAlphaNumOrDecimal(text[text.index(before: back)]) {
            back = text.index(before: back)
            steps += 1
        }
        if back > text.startIndex && text.distance(from: text.startIndex, to: back) >= minClausePos {
            return back
        }
    }
    return endIdx
}

func splitSegments(_ text: String, maxChars: Int = 220, firstMaxChars: Int? = nil) -> [String] {
    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return [] }
    let firstLimit = max(30, firstMaxChars ?? maxChars)
    let restLimit = max(40, maxChars)
    guard cleaned.count > firstLimit else { return [cleaned] }

    var result = [String]()
    var remaining = cleaned[...]
    while !remaining.isEmpty {
        let limit = result.isEmpty ? firstLimit : restLimit
        if remaining.count <= limit {
            let piece = String(remaining).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { result.append(piece) }
            break
        }
        let splitIdx = tcFindNaturalSplitIndex(in: remaining, limit: limit)
        let piece = String(remaining[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty { result.append(piece) }
        remaining = remaining[splitIdx...].drop(while: { $0.isWhitespace })
    }
    return result
}

func tcHasSpeakableContent(_ s: String) -> Bool {
    for scalar in s.unicodeScalars {
        if CharacterSet.alphanumerics.contains(scalar) { return true }
        let v = scalar.value
        if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) { return true }
    }
    return false
}

/// 从尚未朗读的流式文本尾部提取所有已完成的完整句子（保护小数点、千分位逗号、时间冒号）。
/// 返回可立刻送去朗读的句子数组，以及消费到的字符数（相对 unspoken 开头）。
func extractStreamableSentences(from unspoken: String, clauseFlushThreshold: Int = 60) -> (chunks: [String], consumedCount: Int) {
    guard !unspoken.isEmpty else { return ([], 0) }
    let strongEnds: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "…", "\n"]
    let clauseEnds: Set<Character> = ["，", ",", "、", "：", ":"]
    let closingPunct: Set<Character> = ["”", "」", "’", "）", ")", "》", "】", "\""]

    var chunks = [String]()
    var start = unspoken.startIndex
    var cur = start

    while cur < unspoken.endIndex {
        let ch = unspoken[cur]
        var isStrong = strongEnds.contains(ch)
        if ch == "." {
            let prevIsDigit = cur > unspoken.startIndex && tcIsASCIIDigit(unspoken[unspoken.index(before: cur)])
            let nextIdx = unspoken.index(after: cur)
            // 流式场景下，如果 `.` 紧贴末尾且后面还没吐出空格，不要贸然切分（可能是小数 17. 还没吐出 25）
            let nextIsSpace = nextIdx < unspoken.endIndex && (unspoken[nextIdx].isWhitespace || unspoken[nextIdx] == "\n")
            isStrong = !prevIsDigit && nextIsSpace
        }
        if isStrong {
            var end = unspoken.index(after: cur)
            while end < unspoken.endIndex && closingPunct.contains(unspoken[end]) {
                end = unspoken.index(after: end)
            }
            let rawPiece = String(unspoken[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tcHasSpeakableContent(rawPiece) {
                start = end
                while start < unspoken.endIndex && unspoken[start].isWhitespace {
                    start = unspoken.index(after: start)
                }
                cur = start
                continue
            }
            if rawPiece.count >= 4 || (ch == "\n" && !rawPiece.isEmpty) {
                chunks.append(rawPiece)
                start = end
                while start < unspoken.endIndex && unspoken[start].isWhitespace {
                    start = unspoken.index(after: start)
                }
                cur = start
                continue
            }
        }
        cur = unspoken.index(after: cur)
    }

    // 如果还没有句号，但未读部分已经很长（>= clauseFlushThreshold），在安全逗号/顿号处先切一段开口，避免干等长句
    let remaining = unspoken[start...]
    if remaining.count >= clauseFlushThreshold {
        var idx = remaining.endIndex
        while idx > remaining.startIndex {
            idx = remaining.index(before: idx)
            let ch = remaining[idx]
            guard clauseEnds.contains(ch) else { continue }
            if ch == "," || ch == ":" {
                let prevIsDigit = idx > remaining.startIndex && tcIsASCIIDigit(remaining[remaining.index(before: idx)])
                let nextIdx = remaining.index(after: idx)
                let nextIsDigit = nextIdx < remaining.endIndex && tcIsASCIIDigit(remaining[nextIdx])
                if prevIsDigit && nextIsDigit { continue }
            }
            let after = remaining.index(after: idx)
            if remaining.distance(from: remaining.startIndex, to: after) >= 18 {
                let piece = String(remaining[..<after]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty {
                    chunks.append(piece)
                    start = after
                    while start < unspoken.endIndex && unspoken[start].isWhitespace {
                        start = unspoken.index(after: start)
                    }
                }
                break
            }
        }
    }

    let consumed = unspoken.distance(from: unspoken.startIndex, to: start)
    return (chunks, consumed)
}

/// 根据内容而非原始字符偏移，计算日志全文相对已流式朗读文本是否还有真正未读的尾巴。
/// 返回 nil 表示两段文本不相关；返回 "" 表示已全部读完；返回非空字符串表示真正未读的尾部。
func unspokenTailAfterStream(fullText: String, streamedText: String) -> String? {
    func stripSpace(_ s: String) -> String {
        s.filter { !$0.isWhitespace && !$0.isNewline }
    }
    let normFull = stripSpace(fullText)
    let normStreamed = stripSpace(streamedText)
    guard !normFull.isEmpty, !normStreamed.isEmpty else { return nil }

    // 情况 1：日志全文完全包含在流式已读文本中（常见于同一轮多步回复拼接在 DOM 中）
    if normFull == normStreamed || normStreamed.hasPrefix(normFull) || normStreamed.contains(normFull) {
        return ""
    }

    // 情况 2：流式文本与日志全文结尾一致（DOM 与 Markdown 仅因空行/符号或前置步骤不同导致长度有差异）
    let suffixLen = min(12, min(normFull.count, normStreamed.count))
    if suffixLen >= 6 && String(normFull.suffix(suffixLen)) == String(normStreamed.suffix(suffixLen)) {
        return ""
    }

    // 情况 3：定位 fullText 开头在 streamedText 中的位置（兼容前缀一致，或 streamedText 前面拼了同轮上一步）
    let prefixLen = min(14, min(normFull.count, normStreamed.count))
    let alignedStreamed: String
    if prefixLen >= 4, String(normFull.prefix(prefixLen)) == String(normStreamed.prefix(prefixLen)) {
        alignedStreamed = normStreamed
    } else if prefixLen >= 8, let startRange = normStreamed.range(of: String(normFull.prefix(prefixLen))) {
        alignedStreamed = String(normStreamed[startRange.lowerBound...])
    } else {
        return nil
    }

    if alignedStreamed == normFull || alignedStreamed.hasPrefix(normFull) {
        return ""
    }

    let alignedSuffixLen = min(12, min(normFull.count, alignedStreamed.count))
    if alignedSuffixLen >= 4 && String(normFull.suffix(alignedSuffixLen)) == String(alignedStreamed.suffix(alignedSuffixLen)) {
        return ""
    }

    // 按内容锚点定位流式结尾在全文中的真实位置，只切出锚点之后的真正未读部分
    let anchorLen = min(16, alignedStreamed.count)
    if anchorLen >= 6 {
        let anchor = String(alignedStreamed.suffix(anchorLen))
        if let range = normFull.range(of: anchor, options: .backwards) {
            let remainingNormCount = normFull.distance(from: range.upperBound, to: normFull.endIndex)
            if remainingNormCount <= 4 {
                return ""
            }
            var idx = fullText.endIndex
            var counted = 0
            while idx > fullText.startIndex && counted < remainingNormCount {
                idx = fullText.index(before: idx)
                if !fullText[idx].isWhitespace && !fullText[idx].isNewline {
                    counted += 1
                }
            }
            return String(fullText[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    return ""
}

/// 检查流式 DOM 文本是否已经全部或部分被日志通道朗读过（兼容同一轮多步回复拼接在 DOM 中）。
/// 返回应当跳过的字符数（相对 liveText 开头）；0 表示未命中。
func streamSkipCountFromRecentLogs(liveText: String, recentLogTexts: [String]) -> Int {
    func stripSpace(_ s: String) -> String {
        s.filter { !$0.isWhitespace && !$0.isNewline }
    }
    let normLive = stripSpace(liveText)
    guard !normLive.isEmpty else { return 0 }

    var maxMatchedNormEnd = 0
    for logText in recentLogTexts {
        let normLog = stripSpace(logText)
        guard !normLog.isEmpty else { continue }

        // 1. DOM 完整等于、被包含于、或以该日志结尾（说明直到 DOM 末尾都已经被日志读完）
        if normLive == normLog || normLog.contains(normLive) || normLive.hasSuffix(normLog) {
            return liveText.count
        }
        let suffixLen = min(12, min(normLive.count, normLog.count))
        if suffixLen >= 6 && String(normLive.suffix(suffixLen)) == String(normLog.suffix(suffixLen)) {
            return liveText.count
        }

        // 2. DOM 开头已经包含该日志（例如日志读完 step A，DOM 现在是 step A + step B），跳过已读的 step A
        let prefixLen = min(14, min(normLive.count, normLog.count))
        if prefixLen >= 6 && String(normLive.prefix(prefixLen)) == String(normLog.prefix(prefixLen)) {
            if normLive.count <= normLog.count + 6 {
                return liveText.count
            }
            maxMatchedNormEnd = max(maxMatchedNormEnd, normLog.count)
        } else if normLog.count >= 12, let range = normLive.range(of: normLog, options: .backwards) {
            let endPos = normLive.distance(from: normLive.startIndex, to: range.upperBound)
            if normLive.count - endPos <= 4 {
                return liveText.count
            }
            maxMatchedNormEnd = max(maxMatchedNormEnd, endPos)
        }
    }

    guard maxMatchedNormEnd > 0 else { return 0 }
    if maxMatchedNormEnd >= normLive.count - 4 {
        return liveText.count
    }

    // 将 normLive 中的字符位置映射回 liveText 的字符偏移
    var idx = liveText.startIndex
    var nonSpaceCount = 0
    var rawCount = 0
    while idx < liveText.endIndex && nonSpaceCount < maxMatchedNormEnd {
        if !liveText[idx].isWhitespace && !liveText[idx].isNewline {
            nonSpaceCount += 1
        }
        idx = liveText.index(after: idx)
        rawCount += 1
    }
    return rawCount
}

private let isoFormatterStandard: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

private let isoFormatterFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

func parseISO8601Timestamp(_ raw: String?) -> TimeInterval? {
    guard let raw, !raw.isEmpty else { return nil }
    if let date = isoFormatterFractional.date(from: raw) ?? isoFormatterStandard.date(from: raw) {
        return date.timeIntervalSince1970
    }
    return nil
}

/// 识别用户显式发送的消息（USER_INPUT + USER_EXPLICIT）。
/// stepIndex > 0 表示用户在已有对话中继续发言，可用于弥补 annotations/last_user_view_time 未及时刷新的情况。
func parseUserInputEvent(line: String, fallbackTime: TimeInterval = Date().timeIntervalSince1970) -> (stepIndex: Int, timestamp: TimeInterval)? {
    guard let data = line.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    guard (obj["source"] as? String) == "USER_EXPLICIT",
          (obj["type"] as? String) == "USER_INPUT" else {
        return nil
    }
    let stepIndex = obj["step_index"] as? Int ?? -1
    let ts = parseISO8601Timestamp(obj["created_at"] as? String) ?? fallbackTime
    return (stepIndex, ts)
}

func isUserConversationFirstLine(_ line: String) -> Bool? {
    guard let data = line.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    let type = obj["type"] as? String ?? ""
    let source = obj["source"] as? String ?? ""
    return type == "USER_INPUT" && source == "USER_EXPLICIT"
}

func parseModelReply(line: String, conversationID: String, includeProgress: Bool = true) -> TranscriptReply? {
    guard let data = line.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    guard (obj["source"] as? String) == "MODEL",
          (obj["type"] as? String) == "PLANNER_RESPONSE",
          (obj["status"] as? String) == "DONE" else {
        return nil
    }
    let stepIndex = obj["step_index"] as? Int ?? -1
    if let rawContent = obj["content"] as? String {
        let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return TranscriptReply(conversationID: conversationID, stepIndex: stepIndex, text: trimmed, isProgress: false)
        }
    }
    if includeProgress, let toolCalls = obj["tool_calls"] as? [[String: Any]] {
        for tc in toolCalls {
            if (tc["name"] as? String) == "update_focus",
               let args = tc["args"] as? [String: Any],
               let focus = args["focus"] as? String {
                let trimmedFocus = focus.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedFocus.isEmpty {
                    return TranscriptReply(conversationID: conversationID, stepIndex: stepIndex, text: trimmedFocus, isProgress: true)
                }
            }
        }
    }
    return nil
}

struct FileCursor {
    var offset: UInt64 = 0
    var remainder = Data()
    var isUserConversation: Bool? = nil
}

final class TranscriptWatcher {
    let brainDir: URL
    let recentLimit: Int
    var includeSubagents: Bool
    var includeProgress: Bool

    private var cursors = [String: FileCursor]()
    private var deliveredKeys = Set<String>()
    private(set) var lastInteractiveInputAt = [String: TimeInterval]()
    private(set) var initialized = false

    init(brainDir: URL, recentLimit: Int = 16, includeSubagents: Bool = false, includeProgress: Bool = true) {
        self.brainDir = brainDir
        self.recentLimit = max(1, recentLimit)
        self.includeSubagents = includeSubagents
        self.includeProgress = includeProgress
    }

    func transcriptURL(for conversationID: String) -> URL {
        brainDir
            .appendingPathComponent(conversationID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("transcript_full.jsonl")
    }

    /// 读取指定对话的最后一条正式回复（用于重读/复制当前对话，不包含短暂进展播报）。
    func latestReplyForConversation(_ conversationID: String) -> TranscriptReply? {
        let url = transcriptURL(for: conversationID)
        guard FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let lines = content.components(separatedBy: .newlines)
        for line in lines.reversed() {
            if let reply = parseModelReply(line: line, conversationID: conversationID, includeProgress: false) {
                return reply
            }
        }
        return nil
    }

    private func discoverTranscriptFiles(alwaysInclude activeID: String?) -> [(convID: String, url: URL, mtime: Date)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: brainDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var found = [(String, URL, Date)]()
        for entry in entries {
            let convID = entry.lastPathComponent
            let logFile = transcriptURL(for: convID)
            guard fm.fileExists(atPath: logFile.path),
                  let attrs = try? fm.attributesOfItem(atPath: logFile.path),
                  let mtime = attrs[.modificationDate] as? Date else {
                continue
            }
            found.append((convID, logFile, mtime))
        }

        found.sort { $0.2 > $1.2 }
        var selected = found.count > recentLimit ? Array(found.prefix(recentLimit)) : found
        if let activeID, !selected.contains(where: { $0.0 == activeID }),
           let match = found.first(where: { $0.0 == activeID }) {
            selected.append(match)
        }
        return selected
    }

    private func readLines(from url: URL, cursor: inout FileCursor) -> [String] {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? UInt64 else {
            return []
        }
        if fileSize < cursor.offset {
            cursor.offset = 0
            cursor.remainder.removeAll(keepingCapacity: true)
            cursor.isUserConversation = nil
        }
        guard fileSize > cursor.offset,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return []
        }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: cursor.offset)
            let chunk = try handle.readToEnd() ?? Data()
            cursor.offset += UInt64(chunk.count)
            guard !chunk.isEmpty else { return [] }

            var buffer = cursor.remainder
            buffer.append(chunk)
            cursor.remainder.removeAll(keepingCapacity: true)

            var lines = [String]()
            var start = buffer.startIndex
            while let nl = buffer[start...].firstIndex(of: 0x0A) {
                if let str = String(data: buffer[start..<nl], encoding: .utf8) {
                    lines.append(str)
                }
                start = buffer.index(after: nl)
            }
            if start < buffer.endIndex {
                cursor.remainder = Data(buffer[start...])
            }
            return lines
        } catch {
            return []
        }
    }

    /// 当用户切换到某个此前未进入监控游标的对话（例如超过 recentLimit 的旧对话）时，
    /// 直接将其现有历史内容推进到文件末尾作为基线，避免切换瞬间误把最后一条历史回复当作“新回复”自动朗读。
    func seedCursorIfMissing(for conversationID: String) {
        guard initialized, cursors[conversationID] == nil else { return }
        let url = transcriptURL(for: conversationID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        var cursor = FileCursor()
        let lines = readLines(from: url, cursor: &cursor)
        if let first = lines.first {
            cursor.isUserConversation = isUserConversationFirstLine(first)
        }
        cursors[conversationID] = cursor
        if includeSubagents || cursor.isUserConversation == true {
            for line in lines {
                if let input = parseUserInputEvent(line: line), input.stepIndex > 0 {
                    let prev = lastInteractiveInputAt[conversationID] ?? 0
                    if input.timestamp > prev {
                        lastInteractiveInputAt[conversationID] = input.timestamp
                    }
                }
                if let reply = parseModelReply(line: line, conversationID: conversationID, includeProgress: includeProgress) {
                    deliveredKeys.insert("\(reply.conversationID):\(reply.stepIndex):\(digest(reply.text))")
                }
            }
        }
    }

    private func bootstrap(activeConversationID: String?) {
        let files = discoverTranscriptFiles(alwaysInclude: activeConversationID)
        for (convID, url, _) in files {
            var cursor = FileCursor()
            let lines = readLines(from: url, cursor: &cursor)
            if let first = lines.first {
                cursor.isUserConversation = isUserConversationFirstLine(first)
            }
            cursors[convID] = cursor

            if includeSubagents || cursor.isUserConversation == true {
                for line in lines {
                    if let input = parseUserInputEvent(line: line), input.stepIndex > 0 {
                        let prev = lastInteractiveInputAt[convID] ?? 0
                        if input.timestamp > prev {
                            lastInteractiveInputAt[convID] = input.timestamp
                        }
                    }
                    if let reply = parseModelReply(line: line, conversationID: convID, includeProgress: includeProgress) {
                        deliveredKeys.insert("\(reply.conversationID):\(reply.stepIndex):\(digest(reply.text))")
                    }
                }
            }
        }
        initialized = true
    }

    /// 扫描新增回复。所有活跃文件的游标都会同步推进；先读取并更新交互发言时间戳，
    /// 再通过 resolveActiveID 决定当前活跃对话，避免 Antigravity 未刷新 last_user_view_time 时漏读当前对话的新回复。
    func poll(
        activeConversationID: String?,
        resolveActiveID: (([String: TimeInterval]) -> String?)? = nil
    ) -> [TranscriptReply] {
        if !initialized {
            bootstrap(activeConversationID: activeConversationID)
            return []
        }

        let files = discoverTranscriptFiles(alwaysInclude: activeConversationID)
        var newlyParsed = [TranscriptReply]()

        for (convID, url, mtime) in files {
            let isNewFile = cursors[convID] == nil
            var cursor = cursors[convID] ?? FileCursor()
            let lines = readLines(from: url, cursor: &cursor)
            if cursor.isUserConversation == nil, let first = lines.first {
                cursor.isUserConversation = isUserConversationFirstLine(first)
            }
            cursors[convID] = cursor

            guard includeSubagents || cursor.isUserConversation == true else {
                continue
            }

            // 如果是启动后首次发现的旧对话（例如超过 recentLimit，或用户切换过去时才被纳入扫描），
            // 且文件最后修改时间已经超过 3 秒前，直接将其历史消息当作基线跳过，避免切过去瞬间自动朗读旧的最后一条。
            let skipAsHistoricalBaseline = isNewFile && Date().timeIntervalSince(mtime) > 3.0

            for line in lines {
                if let input = parseUserInputEvent(line: line), input.stepIndex > 0 {
                    let prev = lastInteractiveInputAt[convID] ?? 0
                    if input.timestamp > prev {
                        lastInteractiveInputAt[convID] = input.timestamp
                    }
                }
                guard let reply = parseModelReply(line: line, conversationID: convID, includeProgress: includeProgress) else { continue }
                let key = "\(reply.conversationID):\(reply.stepIndex):\(digest(reply.text))"
                if deliveredKeys.insert(key).inserted && !skipAsHistoricalBaseline {
                    newlyParsed.append(reply)
                }
            }
        }

        let effectiveActiveID = resolveActiveID?(lastInteractiveInputAt) ?? activeConversationID
        return newlyParsed.filter { effectiveActiveID == nil || $0.conversationID == effectiveActiveID }
    }
}

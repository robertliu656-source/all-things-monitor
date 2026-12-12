import Foundation
import CryptoKit

func digest(_ text: String) -> String {
    let normalized = text.split(whereSeparator: { $0.isWhitespace }).joined()
    return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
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

private func trkIsASCIIAlphaNumOrDecimal(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    let v = scalar.value
    if (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v) { return true }
    return ch == "." || ch == "_" || ch == "%"
}

private func trkIsASCIIDigit(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    return (48...57).contains(scalar.value)
}

private func trkFindNaturalSplitIndex(in text: Substring, limit: Int) -> Substring.Index {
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
            let prevIsDigit = idx > text.startIndex && trkIsASCIIDigit(text[text.index(before: idx)])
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
            let prevIsDigit = idx > text.startIndex && trkIsASCIIDigit(text[text.index(before: idx)])
            let nextIdx = text.index(after: idx)
            let nextIsDigit = nextIdx < text.endIndex && trkIsASCIIDigit(text[nextIdx])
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

    if endIdx < text.endIndex && trkIsASCIIAlphaNumOrDecimal(text[endIdx]) {
        var back = endIdx
        var steps = 0
        while back > text.startIndex && steps < 20 && trkIsASCIIAlphaNumOrDecimal(text[text.index(before: back)]) {
            back = text.index(before: back)
            steps += 1
        }
        if back > text.startIndex && text.distance(from: text.startIndex, to: back) >= minClausePos {
            return back
        }
    }
    return endIdx
}

func splitSegments(_ text: String, maxChars: Int = 220) -> [String] {
    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return [] }
    let limit = max(40, maxChars)
    guard cleaned.count > limit else { return [cleaned] }

    var result = [String]()
    var remaining = cleaned[...]
    while !remaining.isEmpty {
        if remaining.count <= limit {
            let piece = String(remaining).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { result.append(piece) }
            break
        }
        let splitIdx = trkFindNaturalSplitIndex(in: remaining, limit: limit)
        let piece = String(remaining[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty { result.append(piece) }
        remaining = remaining[splitIdx...].drop(while: { $0.isWhitespace })
    }
    return result
}

struct CapturedReply: Equatable {
    let text: String
    let ordinal: Int
    let complete: Bool
}

struct ReplyTracker {
    var settleSeconds: TimeInterval = 0.5
    private(set) var context: String = ""
    private(set) var initialized: Bool = false
    private var deliveredKey: String?
    private var deliveredFingerprint: String?
    private var awaiting: Bool = false
    private var candidateKey: String?
    private var candidateSince: Date = .distantPast
    private var seenFingerprints = Set<String>()

    mutating func resetPending() {
        candidateKey = nil
    }

    mutating func renameContext(to newTitle: String) {
        context = newTitle
        initialized = true
    }

    mutating func markCurrentDelivered(title: String, reply: CapturedReply) {
        let trimmed = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        context = title
        initialized = true
        candidateKey = nil
        guard !trimmed.isEmpty else { return }
        let fp = digest(sanitizeForSpeech(trimmed))
        if reply.complete {
            deliveredKey = "\(reply.ordinal):\(fp)"
            deliveredFingerprint = fp
            seenFingerprints.insert(fp)
            awaiting = false
        }
    }

    mutating func markExternalDelivered(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        seenFingerprints.insert(digest(sanitizeForSpeech(trimmed)))
    }

    mutating func observe(title: String, reply: CapturedReply, now: Date) -> String? {
        let trimmed = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fp = trimmed.isEmpty ? "" : digest(sanitizeForSpeech(trimmed))
        let key = trimmed.isEmpty ? nil : "\(reply.ordinal):\(fp)"
        let ready = !trimmed.isEmpty && reply.complete

        if !initialized || context != title {
            context = title
            initialized = true
            candidateKey = nil
            if ready {
                deliveredKey = key
                deliveredFingerprint = fp
                seenFingerprints.insert(fp)
                awaiting = false
            } else {
                deliveredKey = nil
                deliveredFingerprint = nil
                awaiting = true
            }
            return nil
        }

        if !ready {
            awaiting = true
            candidateKey = nil
            return nil
        }

        guard let currentKey = key else { return nil }

        if deliveredKey == currentKey {
            candidateKey = nil
            awaiting = false
            return nil
        }

        if !awaiting, deliveredFingerprint == fp {
            deliveredKey = currentKey
            candidateKey = nil
            return nil
        }

        if seenFingerprints.contains(fp) {
            deliveredKey = currentKey
            deliveredFingerprint = fp
            candidateKey = nil
            awaiting = false
            return nil
        }

        if candidateKey != currentKey {
            candidateKey = currentKey
            candidateSince = now
            return nil
        }

        guard now.timeIntervalSince(candidateSince) >= settleSeconds else {
            return nil
        }

        deliveredKey = currentKey
        deliveredFingerprint = fp
        seenFingerprints.insert(fp)
        candidateKey = nil
        awaiting = false
        return trimmed
    }
}

struct RolloutReply: Equatable {
    let fileName: String
    let phase: String
    let text: String
}

func parseCodexRolloutLine(_ line: String, fileName: String) -> RolloutReply? {
    guard let data = line.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          (obj["type"] as? String) == "response_item",
          let payload = obj["payload"] as? [String: Any],
          (payload["type"] as? String) == "message",
          (payload["role"] as? String) == "assistant",
          let contentItems = payload["content"] as? [[String: Any]] else {
        return nil
    }

    var parts = [String]()
    for item in contentItems {
        guard (item["type"] as? String) == "output_text",
              let text = item["text"] as? String else { continue }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("::browser-complete{") {
            continue
        }
        parts.append(trimmed)
    }

    let joined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !joined.isEmpty else { return nil }
    let phase = payload["phase"] as? String ?? "final_answer"
    return RolloutReply(fileName: fileName, phase: phase, text: joined)
}

struct RolloutCursor {
    var offset: UInt64 = 0
    var remainder = Data()
}

final class CodexRolloutWatcher {
    let sessionsDir: URL
    let recentLimit: Int

    private var cursors = [String: RolloutCursor]()
    private var deliveredKeys = Set<String>()
    private var cachedFiles = [(path: String, url: URL, mtime: Date)]()
    private var lastDiscovery = Date.distantPast
    private(set) var initialized = false
    private(set) var latestReply: RolloutReply?

    init(sessionsDir: URL, recentLimit: Int = 16) {
        self.sessionsDir = sessionsDir
        self.recentLimit = max(1, recentLimit)
    }

    private func discoverRecentFiles(force: Bool = false) -> [(path: String, url: URL, mtime: Date)] {
        let now = Date()
        if !force, !cachedFiles.isEmpty, now.timeIntervalSince(lastDiscovery) < 3.0 {
            return cachedFiles
        }
        lastDiscovery = now
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsDir.path),
              let enumerator = fm.enumerator(
                at: sessionsDir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        var found = [(String, URL, Date)]()
        for case let url as URL in enumerator {
            guard url.pathExtension == "jsonl",
                  url.lastPathComponent.hasPrefix("rollout-"),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let mtime = values.contentModificationDate else {
                continue
            }
            found.append((url.path, url, mtime))
        }

        found.sort { $0.2 > $1.2 }
        if found.count > recentLimit {
            cachedFiles = Array(found.prefix(recentLimit))
        } else {
            cachedFiles = found
        }
        return cachedFiles
    }

    private func readLines(from url: URL, cursor: inout RolloutCursor) -> [String] {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? UInt64 else {
            return []
        }
        if fileSize < cursor.offset {
            cursor.offset = 0
            cursor.remainder.removeAll(keepingCapacity: true)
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

    private func readTailLines(from url: URL, maxBytes: UInt64 = 131_072) -> (lines: [String], fileSize: UInt64) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? UInt64,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return ([], 0)
        }
        defer { try? handle.close() }
        let startOffset = fileSize > maxBytes ? (fileSize - maxBytes) : 0
        do {
            try handle.seek(toOffset: startOffset)
            let data = try handle.readToEnd() ?? Data()
            var text = String(data: data, encoding: .utf8) ?? ""
            if startOffset > 0, let firstNL = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNL)...])
            }
            return (text.components(separatedBy: .newlines), fileSize)
        } catch {
            return ([], fileSize)
        }
    }

    private func bootstrap() {
        let files = discoverRecentFiles()
        for (idx, item) in files.enumerated() {
            if idx == 0 {
                let (lines, fileSize) = readTailLines(from: item.url)
                cursors[item.path] = RolloutCursor(offset: fileSize, remainder: Data())
                for line in lines.reversed() {
                    if let reply = parseCodexRolloutLine(line, fileName: item.url.lastPathComponent) {
                        deliveredKeys.insert("\(item.url.lastPathComponent):\(digest(reply.text))")
                        latestReply = reply
                        break
                    }
                }
            } else if let attrs = try? FileManager.default.attributesOfItem(atPath: item.url.path),
                      let fileSize = attrs[.size] as? UInt64 {
                cursors[item.path] = RolloutCursor(offset: fileSize, remainder: Data())
            }
        }
        initialized = true
    }

    func poll() -> [RolloutReply] {
        if !initialized {
            bootstrap()
            return []
        }

        let files = discoverRecentFiles()
        var newReplies = [RolloutReply]()

        for item in files {
            var cursor = cursors[item.path] ?? RolloutCursor()
            let lines = readLines(from: item.url, cursor: &cursor)
            cursors[item.path] = cursor

            for line in lines {
                guard let reply = parseCodexRolloutLine(line, fileName: item.url.lastPathComponent) else { continue }
                let key = "\(item.url.lastPathComponent):\(digest(reply.text))"
                if deliveredKeys.insert(key).inserted {
                    latestReply = reply
                    newReplies.append(reply)
                }
            }
        }

        return newReplies
    }
}

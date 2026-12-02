import Foundation
import CryptoKit

func captionDigest(_ text: String) -> String {
    let normalized = text.split(whereSeparator: { $0.isWhitespace }).joined()
    return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
}

private func isCJKOrFullWidthPunctuation(_ scalar: UnicodeScalar) -> Bool {
    switch scalar.value {
    case 0x3000...0x303F, // CJK 标点
         0x3400...0x4DBF, // CJK 扩展 A
         0x4E00...0x9FFF, // CJK 基本汉字
         0xF900...0xFAFF, // CJK 兼容汉字
         0xFF00...0xFFEF: // 全角标点与字符
        return true
    default:
        return false
    }
}

/// 智能拼接多个字幕片段：中文/全角标点之间不插多余空格，英文单词之间保留单个空格。
func joinCaptionSegments(_ segments: [String]) -> String {
    let cleaned = segments
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    var deduped = [String]()
    for seg in cleaned {
        if deduped.last != seg {
            deduped.append(seg)
        }
    }
    var result = ""
    for seg in deduped {
        if result.isEmpty {
            result = seg
            continue
        }
        let prevLast = result.unicodeScalars.last
        let nextFirst = seg.unicodeScalars.first
        if let a = prevLast, let b = nextFirst,
           isCJKOrFullWidthPunctuation(a) || isCJKOrFullWidthPunctuation(b) {
            result += seg
        } else {
            result += " " + seg
        }
    }
    return result
}

func normalizeCaption(_ raw: String) -> String {
    let lines = raw.components(separatedBy: .newlines).map { line -> String in
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        // 清理电视/直播字幕常见的说话人切换前缀（>> / >>>）和音符符号
        while s.hasPrefix(">") || s.hasPrefix("♪") {
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        return s
    }
    return joinCaptionSegments(lines)
}

private func isOnlyPunctuationOrSymbols(_ text: String) -> Bool {
    let meaningful = text.unicodeScalars.contains { scalar in
        CharacterSet.alphanumerics.contains(scalar) || isCJKOrFullWidthPunctuation(scalar) && !(0x3000...0x303F).contains(scalar.value) && !(0xFF00...0xFFEF).contains(scalar.value)
    }
    return !meaningful
}

private func characterOverlapRatio(_ a: String, _ b: String) -> Double {
    let setA = Set(a.filter { !$0.isWhitespace })
    let setB = Set(b.filter { !$0.isWhitespace })
    guard !setA.isEmpty, !setB.isEmpty else { return 0 }
    let intersection = setA.intersection(setB).count
    return Double(intersection) / Double(max(setA.count, setB.count))
}

/// 当字幕滚动或自动翻译微调更新时，提取相对于上一条已读字幕的新增部分，避免重复朗读前面已读内容。
func extractCaptionDelta(previous: String, current: String) -> String {
    let prev = normalizeCaption(previous)
    let curr = normalizeCaption(current)
    guard !curr.isEmpty else { return "" }
    guard !prev.isEmpty else { return curr }
    if curr == prev { return "" }
    if curr.hasPrefix(prev) {
        return String(curr.dropFirst(prev.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    // 若当前字幕完全是上一条的子串（例如旧行刚滚出），不重复读
    if prev.contains(curr) {
        return ""
    }

    let prevChars = Array(prev)
    let currChars = Array(curr)
    let maxOverlap = min(prevChars.count, currChars.count)

    // 1. 检查标准滚动重叠：prev 的后缀 == curr 的前缀（至少 3 个字符）
    if maxOverlap >= 3 {
        for len in stride(from: maxOverlap, through: 3, by: -1) {
            if Array(prevChars[(prevChars.count - len)...]) == Array(currChars[0..<len]) {
                return String(currChars[len...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    // 2. 检查 prev 尾部锚点是否出现在 curr 中间（适配两行滚动 + 自动翻译微调开头）
    if prevChars.count >= 4 {
        let anchorLen = min(prevChars.count, 8)
        for len in stride(from: anchorLen, through: 4, by: -1) {
            let suffix = String(prevChars[(prevChars.count - len)...])
            if let range = curr.range(of: suffix, options: .backwards) {
                return String(curr[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    // 3. 检查共同前缀（适配自动翻译原地改写后半句，避免从头重读整句）
    var commonPrefix = 0
    while commonPrefix < maxOverlap && prevChars[commonPrefix] == currChars[commonPrefix] {
        commonPrefix += 1
    }
    if commonPrefix >= 4 {
        let tail = String(currChars[commonPrefix...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if tail.count <= 2 && currChars.count <= prevChars.count + 2 {
            return ""
        }
        return tail
    }

    // 4. 若只是自动翻译对同一句做了同义微调且长度几乎没增加，跳过避免重复刷屏
    if currChars.count <= prevChars.count + 3 && characterOverlapRatio(prev, curr) >= 0.72 {
        return ""
    }

    return curr
}

struct CaptionEntry: Equatable {
    let text: String
    let timestamp: Date
}

struct CaptionTracker {
    var settleSeconds: TimeInterval = 0.30
    var maxStreamWaitSeconds: TimeInterval = 0.90
    var maxStreamChars: Int = 16
    var maxHistory: Int = 6
    var recentFallbackWindow: TimeInterval = 30.0

    private(set) var liveText: String = ""
    private(set) var history: [CaptionEntry] = []
    private var lastSpokenLive: String = ""
    private var lastObservedCleaned: String = ""
    private var lastChangeAt: Date = .distantPast
    private var pendingDeltaStart: Date?

    private let clausePunctuations = Set<Character>(["，", "。", "！", "？", "；", ",", ".", "!", "?", ";"])

    mutating func resetForVideoChange() {
        liveText = ""
        history.removeAll()
        lastSpokenLive = ""
        lastObservedCleaned = ""
        lastChangeAt = .distantPast
        pendingDeltaStart = nil
    }

    /// 记录一次采集到的实时字幕；当 liveFollowEnabled 为 true 时，兼顾整句字幕与逐词滚动字幕，低延迟返回应播报的新增片段。
    mutating func observe(_ rawText: String, now: Date, liveFollowEnabled: Bool) -> String? {
        let cleaned = normalizeCaption(rawText)
        let changed = cleaned != lastObservedCleaned
        if changed {
            lastObservedCleaned = cleaned
            lastChangeAt = now
        }
        liveText = cleaned

        if !cleaned.isEmpty {
            if let last = history.last {
                if last.text == cleaned || cleaned.hasPrefix(last.text) {
                    history[history.count - 1] = CaptionEntry(text: cleaned, timestamp: now)
                } else {
                    history.append(CaptionEntry(text: cleaned, timestamp: now))
                    if history.count > maxHistory {
                        history.removeFirst(history.count - maxHistory)
                    }
                }
            } else {
                history.append(CaptionEntry(text: cleaned, timestamp: now))
            }
        }

        guard liveFollowEnabled else {
            pendingDeltaStart = nil
            return nil
        }

        guard !cleaned.isEmpty else {
            pendingDeltaStart = nil
            return nil
        }

        let delta = extractCaptionDelta(previous: lastSpokenLive, current: cleaned)
        guard !delta.isEmpty, !isOnlyPunctuationOrSymbols(delta) else {
            if !delta.isEmpty {
                lastSpokenLive = cleaned
            }
            pendingDeltaStart = nil
            return nil
        }

        if pendingDeltaStart == nil {
            pendingDeltaStart = now
        }
        let waitedSinceFirst = now.timeIntervalSince(pendingDeltaStart ?? now)
        let quietFor = now.timeIntervalSince(lastChangeAt)

        // 1. 标点分句直出：逐词滚动字幕只要出现逗号/句号等标点且本段已有至少 4 个字，立刻先读标点前的小句
        if let lastPunctIdx = delta.lastIndex(where: { clausePunctuations.contains($0) }) {
            let nextIdx = delta.index(after: lastPunctIdx)
            let clause = String(delta[..<nextIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            if clause.count >= 4 {
                let remainder = String(delta[nextIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if remainder.isEmpty {
                    lastSpokenLive = cleaned
                    pendingDeltaStart = nil
                } else {
                    let dropCount = delta.distance(from: nextIdx, to: delta.endIndex)
                    lastSpokenLive = String(cleaned.dropLast(dropCount))
                    pendingDeltaStart = now
                }
                return clause
            }
        }

        // 2. 逐词滚动兜底：超过最大等待时间（0.9s）或攒够字数（16 字），不等停顿直接先读当前段
        if (waitedSinceFirst >= maxStreamWaitSeconds && delta.count >= 3) || delta.count >= maxStreamChars {
            lastSpokenLive = cleaned
            pendingDeltaStart = nil
            return delta
        }

        // 3. 整句字幕或自然换气：常规片段稳定满 settleSeconds（0.30s）立刻读；极短 1-2 字碎片多等至 0.65s 避免刷屏打断
        let neededQuiet = delta.count <= 2 ? max(settleSeconds, 0.65) : settleSeconds
        if quietFor >= neededQuiet {
            lastSpokenLive = cleaned
            pendingDeltaStart = nil
            return delta
        }

        return nil
    }

    mutating func markLiveFollowBaseline() {
        lastSpokenLive = liveText
        pendingDeltaStart = nil
    }

    /// 按需即读：优先返回当前屏幕字幕；若刚切过空档，回退到最近 30 秒内的最新字幕。
    func currentCaptionForRead(now: Date) -> String? {
        if !liveText.isEmpty {
            return liveText
        }
        if let last = history.last, now.timeIntervalSince(last.timestamp) <= recentFallbackWindow {
            return last.text
        }
        return nil
    }

    /// 双击读上下文：合并最近 2~3 条不重复的字幕，帮助补全整句意思。
    func recentContextForRead(now: Date, maxEntries: Int = 3) -> String? {
        let valid = history.filter { now.timeIntervalSince($0.timestamp) <= 60.0 }
        guard !valid.isEmpty else { return nil }
        let slice = Array(valid.suffix(maxEntries))
        var merged = ""
        for entry in slice {
            if merged.isEmpty {
                merged = entry.text
            } else {
                let delta = extractCaptionDelta(previous: merged, current: entry.text)
                if !delta.isEmpty {
                    merged = joinCaptionSegments([merged, delta])
                }
            }
        }
        return merged.isEmpty ? nil : merged
    }
}

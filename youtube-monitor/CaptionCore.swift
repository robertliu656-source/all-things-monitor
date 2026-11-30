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
    let lines = raw.components(separatedBy: .newlines)
    return joinCaptionSegments(lines)
}

/// 当字幕滚动更新时，提取相对于上一条已读字幕的新增部分，避免重复朗读前面已读内容。
func extractCaptionDelta(previous: String, current: String) -> String {
    let prev = normalizeCaption(previous)
    let curr = normalizeCaption(current)
    guard !curr.isEmpty else { return "" }
    guard !prev.isEmpty else { return curr }
    if curr == prev { return "" }
    if curr.hasPrefix(prev) {
        return String(curr.dropFirst(prev.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // 检查滚动字幕重叠：prev 的后缀 == curr 的前缀（至少 3 个字符）
    let prevChars = Array(prev)
    let currChars = Array(curr)
    let maxOverlap = min(prevChars.count, currChars.count)
    if maxOverlap >= 3 {
        for len in stride(from: maxOverlap, through: 3, by: -1) {
            if Array(prevChars[(prevChars.count - len)...]) == Array(currChars[0..<len]) {
                let tail = String(currChars[len...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return tail
            }
        }
    }
    return curr
}

struct CaptionEntry: Equatable {
    let text: String
    let timestamp: Date
}

struct CaptionTracker {
    var settleSeconds: TimeInterval = 0.35
    var maxStreamWaitSeconds: TimeInterval = 1.2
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
        guard !delta.isEmpty else {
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

        // 2. 逐词滚动兜底：超过最大等待时间（1.2s）或攒够字数（16 字），不等停顿直接先读当前段
        if (waitedSinceFirst >= maxStreamWaitSeconds && delta.count >= 4) || delta.count >= maxStreamChars {
            lastSpokenLive = cleaned
            pendingDeltaStart = nil
            return delta
        }

        // 3. 整句字幕或自然换气：文本稳定满 settleSeconds（0.35s）立刻读出
        if quietFor >= settleSeconds {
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

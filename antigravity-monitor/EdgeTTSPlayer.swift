import Cocoa
import AVFoundation

enum TTSEngine: String {
    case edge
    case system
}

struct EdgeTTSConfig {
    var engine: TTSEngine = .system
    var edgeVoice: String = "zh-CN-YunxiNeural"
    var edgeRate: String = "+75%"
    var edgeVolume: String = "+0%"
    var edgeTimeoutSeconds: TimeInterval = 3.0
    var edgePythonPath: String = ""
    var systemVoiceQuery: String = "system"
    var systemWPM: Float = 700
    var volume: Float = 1.0
    var systemVolume: Float? = nil
    var hybridFastStart: Bool = false
    var cacheSubdirName: String = "antigravity-monitor-tts"
}

private func isASCIIAlphaNumOrDecimal(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    let v = scalar.value
    if (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v) { return true }
    return ch == "." || ch == "_" || ch == "%"
}

private func isASCIIDigit(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    return (48...57).contains(scalar.value)
}

private func findNaturalSplitIndex(in text: Substring, limit: Int) -> Substring.Index {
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

    // 1. Sentence-ending punctuation or newline (never split decimal points like 6.3 / 17.25 or list numbers like 1. )
    let strongEnds: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "…", "\n"]
    var idx = window.endIndex
    while idx > window.startIndex {
        idx = window.index(before: idx)
        let ch = window[idx]
        var isBoundary = strongEnds.contains(ch)
        if ch == "." {
            let prevIsDigit = idx > text.startIndex && isASCIIDigit(text[text.index(before: idx)])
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

    // 2. Clause-level punctuation (never split commas/colons inside numbers like 1,200 or 14:53)
    let clauseEnds: Set<Character> = ["，", ",", "、", "：", ":"]
    idx = window.endIndex
    while idx > window.startIndex {
        idx = window.index(before: idx)
        let ch = window[idx]
        guard clauseEnds.contains(ch) else { continue }
        if ch == "," || ch == ":" {
            let prevIsDigit = idx > text.startIndex && isASCIIDigit(text[text.index(before: idx)])
            let nextIdx = text.index(after: idx)
            let nextIsDigit = nextIdx < text.endIndex && isASCIIDigit(text[nextIdx])
            if prevIsDigit && nextIsDigit { continue }
        }
        let after = includeTrailingClosing(after: text.index(after: idx))
        if text.distance(from: text.startIndex, to: after) >= minClausePos {
            return after
        }
    }

    // 3. Whitespace boundary
    if let lastSpace = window.lastIndex(where: { $0.isWhitespace }) {
        let after = text.index(after: lastSpace)
        if text.distance(from: text.startIndex, to: after) >= minClausePos {
            return after
        }
    }

    // 4. Fallback: avoid tearing an ASCII word or decimal number (e.g., 17.25%) in half
    if endIdx < text.endIndex && isASCIIAlphaNumOrDecimal(text[endIdx]) {
        var back = endIdx
        var steps = 0
        while back > text.startIndex && steps < 20 && isASCIIAlphaNumOrDecimal(text[text.index(before: back)]) {
            back = text.index(before: back)
            steps += 1
        }
        if back > text.startIndex && text.distance(from: text.startIndex, to: back) >= minClausePos {
            return back
        }
    }
    return endIdx
}

func splitSpeechSegments(_ text: String, maxChars: Int = 240, firstMaxChars: Int? = 95) -> [String] {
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
        let splitIdx = findNaturalSplitIndex(in: remaining, limit: limit)
        let piece = String(remaining[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty { result.append(piece) }
        remaining = remaining[splitIdx...].drop(while: { $0.isWhitespace })
    }
    return result
}

final class HybridSpeechEngine: NSObject, NSSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private let synth = NSSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var config: EdgeTTSConfig
    private let logger: (String) -> Void
    var onStateChanged: (() -> Void)?
    var onAllFinished: (() -> Void)?

    private var workerProcess: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var nextRequestID = 0
    private var workerAvailable = false

    private var generation = 0
    private var segments = [String]()
    private var currentIndex = 0
    private var readyFiles = [Int: URL]()
    private var requestedIndices = Set<Int>()
    private var failedIndices = Set<Int>()
    private var requestStartTimes = [Int: Date]()
    private var waitingForEdgeIndex: Int?
    private var fallbackTimer: Timer?
    private var activeTempFile: URL?
    private var paused = false

    private let cacheDir: URL

    init(config: EdgeTTSConfig, logger: @escaping (String) -> Void) {
        self.config = config
        self.logger = logger
        self.cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(config.cacheSubdirName, isDirectory: true)
        super.init()

        configureSystemSynth()
        prepareCacheDir()
        if config.engine == .edge {
            startWorkerIfNeeded()
        }
    }

    var currentEngine: TTSEngine {
        config.engine
    }

    func setEngine(_ engine: TTSEngine) {
        config.engine = engine
        if engine == .edge {
            startWorkerIfNeeded()
        }
        logger("tts_engine=\(engine.rawValue)")
        onStateChanged?()
    }

    var isSpeaking: Bool {
        if audioPlayer?.isPlaying == true { return true }
        if synth.isSpeaking { return true }
        if waitingForEdgeIndex != nil && !paused { return true }
        return false
    }

    var remainingCount: Int {
        max(0, segments.count - currentIndex)
    }

    private func configureSystemSynth() {
        let voiceQuery = config.systemVoiceQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !voiceQuery.isEmpty && voiceQuery.lowercased() != "system" {
            let matchedVoice = NSSpeechSynthesizer.availableVoices.first {
                (NSSpeechSynthesizer.attributes(forVoice: $0)[.name] as? String ?? "")
                    .localizedCaseInsensitiveContains(voiceQuery)
            }
            if let voice = matchedVoice {
                synth.setVoice(voice)
            }
        }
        synth.rate = config.systemWPM
        synth.volume = config.systemVolume ?? config.volume
        synth.delegate = self
    }

    private func prepareCacheDir() {
        let fm = FileManager.default
        try? fm.removeItem(at: cacheDir)
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    private func resolvePythonPath() -> String? {
        let fm = FileManager.default
        var candidates = [String]()
        if !config.edgePythonPath.isEmpty {
            candidates.append(config.edgePythonPath)
        }
        let home = fm.homeDirectoryForCurrentUser.path
        candidates.append("\(home)/Library/Application Support/OpenClose/Antigravity Monitor/.venv/bin/python")
        candidates.append("\(home)/Library/Application Support/OpenClose/VoiceTube/.venv/bin/python")
        candidates.append("/opt/homebrew/bin/python3")
        candidates.append("/usr/local/bin/python3")
        candidates.append("/usr/bin/python3")
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private func resolveWorkerScriptPath() -> String? {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("edge_tts_worker.py").path,
           fm.fileExists(atPath: bundled) {
            return bundled
        }
        let fallback = fm.homeDirectoryForCurrentUser.path + "/OpenClose/all-things-monitor/antigravity-monitor/edge_tts_worker.py"
        if fm.fileExists(atPath: fallback) {
            return fallback
        }
        return nil
    }

    @discardableResult
    private func startWorkerIfNeeded() -> Bool {
        if let proc = workerProcess, proc.isRunning {
            return workerAvailable
        }
        guard let pythonPath = resolvePythonPath(),
              let scriptPath = resolveWorkerScriptPath() else {
            workerAvailable = false
            logger("edge_worker_unavailable reason=missing_python_or_script")
            return false
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = ["-u", scriptPath]

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        stdoutBuffer.removeAll(keepingCapacity: true)
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async {
                self?.handleWorkerStdout(data)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                DispatchQueue.main.async {
                    self?.logger("edge_worker_stderr \(text.prefix(160))")
                }
            }
        }
        proc.terminationHandler = { [weak self] p in
            DispatchQueue.main.async {
                self?.workerAvailable = false
                self?.workerProcess = nil
                self?.stdinHandle = nil
                self?.logger("edge_worker_exited status=\(p.terminationStatus)")
            }
        }

        do {
            try proc.run()
            workerProcess = proc
            stdinHandle = inPipe.fileHandleForWriting
            workerAvailable = true
            logger("edge_worker_started python=\(pythonPath)")
            return true
        } catch {
            workerAvailable = false
            logger("edge_worker_start_failed error=\(error.localizedDescription)")
            return false
        }
    }

    private func handleWorkerStdout(_ data: Data) {
        stdoutBuffer.append(data)
        while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer[..<nl]
            stdoutBuffer.removeSubrange(...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any] else {
                continue
            }
            if (obj["type"] as? String) == "ready" {
                logger("edge_worker_ready=true")
                continue
            }
            guard let gen = obj["gen"] as? Int,
                  let idx = obj["index"] as? Int else {
                continue
            }
            let ok = obj["ok"] as? Bool ?? false
            let outPath = obj["out"] as? String

            if gen != generation {
                if let outPath {
                    try? FileManager.default.removeItem(atPath: outPath)
                }
                continue
            }

            if ok, let outPath {
                let url = URL(fileURLWithPath: outPath)
                if idx < currentIndex || (idx == currentIndex && waitingForEdgeIndex != idx) {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                readyFiles[idx] = url
                if waitingForEdgeIndex == idx {
                    waitingForEdgeIndex = nil
                    fallbackTimer?.invalidate()
                    fallbackTimer = nil
                    if !paused {
                        playEdgeFile(url, index: idx)
                    }
                }
            } else {
                failedIndices.insert(idx)
                let err = obj["error"] as? String ?? "unknown"
                logger("edge_synth_failed index=\(idx) error=\(err.prefix(120))")
                if waitingForEdgeIndex == idx {
                    waitingForEdgeIndex = nil
                    fallbackTimer?.invalidate()
                    fallbackTimer = nil
                    if !paused {
                        speakWithSystemFallback(index: idx, reason: "error")
                    }
                }
            }
        }
    }

    private func requestEdgeSynthesis(index: Int) {
        guard index < segments.count,
              !requestedIndices.contains(index),
              !failedIndices.contains(index),
              readyFiles[index] == nil else {
            return
        }
        guard startWorkerIfNeeded(), let stdin = stdinHandle else {
            failedIndices.insert(index)
            return
        }

        requestedIndices.insert(index)
        requestStartTimes[index] = Date()
        nextRequestID += 1
        let outURL = cacheDir.appendingPathComponent("seg_\(generation)_\(index).mp3")
        let payload: [String: Any] = [
            "id": nextRequestID,
            "gen": generation,
            "index": index,
            "text": segments[index],
            "voice": config.edgeVoice,
            "rate": config.edgeRate,
            "volume": config.edgeVolume,
            "out": outURL.path,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           var line = String(data: data, encoding: .utf8) {
            line.append("\n")
            stdin.write(Data(line.utf8))
        }
    }

private func hasSpeakableContent(_ s: String) -> Bool {
    for scalar in s.unicodeScalars {
        if CharacterSet.alphanumerics.contains(scalar) { return true }
        let v = scalar.value
        if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) { return true }
    }
    return false
}

    func play(segments newSegments: [String]) {
        let filtered = newSegments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && hasSpeakableContent($0) }
        stop()
        guard !filtered.isEmpty else { return }
        paused = false
        segments = filtered
        currentIndex = 0
        advancePlayback()
    }

    func enqueue(segments newSegments: [String]) {
        let filtered = newSegments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && hasSpeakableContent($0) }
        guard !filtered.isEmpty else { return }
        if !isSpeaking && segments.isEmpty {
            play(segments: filtered)
            return
        }
        segments.append(contentsOf: filtered)
        if config.engine == .edge && !paused {
            if currentIndex + 1 < segments.count {
                requestEdgeSynthesis(index: currentIndex + 1)
            }
            if currentIndex + 2 < segments.count {
                requestEdgeSynthesis(index: currentIndex + 2)
            }
        }
        onStateChanged?()
    }

    func stop() {
        generation += 1
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        waitingForEdgeIndex = nil

        audioPlayer?.stop()
        audioPlayer = nil
        cleanupActiveTempFile()

        if synth.isSpeaking {
            synth.stopSpeaking()
        }

        for (_, url) in readyFiles {
            try? FileManager.default.removeItem(at: url)
        }
        readyFiles.removeAll()
        requestedIndices.removeAll()
        failedIndices.removeAll()
        requestStartTimes.removeAll()
        segments.removeAll()
        currentIndex = 0
        onStateChanged?()
    }

    func pause() {
        paused = true
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        if let player = audioPlayer, player.isPlaying {
            player.pause()
        }
        if synth.isSpeaking {
            synth.pauseSpeaking(at: .immediateBoundary)
        }
        onStateChanged?()
    }

    func resume() {
        paused = false
        if let player = audioPlayer {
            player.play()
            onStateChanged?()
            return
        }
        if synth.isSpeaking {
            synth.continueSpeaking()
            onStateChanged?()
            return
        }
        if currentIndex < segments.count {
            waitingForEdgeIndex = nil
            advancePlayback()
        }
        onStateChanged?()
    }

    func skipCurrent() {
        guard currentIndex < segments.count else { return }
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        waitingForEdgeIndex = nil

        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
            cleanupActiveTempFile()
        }
        if synth.isSpeaking {
            synth.stopSpeaking()
        }
        currentIndex += 1
        if !paused {
            advancePlayback()
        }
        onStateChanged?()
    }

    func shutdown() {
        stop()
        if let stdin = stdinHandle {
            stdin.write(Data("{\"type\":\"quit\"}\n".utf8))
            try? stdin.close()
        }
        workerProcess?.terminate()
        workerProcess = nil
        try? FileManager.default.removeItem(at: cacheDir)
    }

    private func cleanupActiveTempFile() {
        if let file = activeTempFile {
            try? FileManager.default.removeItem(at: file)
            activeTempFile = nil
        }
    }

    private func advancePlayback() {
        guard !paused else { return }
        guard currentIndex < segments.count else {
            segments.removeAll()
            currentIndex = 0
            onStateChanged?()
            onAllFinished?()
            return
        }

        if config.engine == .system {
            speakWithSystem(index: currentIndex, isFallback: false)
            return
        }

        // 接力极速起播：第 0 段若尚未缓存云希音频，立刻用本地语音零延迟开口，
        // 同时后台并行预取第 1、2 段云希音频，从第 2 段起无缝接力到云希。
        if config.hybridFastStart && currentIndex == 0 && readyFiles[currentIndex] == nil {
            if currentIndex + 1 < segments.count {
                requestEdgeSynthesis(index: currentIndex + 1)
            }
            if currentIndex + 2 < segments.count {
                requestEdgeSynthesis(index: currentIndex + 2)
            }
            logger("system_fast_start index=0 chars=\(segments[0].count)")
            speakWithSystem(index: 0, isFallback: true)
            return
        }

        // Prefetch current and next segments
        requestEdgeSynthesis(index: currentIndex)
        if currentIndex + 1 < segments.count {
            requestEdgeSynthesis(index: currentIndex + 1)
        }
        if currentIndex + 2 < segments.count {
            requestEdgeSynthesis(index: currentIndex + 2)
        }

        if let readyURL = readyFiles.removeValue(forKey: currentIndex) {
            playEdgeFile(readyURL, index: currentIndex)
            return
        }

        if failedIndices.contains(currentIndex) {
            speakWithSystemFallback(index: currentIndex, reason: "unavailable")
            return
        }

        // Wait up to edgeTimeoutSeconds (default 5.0s) for Yunxi before falling back
        let idx = currentIndex
        let gen = generation
        waitingForEdgeIndex = idx
        fallbackTimer?.invalidate()
        let timeout = max(1.0, config.edgeTimeoutSeconds)
        fallbackTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            guard let self else { return }
            guard self.generation == gen, self.waitingForEdgeIndex == idx, !self.paused else { return }
            self.waitingForEdgeIndex = nil
            self.speakWithSystemFallback(index: idx, reason: "timeout_\(String(format: "%.1f", timeout))s")
        }
        onStateChanged?()
    }

    private func playEdgeFile(_ url: URL, index: Int) {
        cleanupActiveTempFile()
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.volume = config.volume
            player.delegate = self
            player.prepareToPlay()
            let ok = player.play()
            if ok {
                audioPlayer = player
                activeTempFile = url
                let ms = requestStartTimes[index].map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
                logger("edge_play index=\(index) chars=\(segments[index].count) wait_ms=\(ms)")
                if index + 1 < segments.count {
                    requestEdgeSynthesis(index: index + 1)
                }
                onStateChanged?()
                return
            }
        } catch {
            logger("edge_audio_error index=\(index) error=\(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: url)
        speakWithSystemFallback(index: index, reason: "player_error")
    }

    private func speakWithSystemFallback(index: Int, reason: String) {
        logger("edge_fallback index=\(index) reason=\(reason)")
        speakWithSystem(index: index, isFallback: true)
    }

    private func speakWithSystem(index: Int, isFallback: Bool) {
        guard index < segments.count else { return }
        let text = segments[index]
        let accepted = synth.startSpeaking(text)
        logger("system_speech_start fallback=\(isFallback) accepted=\(accepted) chars=\(text.count)")
        onStateChanged?()
        if !accepted {
            currentIndex += 1
            DispatchQueue.main.async { self.advancePlayback() }
        }
    }

    // MARK: - AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        logger("edge_finish ok=\(flag)")
        audioPlayer = nil
        cleanupActiveTempFile()
        if flag && !paused {
            currentIndex += 1
            DispatchQueue.main.async { self.advancePlayback() }
        }
        onStateChanged?()
    }

    // MARK: - NSSpeechSynthesizerDelegate

    func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedSpeaking: Bool) {
        logger("system_speech_finish complete=\(finishedSpeaking)")
        if finishedSpeaking && !paused && currentIndex < segments.count {
            currentIndex += 1
            DispatchQueue.main.async { self.advancePlayback() }
        }
        onStateChanged?()
    }
}

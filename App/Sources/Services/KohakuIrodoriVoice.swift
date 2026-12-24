import Foundation
import AVFoundation
import Combine
import os

/// Reads Muse's finished chat replies aloud with the home irodori-cpu server
/// (OpenAI-compatible `POST /v1/audio/speech`, voice "kohaku").
///
/// This is an add-on only: a failure never disturbs the chat (the sentence
/// is skipped), but the outcome is recorded in `lastStatus` and the log so
/// the settings test button can show *why* nothing was heard instead of
/// failing completely silently. Sentences are synthesized one at a time; the next
/// sentence is fetched while the current one plays, so a long reply starts
/// speaking after the first short sentence instead of after the whole text.
///
/// All mutable state is confined to the main queue.
final class KohakuIrodoriVoice: NSObject, ObservableObject {
    static let shared = KohakuIrodoriVoice()

    private let logger = Logger(
        subsystem: "com.exrector.MuseGadgetLegacy", category: "irodoriVoice")

    /// Latest fetch/play outcome, shown under the settings test button.
    /// Updated on the main queue only.
    @Published private(set) var lastStatus = ""

    /// True while a settings test playback is fetching or playing, so the
    /// button can show progress and refuse re-taps. Main queue only.
    @Published private(set) var isTestRunning = false

    /// こはく電話: called once on the main queue when a reply has fully
    /// played (or every sentence failed), so the phone screen can show the
    /// outcome and listen for the next turn. Nil outside the phone screen.
    var onPlaybackFinished: (() -> Void)?

    /// こはく電話: while the phone screen is open the session is already
    /// `.playAndRecord` / `.voiceChat` for speech recognition. Switching an
    /// active session to `.playback` there fails with OSStatus 561017449
    /// (`!pri`, insufficient priority), so phone playback keeps the exact
    /// recognition category instead of switching. Normal chat readout
    /// leaves this off and keeps `.playback` / `.spokenAudio`.
    var usesPlayAndRecordForPlayback = false

    /// Chat-screen readout only. The phone screen always speaks; this
    /// separate key defaults OFF so existing installs go quiet in chat.
    static let chatReadoutKey = "kohakuIrodoriChatReadoutEnabled"
    static let endpointKey = "kohakuIrodoriEndpoint"
    static let defaultEndpoint = "http://192.168.3.101:8021"

    /// Long replies (reports, code walkthroughs) should not read for minutes.
    private static let maxSpokenCharacters = 2000
    private static let maxSentenceCharacters = 120

    /// Chat-screen readout (default OFF). Phone playback ignores this.
    var isChatReadoutEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.chatReadoutKey) as? Bool ?? false
    }

    var endpoint: String {
        let saved = UserDefaults.standard.string(forKey: Self.endpointKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? Self.defaultEndpoint : saved
    }

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // Synthesis on the home CPU server can take well over 15s for a
        // long sentence, especially on the default codec decoder.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 120
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// Bumped by `stop()` and by every new reply, so stale completions and
    /// player callbacks from an interrupted reply are ignored.
    private var generation = 0
    private var sentences: [String] = []
    private var nextToFetch = 0
    private var nextToPlay = 0
    private var fetchedAudio: [Int: Data] = [:]
    private var fetchInFlight = false
    /// Held so `stop()` / a newer reply can cancel the request instead of
    /// leaving it queued on the (single-threaded) home server.
    private var currentTask: URLSessionDataTask?
    /// Whether the current generation came from the settings test button.
    private var currentIsTest = false
    /// Fetch summary per sentence, so the playback-start status can keep
    /// the HTTP / size / elapsed details even with lookahead fetching.
    private var fetchSummaries: [Int: String] = [:]
    private var player: AVAudioPlayer?
    private var audioSessionActive = false

    /// Reply message IDs already spoken (or deliberately skipped, e.g. a
    /// live-call transcript), so a repeated `done` update never replays.
    private var handledIDs: [String] = []
    private var handledIDSet: Set<String> = []

    private override init() {
        super.init()
    }

    // MARK: - Public entry points

    /// Speaks a finished reply once. Safe to call for every `done` update.
    /// Returns whether playback actually started (false when the reply was
    /// already handled, readout is off, or there is nothing speakable), so
    /// the phone screen never waits forever for a finish that won't come.
    @discardableResult
    func speak(id: String, text: String) -> Bool {
        var accepted = false
        onMain { accepted = self.speakOnMain(id: id, text: text, isTest: false) }
        return accepted
    }

    /// Settings test button: same pipeline as a reply, but the button
    /// shows progress and the outcome lands in `lastStatus`.
    func speakTest() {
        onMain {
            _ = self.speakOnMain(
                id: "irodori-test-\(UUID().uuidString)",
                text: "たくみ、こはくだよ。聞こえてる？",
                isTest: true)
        }
    }

    @discardableResult
    private func speakOnMain(id: String, text: String, isTest: Bool) -> Bool {
        guard markHandledOnMain(id) else { return false }
        let spoken = Self.sentences(from: text)
        guard !spoken.isEmpty else {
            if isTest { setStatus("テスト文が空になっちゃった") }
            return false
        }
        // A newer reply/test supersedes whatever was fetching or playing.
        currentTask?.cancel()
        currentTask = nil
        stopPlayback()
        generation += 1
        sentences = spoken
        nextToFetch = 0
        nextToPlay = 0
        fetchedAudio = [:]
        fetchInFlight = false
        currentIsTest = isTest
        isTestRunning = isTest
        fetchSummaries = [:]
        fetchNextIfNeeded()
        return true
    }

    /// Records a reply as handled without speaking it (live voice call, so
    /// its transcript is not read back after the call ends).
    func markHandled(_ id: String) {
        onMain { _ = self.markHandledOnMain(id) }
    }

    @discardableResult
    private func markHandledOnMain(_ id: String) -> Bool {
        guard handledIDSet.insert(id).inserted else { return false }
        handledIDs.append(id)
        if handledIDs.count > 200 {
            let dropped = handledIDs.prefix(handledIDs.count - 200)
            handledIDSet.subtract(dropped)
            handledIDs.removeFirst(dropped.count)
        }
        return true
    }

    /// Interrupts playback and drops anything queued or in flight.
    func stop() {
        onMain { self.stopOnMain() }
    }

    private func stopOnMain() {
        generation += 1
        currentTask?.cancel()
        currentTask = nil
        sentences = []
        fetchedAudio = [:]
        fetchSummaries = [:]
        fetchInFlight = false
        currentIsTest = false
        isTestRunning = false
        stopPlayback()
    }

    private func setStatus(_ status: String) {
        lastStatus = status
        logger.info("irodori status: \(status)")
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    // MARK: - Fetch / play pipeline

    private func stopPlayback() {
        player?.stop()
        player = nil
        if audioSessionActive {
            audioSessionActive = false
            try? AVAudioSession.sharedInstance()
                .setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func fetchNextIfNeeded() {
        // Keep one sentence of lookahead beyond the one playing.
        guard !fetchInFlight,
              nextToFetch < sentences.count,
              nextToFetch <= nextToPlay + 1,
              fetchedAudio[nextToFetch] == nil
        else { return }
        guard let url = speechURL() else {
            // Bad endpoint in settings: skip this reply, but say so.
            setStatus("失敗: URLが不正だよ（\(endpoint)）")
            logger.error("irodori bad endpoint")
            let finished = onPlaybackFinished
            onPlaybackFinished = nil
            stopOnMain()
            finished?()
            return
        }
        let index = nextToFetch
        let currentGeneration = generation
        fetchInFlight = true

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // `model` is omitted on purpose: irodori-cpu serve then uses its
        // first loaded model, whatever the home server was started with.
        // `codec_decoder` is omitted too: "fast-24k" only exists on some
        // server versions, and an unknown value can fail the whole
        // request. The default decoder is a bit slower but always there,
        // and the 60s timeout leaves it room.
        let body: [String: Any] = [
            "input": sentences[index],
            "voice": "kohaku",
            "response_format": "mp3",
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        setStatus("送信中: POST \(url.absoluteString)"
            + (sentences.count > 1 ? "（文 \(index + 1)/\(sentences.count)）" : ""))
        let startedAt = Date()
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.currentTask = nil
                self.fetchInFlight = false
                self.nextToFetch = index + 1
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
                if let error {
                    let urlError = error as? URLError
                    let code = urlError.map { "URLError \($0.code.rawValue)" }
                        ?? "エラー \((error as NSError).code)"
                    self.setStatus("失敗: \(code) \(error.localizedDescription)"
                        + "（\(elapsed)秒 / \(url.absoluteString)）")
                    self.logger.error(
                        "irodori fetch failed code=\((error as NSError).code, privacy: .public)")
                } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    let bodyText = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let head = String(bodyText.prefix(200))
                    self.setStatus("失敗: HTTP \(http.statusCode)（\(elapsed)秒）"
                        + (head.isEmpty ? "" : " \(head)"))
                    self.logger.error(
                        "irodori fetch HTTP \(http.statusCode, privacy: .public)")
                } else if let data, !data.isEmpty {
                    // No size threshold: a short sentence can legitimately
                    // be a small MP3. The size goes in the status instead,
                    // and AVAudioPlayer rejects anything unplayable.
                    self.fetchedAudio[index] = data
                    let summary = "成功: HTTP 200 / \(data.count)バイト / \(elapsed)秒"
                    self.fetchSummaries[index] = summary
                    self.setStatus(summary)
                } else {
                    self.setStatus("失敗: HTTP 200だけどデータが空だよ（\(elapsed)秒）")
                    self.logger.error("irodori fetch returned empty body")
                }
                // A failed sentence is skipped; the rest still play.
                self.playNextIfReady()
                self.fetchNextIfNeeded()
                self.finishIfDrained()
            }
        }
        currentTask = task
        task.resume()
    }

    /// Activates the session for playback. In phone mode this re-asserts
    /// the recognition category (`.playAndRecord` / `.voiceChat`) rather
    /// than switching an active session to `.playback`, which iOS rejects
    /// with `!pri` (561017449). If activation still fails, deactivate once
    /// and retry, so a stale recognition session cannot block the reply.
    private func activatePlaybackSession() throws {
        let audioSession = AVAudioSession.sharedInstance()
        func configureAndActivate() throws {
            if usesPlayAndRecordForPlayback {
                try audioSession.setCategory(
                    .playAndRecord, mode: .voiceChat,
                    options: [.defaultToSpeaker, .allowBluetooth])
            } else {
                try audioSession.setCategory(.playback, mode: .spokenAudio)
            }
            try audioSession.setActive(true)
        }
        do {
            try configureAndActivate()
        } catch {
            logger.error(
                "irodori session activation failed, retrying after deactivate: \(error.localizedDescription, privacy: .public)")
            try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            try configureAndActivate()
        }
    }

    private func playNextIfReady() {
        guard player == nil, nextToPlay < sentences.count else { return }
        if let data = fetchedAudio.removeValue(forKey: nextToPlay) {
            let summary = fetchSummaries.removeValue(forKey: nextToPlay) ?? ""
            nextToPlay += 1
            do {
                try activatePlaybackSession()
                audioSessionActive = true
                let newPlayer = try AVAudioPlayer(data: data)
                newPlayer.delegate = self
                newPlayer.prepareToPlay()
                player = newPlayer
                if newPlayer.play() {
                    setStatus((summary.isEmpty ? "成功" : summary) + " / 再生開始")
                    fetchNextIfNeeded()
                    return
                }
                setStatus("再生失敗: play()がfalseを返したよ"
                    + "（\(data.count)バイト）")
                logger.error("irodori AVAudioPlayer.play() returned false")
                player = nil
            } catch {
                setStatus("再生失敗: \(error.localizedDescription)"
                    + "（\(data.count)バイト）")
                logger.error("irodori playback error: \(error.localizedDescription, privacy: .public)")
                player = nil
            }
            // Unplayable audio: move on to the next sentence.
            playNextIfReady()
            fetchNextIfNeeded()
            finishIfDrained()
        } else if nextToFetch > nextToPlay {
            // This sentence failed to synthesize; skip it.
            nextToPlay += 1
            playNextIfReady()
            fetchNextIfNeeded()
            finishIfDrained()
        }
        // Otherwise the fetch for this sentence is still in flight.
    }

    private func finishIfDrained() {
        guard player == nil,
              !fetchInFlight,
              nextToPlay >= sentences.count,
              !sentences.isEmpty
        else { return }
        sentences = []
        fetchedAudio = [:]
        fetchSummaries = [:]
        if currentIsTest {
            currentIsTest = false
            isTestRunning = false
            if lastStatus.contains("再生開始") {
                setStatus(lastStatus + " / 再生完了")
            }
        }
        stopPlayback()
        let finished = onPlaybackFinished
        onPlaybackFinished = nil
        finished?()
    }

    private func speechURL() -> URL? {
        // Absorb stray whitespace anywhere (paste accidents) and the
        // common endpoint spellings: bare host, .../v1, full path.
        var base = endpoint.components(separatedBy: .whitespacesAndNewlines).joined()
        while base.hasSuffix("/") { base.removeLast() }
        let lowered = base.lowercased()
        let full: String
        if lowered.hasSuffix("/v1/audio/speech") {
            full = base
        } else if lowered.hasSuffix("/v1") {
            full = base + "/audio/speech"
        } else {
            full = base + "/v1/audio/speech"
        }
        guard let url = URL(string: full),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else { return nil }
        return url
    }

    // MARK: - Text preparation

    /// Turns a Markdown chat reply into speakable sentences.
    static func sentences(from rawText: String) -> [String] {
        var text = rawText
        // Reading replacements first, before any markup stripping.
        text = text.replacingOccurrences(of: "久保拓己", with: "くぼたくみ")
        text = text.replacingOccurrences(of: "拓己", with: "たくみ")

        // Drop fenced code blocks entirely; reading code aloud helps nobody.
        text = removingMatches(in: text, pattern: "```[\\s\\S]*?```", with: "\n")
        text = removingMatches(in: text, pattern: "~~~[\\s\\S]*?~~~", with: "\n")
        // Images vanish, links keep their label.
        text = removingMatches(in: text, pattern: "!\\[[^\\]]*\\]\\([^)]*\\)", with: "")
        text = removingMatches(in: text, pattern: "\\[([^\\]]+)\\]\\([^)]*\\)", with: "$1")
        // Bare URLs and sandbox/file paths are noise when spoken.
        text = removingMatches(in: text, pattern: "https?://\\S+", with: "")
        text = removingMatches(in: text, pattern: "sandbox://\\S+", with: "")

        var lines: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            // Table rows and horizontal rules carry no spoken meaning.
            if line.hasPrefix("|") || line == "---" || line == "***" { continue }
            line = removingMatches(in: line, pattern: "^#{1,6}\\s*", with: "")
            line = removingMatches(in: line, pattern: "^>\\s*", with: "")
            line = removingMatches(in: line, pattern: "^[-*+]\\s+", with: "")
            line = removingMatches(in: line, pattern: "^\\d+[.)]\\s+", with: "")
            line = line
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "~~", with: "")
                .replacingOccurrences(of: "`", with: "")
            if !line.isEmpty { lines.append(line) }
        }

        var result: [String] = []
        var totalCharacters = 0
        for line in lines {
            for sentence in splitSentences(line) {
                let trimmed = sentence.trimmingCharacters(in: .whitespaces)
                guard trimmed.rangeOfCharacter(from: .alphanumerics) != nil else { continue }
                for chunk in splitLong(trimmed) {
                    totalCharacters += chunk.count
                    if totalCharacters > maxSpokenCharacters { return result }
                    result.append(chunk)
                }
            }
        }
        return result
    }

    private static func splitSentences(_ line: String) -> [String] {
        var parts: [String] = []
        var current = ""
        for character in line {
            current.append(character)
            if "。！？!?".contains(character) {
                parts.append(current)
                current = ""
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// Splits an over-long sentence at commas so synthesis stays quick.
    private static func splitLong(_ sentence: String) -> [String] {
        guard sentence.count > maxSentenceCharacters else { return [sentence] }
        var chunks: [String] = []
        var current = ""
        for character in sentence {
            current.append(character)
            if character == "、" || character == "，" || character == ",",
               current.count >= maxSentenceCharacters / 2 {
                chunks.append(current)
                current = ""
            } else if current.count >= maxSentenceCharacters {
                chunks.append(current)
                current = ""
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func removingMatches(
        in text: String,
        pattern: String,
        with template: String
    ) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        return expression.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }
}

extension KohakuIrodoriVoice: AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player === player else { return }
            self.player = nil
            self.playNextIfReady()
            self.fetchNextIfNeeded()
            self.finishIfDrained()
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player === player else { return }
            self.setStatus("再生失敗: デコードエラー"
                + (error.map { " \($0.localizedDescription)" } ?? ""))
            self.logger.error("irodori decode error")
            self.player = nil
            self.playNextIfReady()
            self.fetchNextIfNeeded()
            self.finishIfDrained()
        }
    }
}

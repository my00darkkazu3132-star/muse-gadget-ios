import Foundation
import AVFoundation

/// Reads Muse's finished chat replies aloud with the home irodori-cpu server
/// (OpenAI-compatible `POST /v1/audio/speech`, voice "kohaku").
///
/// This is an add-on only: every failure is silent and the chat keeps working
/// exactly as before. Sentences are synthesized one at a time; the next
/// sentence is fetched while the current one plays, so a long reply starts
/// speaking after the first short sentence instead of after the whole text.
///
/// All mutable state is confined to the main queue.
final class KohakuIrodoriVoice: NSObject {
    static let shared = KohakuIrodoriVoice()

    static let enabledKey = "kohakuIrodoriEnabled"
    static let endpointKey = "kohakuIrodoriEndpoint"
    static let defaultEndpoint = "http://192.168.3.101:8021"

    /// Long replies (reports, code walkthroughs) should not read for minutes.
    private static let maxSpokenCharacters = 2000
    private static let maxSentenceCharacters = 120

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    var endpoint: String {
        let saved = UserDefaults.standard.string(forKey: Self.endpointKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? Self.defaultEndpoint : saved
    }

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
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
    func speak(id: String, text: String) {
        onMain { self.speakOnMain(id: id, text: text) }
    }

    private func speakOnMain(id: String, text: String) {
        guard markHandledOnMain(id), isEnabled else { return }
        let spoken = Self.sentences(from: text)
        guard !spoken.isEmpty else { return }
        stopPlayback()
        generation += 1
        sentences = spoken
        nextToFetch = 0
        nextToPlay = 0
        fetchedAudio = [:]
        fetchInFlight = false
        fetchNextIfNeeded()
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
        sentences = []
        fetchedAudio = [:]
        fetchInFlight = false
        stopPlayback()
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
            // Bad endpoint in settings: skip this reply silently.
            stopOnMain()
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
        let body: [String: Any] = [
            "input": sentences[index],
            "voice": "kohaku",
            "codec_decoder": "fast-24k",
            "response_format": "mp3",
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        session.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.fetchInFlight = false
                self.nextToFetch = index + 1
                if let data,
                   let http = response as? HTTPURLResponse,
                   http.statusCode == 200,
                   data.count > 500 {
                    self.fetchedAudio[index] = data
                }
                // A failed sentence is skipped; the rest still play.
                self.playNextIfReady()
                self.fetchNextIfNeeded()
                self.finishIfDrained()
            }
        }.resume()
    }

    private func playNextIfReady() {
        guard player == nil, nextToPlay < sentences.count else { return }
        if let data = fetchedAudio.removeValue(forKey: nextToPlay) {
            nextToPlay += 1
            do {
                let audioSession = AVAudioSession.sharedInstance()
                try audioSession.setCategory(.playback, mode: .spokenAudio)
                try audioSession.setActive(true)
                audioSessionActive = true
                let newPlayer = try AVAudioPlayer(data: data)
                newPlayer.delegate = self
                player = newPlayer
                if newPlayer.play() {
                    fetchNextIfNeeded()
                    return
                }
                player = nil
            } catch {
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
        stopPlayback()
    }

    private func speechURL() -> URL? {
        var base = endpoint
        while base.hasSuffix("/") { base.removeLast() }
        let full = base.hasSuffix("/v1/audio/speech")
            ? base
            : base + "/v1/audio/speech"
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
            self.player = nil
            self.playNextIfReady()
            self.fetchNextIfNeeded()
            self.finishIfDrained()
        }
    }
}

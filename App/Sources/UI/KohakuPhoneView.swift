import SwiftUI
import AVFoundation
import Speech
import Combine
import os

/// こはく (fork): "irodori phone" — a turn-based voice call that is separate
/// from the official Muse Voice call. The microphone is transcribed on the
/// phone with the Speech framework (ja-JP), the text goes out through the
/// existing chat send path, and the finished reply is spoken sentence by
/// sentence by the home irodori server (KohakuIrodoriVoice). While this
/// screen is open the normal reply readout is suppressed in the model, so
/// the two never speak over each other. Every failure lands in `phase` as
/// a visible error instead of silence.
final class KohakuPhoneController: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case listening
        case thinking
        case speaking
        case error(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var userCaption = ""
    @Published private(set) var replyCaption = ""

    /// Wired by MuseAppModel when the phone screen opens.
    var sendChat: ((String) -> Bool)?
    var canSend: (() -> Bool)?
    /// System (CallKit) end button was pressed; the view dismisses itself.
    var onSystemEnd: (() -> Void)?

    /// こはく電話 runs as a real iOS call (CallKit), reusing the official
    /// call coordinator: system call UI / green banner, audio session owned
    /// by the call, survives app switches. If CallKit refuses (simulator,
    /// another call), the in-app screen keeps working as before.
    private lazy var callKit: MuseCallKitCoordinator = {
        let coordinator = MuseCallKitCoordinator()
        coordinator.onEndRequested = { [weak self] in
            guard let self, self.isOpen else { return }
            self.shutdown()
            self.onSystemEnd?()
        }
        coordinator.onMuteChanged = { [weak self] muted in
            guard let self, self.isOpen else { return }
            if muted, self.phase == .listening {
                self.stopListening()
                self.phase = .idle
            }
        }
        return coordinator
    }()
    private let callKitID = "kohaku-irodori-phone"
    private var callKitActive = false

    private let logger = Logger(
        subsystem: "com.exrector.MuseGadgetLegacy", category: "kohakuPhone")
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))

    private var isOpen = false
    private var awaitingReply = false
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    /// Bumped whenever listening starts/stops so stale recognition
    /// callbacks (including the error iOS reports for a deliberate stop)
    /// are ignored.
    private var listenGeneration = 0

    // MARK: - Lifecycle

    func prepare() {
        isOpen = true
        if !callKitActive {
            callKitActive = true
            callKit.startOutgoingCall(
                callID: callKitID, isVideo: false, displayName: "こはく",
                onStarted: { [weak self] in
                    guard let self else { return }
                    self.callKit.reportConnected(callID: self.callKitID)
                },
                onFallback: { [weak self] error in
                    // In-app screen still works without the system call.
                    self?.logger.error(
                        "kohaku phone CallKit fallback: \(error.localizedDescription, privacy: .public)")
                    self?.callKitActive = false
                })
        }
        // Playback must not switch the active recognition session to
        // `.playback` (OSStatus 561017449 / `!pri`); keep `.playAndRecord`.
        KohakuIrodoriVoice.shared.usesPlayAndRecordForPlayback = true
        if phase != .listening, phase != .thinking, phase != .speaking {
            phase = .idle
        }
    }

    func shutdown() {
        if callKitActive {
            callKitActive = false
            callKit.endCall(callID: callKitID, remoteEnded: false)
        }
        isOpen = false
        awaitingReply = false
        stopListening()
        KohakuIrodoriVoice.shared.onPlaybackFinished = nil
        KohakuIrodoriVoice.shared.stop()
        KohakuIrodoriVoice.shared.usesPlayAndRecordForPlayback = false
        phase = .idle
    }

    // MARK: - Mic button

    func toggleMic() {
        switch phase {
        case .listening:
            // Tap again to send what was heard right away.
            finishListeningAndSend()
        case .speaking:
            // Barge-in: stop こはく mid-sentence and listen instead.
            KohakuIrodoriVoice.shared.onPlaybackFinished = nil
            KohakuIrodoriVoice.shared.stop()
            startListening()
        case .idle, .thinking, .error:
            startListening()
        }
    }

    private func startListening() {
        guard isOpen else { return }
        guard let recognizer, recognizer.isAvailable else {
            phase = .error("音声認識が使えないよ（ja-JP）。少し待ってからもう一度試してね")
            return
        }
        // Interrupting playback is the point of tapping the mic.
        KohakuIrodoriVoice.shared.onPlaybackFinished = nil
        KohakuIrodoriVoice.shared.stop()

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self, self.isOpen else { return }
                guard status == .authorized else {
                    self.phase = .error(
                        "音声認識の許可が必要だよ。iPhoneの設定 → こはく → 音声認識をオンにしてね")
                    return
                }
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        guard self.isOpen else { return }
                        guard granted else {
                            self.phase = .error(
                                "マイクの許可が必要だよ。iPhoneの設定 → こはく → マイクをオンにしてね")
                            return
                        }
                        self.beginRecognition()
                    }
                }
            }
        }
    }

    private func beginRecognition() {
        stopListening()
        listenGeneration += 1
        let generation = listenGeneration
        userCaption = ""

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord, mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetooth])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            phase = .error("マイクを開始できなかったよ: \(error.localizedDescription)")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        recognitionRequest = request

        let engine = AVAudioEngine()
        audioEngine = engine
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            phase = .error("マイクの入力が見つからなかったよ")
            stopListening()
            return
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            phase = .error("マイクを開始できなかったよ: \(error.localizedDescription)")
            stopListening()
            return
        }

        phase = .listening
        recognitionTask = recognizer?.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.listenGeneration == generation, self.phase == .listening
                else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if text != self.userCaption {
                        self.userCaption = text
                        self.resetSilenceTimer()
                    }
                    if result.isFinal {
                        self.finishListeningAndSend()
                        return
                    }
                }
                if let error {
                    // A deliberate stop also surfaces as an error; the
                    // generation/phase guard above already filtered that.
                    if self.userCaption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.stopListening()
                        self.phase = .error(
                            "聞き取れなかったよ（\(error.localizedDescription)）。マイクを押してもう一度話してね")
                    } else {
                        self.finishListeningAndSend()
                    }
                }
            }
        }
        resetSilenceTimer()
    }

    /// Sends after a short pause in speech, so the call flows hands-free.
    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        let hasText = !userCaption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Before anything is heard, give the user longer to start talking.
        let interval: TimeInterval = hasText ? 1.4 : 12
        silenceTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            guard let self, self.phase == .listening else { return }
            self.finishListeningAndSend()
        }
    }

    private func stopListening() {
        listenGeneration += 1
        silenceTimer?.invalidate()
        silenceTimer = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
        }
    }

    private func finishListeningAndSend() {
        let text = userCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        stopListening()
        guard !text.isEmpty else {
            phase = .error("聞き取れなかったよ。マイクを押してもう一度話してね")
            return
        }
        guard canSend?() == true else {
            phase = .error("まだ接続できてないみたい。上の接続状態を確認して、もう一度マイクを押してね")
            return
        }
        replyCaption = ""
        awaitingReply = true
        phase = .thinking
        if sendChat?(text) != true {
            awaitingReply = false
            phase = .error("送信できなかったよ。接続状態を確認して、もう一度マイクを押してね")
        }
    }

    // MARK: - Reply hooks (called by MuseAppModel while the screen is open)

    /// Streaming reply text, shown as subtitles while こはく is thinking.
    func handlePartialReply(_ text: String) {
        guard isOpen, !text.isEmpty else { return }
        replyCaption = text
        if phase != .speaking {
            phase = .thinking
        }
    }

    /// Finished reply: speak it with irodori, sentence by sentence with
    /// lookahead synthesis (KohakuIrodoriVoice), then listen again.
    func handleReply(id: String, text: String) {
        guard isOpen else { return }
        stopListening()
        awaitingReply = false
        replyCaption = text
        let voice = KohakuIrodoriVoice.shared
        phase = .speaking
        voice.onPlaybackFinished = { [weak self] in
            self?.playbackFinished()
        }
        if !voice.speak(id: id, text: text) {
            voice.onPlaybackFinished = nil
            let status = voice.lastStatus
            phase = .error(status.isEmpty
                ? "声の再生を開始できなかったよ"
                : "声の再生を開始できなかったよ: \(status)")
        }
    }

    func handleSendFailure(_ message: String) {
        guard isOpen else { return }
        awaitingReply = false
        stopListening()
        phase = .error("送信に失敗したよ: \(message)")
    }

    private func playbackFinished() {
        guard isOpen else { return }
        let status = KohakuIrodoriVoice.shared.lastStatus
        if status.contains("失敗") {
            phase = .error("声の再生に失敗したよ: \(status)")
            logger.error("kohaku phone playback failed")
            return
        }
        // Hands-free loop: listen for the next turn. The short delay keeps
        // the tail of こはく's own voice out of the recognizer.
        phase = .idle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.isOpen, self.phase == .idle else { return }
            self.startListening()
        }
    }
}

/// こはく (fork): irodori phone screen. Top: connection state. Middle:
/// face-close avatar over background circles. Bottom: subtitle card and
/// mic / hang-up buttons. The state line always says what is happening.
struct KohakuPhoneView: View {
    @ObservedObject var model: MuseAppModel
    @ObservedObject private var phone: KohakuPhoneController
    @ObservedObject private var irodori = KohakuIrodoriVoice.shared
    @Environment(\.dismiss) private var dismiss

    init(model: MuseAppModel) {
        self.model = model
        self.phone = model.kohakuPhone
    }

    private var isConnected: Bool { model.runtimeState == .registered }

    private var stateText: String {
        switch phone.phase {
        case .idle: return "マイクを押して話しかけてね"
        case .listening: return "聞き取り中…（話し終わると自動で送るよ）"
        case .thinking: return "考え中…"
        case .speaking: return "話し中…（マイクで割り込めるよ）"
        case .error(let message): return message
        }
    }

    private var stateColor: Color {
        switch phone.phase {
        case .idle: return .secondary
        case .listening: return .red
        case .thinking: return .orange
        case .speaking: return Color(red: 0.00, green: 0.67, blue: 0.57)
        case .error: return .red
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 8) {
                Circle()
                    .fill(isConnected ? Color.green : Color.orange)
                    .frame(width: 12, height: 12)
                Text(isConnected ? "接続中" : "未接続（\(model.chatStatus)）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("こはく電話（irodori）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.secondary)
            }

            ZStack {
                Circle()
                    .fill(Color(red: 0.55, green: 0.85, blue: 0.95).opacity(0.35))
                    .frame(width: 300, height: 300)
                Circle()
                    .fill(Color(red: 0.75, green: 0.92, blue: 0.98).opacity(0.55))
                    .frame(width: 258, height: 258)
                avatar
                    .frame(width: 220, height: 220)
                    .clipShape(Circle())
                    .overlay(
                        Circle().stroke(stateColor, lineWidth: phone.phase == .idle ? 2 : 4)
                    )
            }
            .padding(.top, 4)

            Text(stateText)
                .font(.headline)
                .foregroundColor(stateColor)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            subtitleCard

            if !irodori.lastStatus.isEmpty {
                Text(irodori.lastStatus)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 44) {
                VStack(spacing: 6) {
                    Button {
                        phone.toggleMic()
                    } label: {
                        Image(systemName: phone.phase == .listening ? "mic.fill" : "mic")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 72, height: 72)
                            .background(phone.phase == .listening ? Color.red : Color.accentColor)
                            .clipShape(Circle())
                    }
                    .accessibilityLabel(
                        phone.phase == .listening ? "今すぐ送信" : "マイクで話す")
                    Text(phone.phase == .listening ? "送信" : "話す")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                VStack(spacing: 6) {
                    Button {
                        phone.shutdown()
                        dismiss()
                    } label: {
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 72, height: 72)
                            .background(Color.red)
                            .clipShape(Circle())
                    }
                    .accessibilityLabel("電話を閉じる")
                    Text("閉じる")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.bottom, 8)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(UIColor.systemBackground))
        .onAppear {
            phone.onSystemEnd = { dismiss() }
            phone.prepare()
        }
        .onDisappear { phone.shutdown() }
    }

    @ViewBuilder
    private var avatar: some View {
        if !model.avatarFiles.isEmpty {
            // Face-close framing: zoom the full-body avatar video.
            MuseAvatarPlayer(
                files: model.avatarFiles,
                name: model.avatarAnimationName,
                version: model.avatarVersion
            )
            .scaleEffect(1.8)
            .offset(y: 36)
        } else if let data = model.agentAvatar, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else {
            Image("KohakuAvatar")
                .resizable()
                .scaledToFill()
        }
    }

    private var subtitleCard: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !phone.userCaption.isEmpty {
                        captionLine(label: "あなた", text: phone.userCaption, isUser: true)
                    }
                    if !phone.replyCaption.isEmpty {
                        captionLine(label: "こはく", text: phone.replyCaption, isUser: false)
                    }
                    if phone.userCaption.isEmpty && phone.replyCaption.isEmpty {
                        Text("字幕がここに出るよ")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    Color.clear.frame(height: 1).id("kohaku-phone-bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .frame(maxHeight: 170)
            .background(Color(UIColor.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .onChange(of: phone.replyCaption) { _ in
                proxy.scrollTo("kohaku-phone-bottom", anchor: .bottom)
            }
            .onChange(of: phone.userCaption) { _ in
                proxy.scrollTo("kohaku-phone-bottom", anchor: .bottom)
            }
        }
    }

    private func captionLine(label: String, text: String, isUser: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption.weight(.bold))
                .foregroundColor(isUser ? .secondary : Color.accentColor)
            Text(text)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

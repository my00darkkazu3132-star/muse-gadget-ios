import SwiftUI
import UIKit
import AVKit
import Combine
import os
import CryptoKit
import QuickLook
import UniformTypeIdentifiers

struct MuseChatItem: Identifiable {
    enum Author: Equatable { case user, muse, system }

    let id: UUID
    let author: Author
    var text: String {
        didSet { updatedAt = Date() }
    }
    var image: UIImage?
    var museMessageID: String?
    /// Nil is the main Muse chat. A value selects a side chat on the same account.
    var sessionID: String?
    let createdAt: Date
    var updatedAt: Date
    /// The photo was sent from another device; only its text syncs through iCloud.
    var hasRemoteImage: Bool

    init(
        id: UUID = UUID(),
        author: Author,
        text: String,
        image: UIImage? = nil,
        museMessageID: String? = nil,
        sessionID: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        hasRemoteImage: Bool = false
    ) {
        self.id = id
        self.author = author
        self.text = text
        self.image = image
        self.museMessageID = museMessageID
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.hasRemoteImage = hasRemoteImage
    }
}

struct MuseChatSession: Codable, Equatable, Identifiable {
    let id: String
    var title: String
    var hasCustomTitle: Bool

    init(id: String, title: String, hasCustomTitle: Bool = false) {
        self.id = id
        self.title = title
        self.hasCustomTitle = hasCustomTitle
    }

    private enum CodingKeys: String, CodingKey { case id, title, hasCustomTitle }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        hasCustomTitle = try values.decodeIfPresent(Bool.self, forKey: .hasCustomTitle) ?? false
    }
}

enum MuseChatCallRoute: Equatable {
    case main
    case thread(String)
    case unavailable

    static func resolve(activeSessionID: String?, existsInMuse: Bool) -> MuseChatCallRoute {
        guard let activeSessionID else { return .main }
        return existsInMuse ? .thread(activeSessionID) : .unavailable
    }
}

enum MuseChatSessionReference {
    static func id(from raw: String) -> String? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let uuidPattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        if let components = URLComponents(string: clean), components.scheme != nil {
            let preferredKeys = ["session_id", "sessionId", "chat_id", "chatId", "thread_id", "conversation_id"]
            for key in preferredKeys {
                if let value = components.queryItems?.first(where: { $0.name == key })?.value,
                   let match = uuid(in: value, pattern: uuidPattern, last: true) {
                    return match
                }
            }
            if let match = uuid(in: components.path, pattern: uuidPattern, last: true) { return match }
        }
        if let match = uuid(in: clean, pattern: uuidPattern, last: true) { return match }
        guard clean.count <= 64,
              clean.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil else { return nil }
        return clean
    }

    private static func uuid(in value: String, pattern: String, last: Bool) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let matches = expression.matches(in: value, range: NSRange(value.startIndex..., in: value))
        guard let match = last ? matches.last : matches.first,
              let range = Range(match.range, in: value) else { return nil }
        return String(value[range]).lowercased()
    }
}

/// Muse writes Markdown. Inline styles are rendered and list markers become bullets; other block
/// syntax stays as text, since a chat bubble has no use for headings or tables.
enum MuseChatMarkdown {
    private static let cache = NSCache<NSString, NSAttributedString>()

    static func attributed(_ source: String) -> AttributedString {
        if let cached = cache.object(forKey: source as NSString) { return AttributedString(cached) }
        let bulleted = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let trimmed = line.drop { $0 == " " }
                guard trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") else { return String(line) }
                return String(line.prefix(line.count - trimmed.count)) + "• " + trimmed.dropFirst(2)
            }
            .joined(separator: "\n")
        let parsed = (try? AttributedString(
            markdown: bulleted,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(bulleted)
        cache.setObject(NSAttributedString(parsed), forKey: source as NSString)
        return parsed
    }
}

struct MuseWidgetMarkup: Equatable {
    let text: String
    let widgetIDs: [String]

    static func parse(_ source: String) -> MuseWidgetMarkup {
        let pattern = #"\[\[hatch_widget:([^\]]+)\]\]"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return MuseWidgetMarkup(text: source, widgetIDs: [])
        }
        let range = NSRange(source.startIndex..., in: source)
        let matches = expression.matches(in: source, range: range)
        guard !matches.isEmpty else { return MuseWidgetMarkup(text: source, widgetIDs: []) }

        var ids: [String] = []
        var seen = Set<String>()
        for match in matches {
            guard let idRange = Range(match.range(at: 1), in: source) else { continue }
            let id = String(source[idRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty, seen.insert(id).inserted { ids.append(id) }
        }
        let stripped = expression.stringByReplacingMatches(in: source, range: range, withTemplate: "")
        let compact = stripped
            .replacingOccurrences(of: #"\n[ \t]*\n[ \t]*\n+"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MuseWidgetMarkup(text: compact, widgetIDs: ids)
    }
}

struct MuseSandboxAttachment: Equatable, Identifiable {
    let vmPath: String
    let displayName: String
    let isImage: Bool

    var id: String { vmPath }
}

struct MuseSandboxMarkup: Equatable {
    let text: String
    let attachments: [MuseSandboxAttachment]

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tiff", "tif"
    ]

    static func vmPath(from rawURLString: String) -> String? {
        var raw = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if lower.hasPrefix("sandbox:") {
            raw.removeFirst("sandbox:".count)
            while raw.hasPrefix("/") { raw.removeFirst() }
        } else if lower.hasPrefix("/workspace/") || lower.hasPrefix("workspace/") {
            while raw.hasPrefix("/") { raw.removeFirst() }
        } else {
            return nil
        }
        if let queryIndex = raw.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            raw = String(raw[..<queryIndex])
        }
        let decoded = raw.removingPercentEncoding ?? raw
        var cleaned = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("/") { cleaned.removeFirst() }

        // Strip common container home prefixes such as home/<user>/workspace/... -> workspace/...
        let parts = cleaned.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.count >= 3, parts[0] == "home" {
            cleaned = parts.dropFirst(2).joined(separator: "/")
        } else if parts.count >= 2, parts[0] == "root" {
            cleaned = parts.dropFirst(1).joined(separator: "/")
        }
        guard MuseVMImageService.isValidVMPath(cleaned) else { return nil }
        return cleaned
    }

    static func parse(_ source: String) -> MuseSandboxMarkup {
        guard (source.range(of: "sandbox:", options: .caseInsensitive) != nil
               || source.range(of: "/workspace/", options: .caseInsensitive) != nil),
              let regex = try? NSRegularExpression(pattern: #"(!?)\[([^\]]*)\]\(((?:sandbox:|/workspace/)[^)\s]+)\)"#, options: [.caseInsensitive]) else {
            return MuseSandboxMarkup(text: source, attachments: [])
        }
        let fullRange = NSRange(source.startIndex..., in: source)
        let matches = regex.matches(in: source, range: fullRange)
        guard !matches.isEmpty else { return MuseSandboxMarkup(text: source, attachments: []) }

        var attachments: [MuseSandboxAttachment] = []
        var seen = Set<String>()
        var rewritten = source

        for match in matches.reversed() {
            guard let wholeRange = Range(match.range, in: rewritten),
                  let bangRange = Range(match.range(at: 1), in: rewritten),
                  let labelRange = Range(match.range(at: 2), in: rewritten),
                  let urlRange = Range(match.range(at: 3), in: rewritten) else { continue }
            let isBang = !rewritten[bangRange].isEmpty
            let label = String(rewritten[labelRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let urlText = String(rewritten[urlRange])
            guard let vmPath = vmPath(from: urlText) else { continue }

            let fileName = (vmPath as NSString).lastPathComponent
            let ext = (fileName as NSString).pathExtension.lowercased()
            let isImage = isBang || imageExtensions.contains(ext)
            let displayName = (!isImage && !label.isEmpty && label.count <= 80) ? label : fileName

            if seen.insert(vmPath).inserted {
                attachments.append(MuseSandboxAttachment(vmPath: vmPath, displayName: displayName, isImage: isImage))
            }

            if isBang {
                rewritten.replaceSubrange(wholeRange, with: "")
            } else {
                // Keep inline prose readable without leaving a broken sandbox:// URL in the text.
                let replacement = label.isEmpty ? fileName : label
                rewritten.replaceSubrange(wholeRange, with: replacement)
            }
        }

        attachments.reverse()
        let compact = rewritten
            .replacingOccurrences(of: #"\n[ \t]*\n[ \t]*\n+"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MuseSandboxMarkup(text: compact, attachments: attachments)
    }
}

final class MuseChatAttachmentStore: ObservableObject {
    enum EntryState {
        case loading
        case ready(url: URL, image: UIImage?)
        case failed
    }

    @Published private(set) var states: [String: EntryState] = [:]
    @Published var activePreview: MuseDocumentPreview?
    private var pendingOpenPaths: Set<String> = []
    private let directory: URL
    private static let maxAttachmentBytes = 8 * 1024 * 1024

    init() {
        directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MuseChatAttachments", isDirectory: true)
    }

    func clear() {
        states.removeAll()
        activePreview = nil
        try? FileManager.default.removeItem(at: directory)
    }

    func loadIfNeeded(
        _ attachment: MuseSandboxAttachment,
        openWhenReady: Bool,
        runtime: MuseRuntime,
        documents: MuseDocumentStore,
        onDocumentsChanged: @escaping () -> Void
    ) {
        if case .ready(let url, _) = states[attachment.vmPath] {
            if openWhenReady { activePreview = MuseDocumentPreview(url: url) }
            return
        }
        if openWhenReady { pendingOpenPaths.insert(attachment.vmPath) }
        if case .loading = states[attachment.vmPath] { return }

        let destination = cacheFileURL(for: attachment.vmPath)
        if FileManager.default.fileExists(atPath: destination.path),
           let data = try? Data(contentsOf: destination, options: .mappedIfSafe), !data.isEmpty {
            let image = attachment.isImage ? MuseImageScaler.scaled(data, maxPixelSize: 1_400) : nil
            states[attachment.vmPath] = .ready(url: destination, image: image)
            if openWhenReady { activePreview = MuseDocumentPreview(url: destination) }
            return
        }

        states[attachment.vmPath] = .loading
        runtime.readVMFile(path: attachment.vmPath, maxBytes: Self.maxAttachmentBytes) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let data) where !data.isEmpty:
                    do {
                        try FileManager.default.createDirectory(
                            at: destination.deletingLastPathComponent(),
                            withIntermediateDirectories: true,
                            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
                        )
                        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        let fileName = (attachment.vmPath as NSString).lastPathComponent
                        if data.count <= MuseDocumentPath.maxBytes,
                           (try? documents.save(data, named: fileName)) != nil {
                            onDocumentsChanged()
                        }
                        let image = attachment.isImage
                            ? (MuseImageScaler.scaled(data, maxPixelSize: 1_400) ?? UIImage(data: data))
                            : nil
                        self.states[attachment.vmPath] = .ready(url: destination, image: image)
                        let shouldOpen = openWhenReady || self.pendingOpenPaths.remove(attachment.vmPath) != nil
                        if shouldOpen {
                            self.activePreview = MuseDocumentPreview(url: destination)
                        }
                    } catch {
                        self.pendingOpenPaths.remove(attachment.vmPath)
                        self.states[attachment.vmPath] = .failed
                    }
                default:
                    self.pendingOpenPaths.remove(attachment.vmPath)
                    self.states[attachment.vmPath] = .failed
                }
            }
        }
    }

    private func cacheFileURL(for vmPath: String) -> URL {
        let digest = SHA256.hash(data: Data(vmPath.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let rawName = (vmPath as NSString).lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let safeChars = rawName.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let safeName = String(safeChars).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let finalName = safeName.isEmpty ? "attachment" : safeName
        // Keep the original filename clean (so QuickLook & "Save to Files" use the real name)
        // while isolating collisions by hash subdirectory.
        return directory
            .appendingPathComponent(digest, isDirectory: true)
            .appendingPathComponent(finalName, isDirectory: false)
    }
}

enum MuseVoiceRecordMode: String, CaseIterable, Identifiable {
    case tap
    case hold

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tap: return PalL10n.text("Нажатие")
        case .hold: return PalL10n.text("Удержание")
        }
    }
}

final class MuseAppModel: ObservableObject {
    @Published var setupStep: Int
    @Published var tokenDraft = ""
    @Published var tokenSaved: Bool
    @Published var isEditingToken = false
    @Published var pairingState: PairingCoordinator.State
    @Published var runtimeState: MuseRuntimeState
    @Published var isPaired: Bool
    @Published var permissionStates: [AppPermission: PermissionState] = [:]
    @Published var networkName: String
    @Published var caption = ""
    @Published var diagnostics: [String] = []
    @Published var alertMessage: String?
    @Published var chatItems: [MuseChatItem] {
        didSet {
            environment.chatStore.scheduleSave(chatItems)
            environment.chatCloud.publish(chatItems)
            environment.chatPeers.publish(chatItems, clearedBefore: environment.chatCloud.clearedBefore)
        }
    }
    @Published var chatSessions: [MuseChatSession] = []
    @Published var activeChatSessionID: String?
    @Published private(set) var experimentalReplyQuestion: MuseReplyQuestion?
    private var experimentalOptionGate: MuseReplySelectionGate?
    private var consumedOptionKeys: Set<String> = []
    private static var experimentalOptionsEnabled: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--pal-reply-options")
        #else
        return false
        #endif
    }
    private func optionKey(_ question: MuseReplyQuestion) -> String {
        [question.chatID, question.messageID, question.widgetID].joined(separator: "\u{1F}")
    }
    private func clearExperimentalOptions() {
        experimentalReplyQuestion = nil
        experimentalOptionGate = nil
    }
    var canChooseExperimentalOption: Bool {
        Self.experimentalOptionsEnabled && canSendToMuse && !isAwaitingReply &&
        !isVoiceCallOpen && !isRecordingVoice &&
        experimentalReplyQuestion?.chatID == activeChatSessionID &&
        experimentalOptionGate?.submitted == false
    }
    func chooseExperimentalOption(_ index: Int) {
        guard canChooseExperimentalOption, var gate = experimentalOptionGate,
              let chat = activeChatSessionID,
              let selection = try? gate.select(index: index, chatID: chat) else { return }
        // Retain the key for this process, including ambiguous acknowledgements.
        guard consumedOptionKeys.count < 1024 else { clearExperimentalOptions(); return }
        consumedOptionKeys.insert(optionKey(gate.question))
        experimentalOptionGate = gate
        let item = MuseChatItem(author: .user, text: selection.label, sessionID: chat)
        chatItems.append(item)
        pendingUserItemID = item.id
        let generation = beginRequest()
        environment.runtime.sendReplyOption(selection, sessionID: chat) { [weak self] result in
            self?.finishRequest(result, generation: generation)
        }
    }
    @Published var isRefreshingChats = false
    @Published var isConnectChatOpen = false
    @Published var connectChatReference = ""
    @Published var connectChatName = ""
    @Published var documentFiles: [URL] = []
    @Published var documentStatus: String?
    @Published var isTransferringDocument = false
    /// False when Muse's server refuses the file route to this gadget, so exchange is hidden.
    @Published var vmFilesAllowed: Bool?
    @Published var isDocumentsOpen = false
    @Published var fullScreenReply: MuseChatItem?
    @Published var nearbyGadgetCount = 0
    @Published var isPeerSyncEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isPeerSyncEnabled, forKey: Self.peerSyncKey)
            startPeerSyncIfAllowed()
        }
    }
    @Published var voiceRecordMode: MuseVoiceRecordMode {
        didSet { UserDefaults.standard.set(voiceRecordMode.rawValue, forKey: Self.voiceRecordModeKey) }
    }
    /// With this on, a finished recording waits for the user to send it or throw it away.
    @Published var confirmsVoiceNotes = UserDefaults.standard.object(forKey: "confirmsVoiceNotes") as? Bool ?? true {
        didSet { UserDefaults.standard.set(confirmsVoiceNotes, forKey: "confirmsVoiceNotes") }
    }
    @Published var offlineVoiceQueueEnabled = UserDefaults.standard.object(forKey: "offlineVoiceQueueEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(offlineVoiceQueueEnabled, forKey: "offlineVoiceQueueEnabled")
            if offlineVoiceQueueEnabled { drainVoiceOutbox() }
        }
    }
    @Published private(set) var voiceOutboxPendingCount = 0
    @Published private(set) var voiceOutboxSendingCount = 0
    @Published private(set) var voiceOutboxUncertainCount = 0
    /// Version 2.0: voice notes carry the SDK's spoken-turn hint, so Muse answers them briefly.
    /// Off restores the 1.0 behaviour, full replies as for typed messages.
    @Published var shortVoiceReplies = UserDefaults.standard.object(forKey: "shortVoiceReplies") as? Bool ?? true {
        didSet { UserDefaults.standard.set(shortVoiceReplies, forKey: "shortVoiceReplies") }
    }
    /// こはく (fork): read finished chat replies aloud with the home irodori server.
    /// Silent on any failure; never during a live Muse Voice call.
    @Published var irodoriVoiceEnabled = UserDefaults.standard.object(forKey: KohakuIrodoriVoice.chatReadoutKey) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(irodoriVoiceEnabled, forKey: KohakuIrodoriVoice.chatReadoutKey)
            if !irodoriVoiceEnabled { KohakuIrodoriVoice.shared.stop() }
        }
    }
    @Published var irodoriEndpoint = UserDefaults.standard.string(forKey: KohakuIrodoriVoice.endpointKey) ?? KohakuIrodoriVoice.defaultEndpoint {
        didSet { UserDefaults.standard.set(irodoriEndpoint, forKey: KohakuIrodoriVoice.endpointKey) }
    }
    private var wasVoiceCallActive = false
    private var irodoriSuppressUntil = Date.distantPast

    /// こはく (fork): irodori phone screen (separate from Muse Voice).
    @Published var isKohakuPhoneOpen = false
    let kohakuPhone = KohakuPhoneController()

    func openKohakuPhone() {
        guard !voiceCall.phase.isActive, !isVoiceCallOpen else {
            alertMessage = "公式の音声通話中はこはく電話を使えないよ。通話を終えてから開いてね"
            return
        }
        // Never let the normal readout and the phone screen speak together.
        KohakuIrodoriVoice.shared.stop()
        kohakuPhone.canSend = { [weak self] in self?.canSendToMuse ?? false }
        kohakuPhone.sendChat = { [weak self] text in
            guard let self, self.canSendToMuse else { return false }
            self.sendChat(text)
            return true
        }
        isSettingsOpen = false
        isKohakuPhoneOpen = true
    }

    /// Speaks a finished reply with irodori, unless a live call owns the voice.
    private func speakReplyWithIrodori(id: String, text: String) {
        if isKohakuPhoneOpen {
            kohakuPhone.handleReply(id: id, text: text)
            return
        }
        guard irodoriVoiceEnabled,
              !isVoiceCallOpen,
              !voiceCall.phase.isActive,
              !isRecordingVoice,
              Date() >= irodoriSuppressUntil
        else {
            // Consume the ID so a call transcript is never read back later.
            KohakuIrodoriVoice.shared.markHandled(id)
            return
        }
        KohakuIrodoriVoice.shared.speak(id: id, text: text)
    }

    /// Replies that arrive by history sync (sent from another device, or a
    /// reply that finished while this app was not the requester) never pass
    /// through the reply/lateReply `done` hook, so speak the newest fresh
    /// one here. Old history is ignored by the age window.
    private func speakNewSyncedReply(old: [MuseChatItem], new: [MuseChatItem]) {
        let known = Set(old.compactMap(\.museMessageID))
        let fresh = new.filter {
            $0.author == .muse && $0.museMessageID != nil
                && !known.contains($0.museMessageID!)
                && abs($0.createdAt.timeIntervalSinceNow) < 180
                && !$0.text.isEmpty
        }
        guard let latest = fresh.max(by: { $0.createdAt < $1.createdAt }),
              let messageID = latest.museMessageID else { return }
        speakReplyWithIrodori(id: messageID, text: latest.text)
    }
    /// Version 2.0: a live voice call with Muse beside voice notes. Independent of video calls.
    @Published var liveVoiceCalls = UserDefaults.standard.bool(forKey: MuseRuntime.liveVoiceCallsKey) {
        didSet {
            guard oldValue != liveVoiceCalls else { return }
            let wasAny = oldValue || videoCallsWithAvatar
            UserDefaults.standard.set(liveVoiceCalls, forKey: MuseRuntime.liveVoiceCallsKey)
            if wasAny != anyLiveCallEnabled {
                environment.runtime.restartConnection()
            }
            syncHeyMuse()
        }
    }
    @Published var heyMuseEnabled = UserDefaults.standard.object(forKey: "heyMuseEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(heyMuseEnabled, forKey: "heyMuseEnabled")
            let muted = MuseCallMicrophonePolicy.isMuted(microphoneEnabled: heyMuseEnabled)
            if voiceCall.isMuted != muted { voiceCall.isMuted = muted }
            syncHeyMuse()
        }
    }
    @Published private(set) var heyMuseStatus = PalL10n.text("Hey Muse выключен")
    @Published private(set) var heyMuseListening = false
    /// Independent of live voice-only calls: enables video calls with Muse's avatar.
    @Published var videoCallsWithAvatar = UserDefaults.standard.object(forKey: MuseVoiceCall.videoCallsKey) as? Bool ?? true {
        didSet {
            guard oldValue != videoCallsWithAvatar else { return }
            let wasAny = liveVoiceCalls || oldValue
            UserDefaults.standard.set(videoCallsWithAvatar, forKey: MuseVoiceCall.videoCallsKey)
            if wasAny != anyLiveCallEnabled {
                environment.runtime.restartConnection()
            }
            syncHeyMuse()
        }
    }
    /// True whenever either live voice calls or avatar video calls are enabled.
    var anyLiveCallEnabled: Bool { liveVoiceCalls || videoCallsWithAvatar }
    @Published var museGreetsFirst = MuseVoiceCall.greets {
        didSet { UserDefaults.standard.set(museGreetsFirst, forKey: MuseVoiceCall.greetingKey) }
    }
    @Published var fullDuplexCalls = MuseVoiceCall.fullDuplex {
        didSet { UserDefaults.standard.set(fullDuplexCalls, forKey: MuseVoiceCall.fullDuplexKey) }
    }
    @Published var callIdleTimeout = MuseVoiceCall.idleTimeoutOption {
        didSet { UserDefaults.standard.set(callIdleTimeout.rawValue, forKey: MuseVoiceCall.idleTimeoutKey) }
    }
    /// Минималистичный полноэкранный режим (только аватар и видеозвонок без чата, HUD поверх).
    @Published var minimalMode = UserDefaults.standard.bool(forKey: "PalAgain.minimalMode") {
        didSet { UserDefaults.standard.set(minimalMode, forKey: "PalAgain.minimalMode") }
    }
    /// Оформление, зафиксированное владельцем в Настройках; поверх системного.
    @Published var appearanceMode = MuseAppearanceMode.stored {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: MuseAppearanceMode.defaultsKey)
            refreshAvatarAppearance()
        }
    }
    @Published var isVoiceCallOpen = false
    @Published var isUserEndingCall = false {
        didSet { syncHeyMuse() }
    }
    /// True when the chat has room to show a call beside it (an iPad), so no card is presented.
    @Published var callIsInline = UIDevice.current.userInterfaceIdiom == .pad
    /// The call button wakes up 2 s after Muse is connected, so a tap right after launch or a
    /// reconnect never lands on a connection that is still settling.
    @Published private(set) var isCallReady = false
    private var callReadiness: DispatchWorkItem?
    lazy var voiceCall: MuseVoiceCall = {
        let call = MuseVoiceCall(runtime: environment.runtime)
        call.onTrace = { [weak self] step in self?.environment.diagnostics.record("call", detail: step) }
        call.onTranscript = { [weak self] fromUser, text in
            DispatchQueue.main.async { self?.addLiveCallLine(fromUser: fromUser, text: text) }
        }
        return call
    }()

    /// A voice call's sentences shown in the chat as they are said. They are stand-ins: when the
    /// call ends and the chat's history has Muse's own record of it, they make way for that.
    private var liveCallItemIDs: Set<UUID> = []
    private var liveCallStartedAt: Date?
    private func addLiveCallLine(fromUser: Bool, text: String) {
        guard isVoiceCallOpen else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let author: MuseChatItem.Author = fromUser ? .user : .muse
        // If `/chat/subscribe` already delivered this exact line with a server message ID, skip the stand-in.
        if chatItems.suffix(8).contains(where: {
            $0.sessionID == activeChatSessionID && $0.author == author && $0.text == clean
                && abs($0.createdAt.timeIntervalSinceNow) < 15
        }) {
            return
        }
        if liveCallStartedAt == nil { liveCallStartedAt = Date() }
        let item = MuseChatItem(author: author, text: clean, sessionID: activeChatSessionID)
        liveCallItemIDs.insert(item.id)
        chatItems.append(item)
    }
    @Published var pendingVoiceNote: MusePendingVoiceNote?
    @Published var voiceHint: String?
    @Published var isCloudSyncEnabled: Bool {
        didSet {
            environment.chatCloud.isEnabled = isCloudSyncEnabled
            guard isCloudSyncEnabled else { return }
            environment.chatCloud.synchronize()
            applyCloudHistory()
            environment.chatCloud.publish(chatItems)
        }
    }
    @Published var isSendingChat = false
    @Published var isAwaitingReply = false
    @Published var isMuseThinking = false
    @Published var museActivity: String?
    @Published var museActivitySince: Date?
    /// Activity text for chats other than the open one, keyed by session ID (kohaku).
    @Published var otherChatActivity: [String: String] = [:]
    var showsThinkingBubble: Bool { isAwaitingReply || isMuseThinking }
    @Published var approvalPrompt: MuseApprovalPrompt?
    @Published var card: MuseCard? = MuseCard.loadPinned() {
        didSet {
            MuseCard.savePinned(card)
            publishWidget()
            syncTimerCardLifecycle()
        }
    }
    @Published var agentIdentity = MuseAgentName.saved.map(MuseAgentIdentity.init(name:)) {
        didSet { publishWidget() }
    }
    @Published var agentAvatar: Data? {
        didSet {
            MuseWidgetPublisher.publishAvatar(agentAvatar)
            refreshAvatarBackground()
        }
    }
    /// The backdrop the current avatar art was drawn on; Modern and the call surface match it so
    /// the square video never sits on a contrasting field, in light and dark appearance alike.
    @Published var avatarBackgroundColor: Color = .white
    @Published var avatarFiles: [String: URL] = [:]
    @Published var avatarOneShot: String?
    @Published var avatarsPreparing = 0
    @Published var isSettingsOpen = false {
        didSet { syncHeyMuse() }
    }
    @Published var avatarVersion = UUID()
    @Published var avatarRequested = false
    @Published var drawnImage: UIImage?
    @Published var deviceAudio: MuseDeviceAudio?
    @Published var commandToast: MuseCommandToast?
    @Published var batterySummary = ""
    @Published var screenBrightness = Double(UIScreen.main.brightness)
    @Published var speechVolume = Double(MuseSpeechVolume.current)
    @Published var approvedShortcuts: [String] = []
    @Published var approvedDevices: [MuseLANGrant] = []
    @Published var isRecordingVoice = false {
        didSet { syncHeyMuse() }
    }
    @Published var recordingSeconds = 0
    @Published var keepScreenAwake: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenAwake, forKey: Self.keepScreenAwakeKey)
            applyIdleTimerPolicy()
        }
    }
    @Published var notifyMuseOnTimerEnd: Bool {
        didSet {
            UserDefaults.standard.set(notifyMuseOnTimerEnd, forKey: Self.notifyMuseOnTimerEndKey)
            if notifyMuseOnTimerEnd { flushPendingCompletedTimer() }
            else { pendingCompletedTimerCard = nil }
        }
    }

    let environment: AppEnvironment
    private static let keepScreenAwakeKey = "keepScreenAwake"
    private static let notifyMuseOnTimerEndKey = "MuseGadgetLegacy.notifyMuseOnTimerEnd"
    private static let completedTimerSignatureKey = "MuseGadgetLegacy.completedTimerSignature"
    private static let voiceRecordModeKey = "voiceRecordMode"
    private static let peerSyncKey = "peerSyncEnabled"
    private static let chatSessionsKey = "museChatSessions"
    private static let activeChatSessionKey = "activeChatSession"
    private var voiceHintReset: DispatchWorkItem?
    private var waitingForSettingsReturn = false
    private var chatTimeline = MuseChatTimeline()
    private var replyItemIDs: [String: UUID] = [:]
    private var recordingTimer: Timer?
    private var isDrainingVoiceOutbox = false
    private var requestGeneration = 0
    private var pendingUserItemID: UUID?
    private var serverHistorySyncInFlight = false
    private var pendingServerHistorySync = false
    private var heyMuseSubscriptions = Set<AnyCancellable>()
    private var callAutoDismissWork: DispatchWorkItem?
    private var cardTimerWorkItem: DispatchWorkItem?
    private var pendingCompletedTimerCard: MuseCard?
    lazy var heyMuseService = MuseWakeWordService()
    let chatAttachments = MuseChatAttachmentStore()

    init(environment: AppEnvironment) {
        self.environment = environment
        let history = environment.chatStore.load()
        chatItems = history
        var savedSessions = Self.loadChatSessions()
        Self.discoverChatSessions(in: history, sessions: &savedSessions)
        chatSessions = savedSessions
        activeChatSessionID = UserDefaults.standard.string(forKey: Self.activeChatSessionKey)
        for item in history {
            if let messageID = item.museMessageID { replyItemIDs[messageID] = item.id }
        }
        voiceRecordMode = UserDefaults.standard.string(forKey: Self.voiceRecordModeKey)
            .flatMap(MuseVoiceRecordMode.init(rawValue:)) ?? .tap
        isCloudSyncEnabled = environment.chatCloud.isEnabled
        isPeerSyncEnabled = UserDefaults.standard.object(forKey: Self.peerSyncKey) as? Bool ?? false
        keepScreenAwake = UserDefaults.standard.object(forKey: Self.keepScreenAwakeKey) as? Bool ?? true
        notifyMuseOnTimerEnd = UserDefaults.standard.object(forKey: Self.notifyMuseOnTimerEndKey) as? Bool ?? true
        let hasToken = environment.credentialStore.loadSDKToken() != nil
        let hasPairing = environment.credentialStore.loadDeviceCredentials() != nil
        tokenSaved = hasToken
        isPaired = hasPairing
        #if DEBUG
        // Lets a device that cannot be paired right now show the chat, to check iCloud history.
        if ProcessInfo.processInfo.arguments.contains("--history-only") {
            UserDefaults.standard.set(true, forKey: "debugHistoryOnly")
        }
        if UserDefaults.standard.bool(forKey: "debugHistoryOnly") { isPaired = true }
        #endif
        pairingState = environment.pairing.state
        runtimeState = environment.runtime.state
        networkName = CurrentWiFi.preferredSSID() ?? ""
        setupStep = hasToken ? 2 : 0

        refreshPermissions()
        refreshVoiceOutbox()
        bindServices()
        heyMuseService.onWakeWord = { [weak self] in self?.openVoiceCall() }
        heyMuseService.onDiagnostic = { [weak self] detail in
            self?.environment.diagnostics.record("wake_word", detail: detail)
        }
        heyMuseService.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.heyMuseStatus = $0 }
            .store(in: &heyMuseSubscriptions)
        heyMuseService.$isListening
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.heyMuseListening = $0 }
            .store(in: &heyMuseSubscriptions)
        chatAttachments.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &heyMuseSubscriptions)
        // The menu/Settings microphone and the in-call mute control are two views of one
        // persistent state. Seed the call before subscribing so the publisher's initial value
        // cannot turn a previously disabled microphone back on during launch.
        voiceCall.isMuted = MuseCallMicrophonePolicy.isMuted(microphoneEnabled: heyMuseEnabled)
        voiceCall.$isMuted
            .receive(on: DispatchQueue.main)
            .removeDuplicates()
            .sink { [weak self] muted in
                guard let self else { return }
                let enabled = MuseCallMicrophonePolicy.isMicrophoneEnabled(isMuted: muted)
                if self.heyMuseEnabled != enabled { self.heyMuseEnabled = enabled }
            }
            .store(in: &heyMuseSubscriptions)
        voiceCall.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in self?.handleVoiceCallPhaseChange(phase) }
            .store(in: &heyMuseSubscriptions)
        syncHeyMuse()
        refreshDocuments()
        chatTimeline.setActiveSession(activeChatSessionID)
        environment.runtime.setChatSession(activeChatSessionID)
        syncTimerCardLifecycle()
    }

    var deviceName: String { environment.identity.bluetoothName }

    var visibleChatItems: [MuseChatItem] { chatItems.filter { $0.sessionID == activeChatSessionID } }

    // Side-chat list helpers (kohaku): preview, unread count, rename. All local;
    // the gadget protocol cannot list the account's chats or read server titles.
    private static let chatLastSeenKey = "kohaku.chatLastSeen"
    func lastChatItem(sessionID: String?) -> MuseChatItem? {
        chatItems.last { $0.sessionID == sessionID && $0.author != .system && !$0.text.isEmpty }
    }
    func unreadChatCount(sessionID: String?) -> Int {
        guard sessionID != activeChatSessionID else { return 0 }
        let seen = (UserDefaults.standard.dictionary(forKey: Self.chatLastSeenKey) as? [String: Double])?[sessionID ?? "main"] ?? 0
        return chatItems.filter {
            $0.sessionID == sessionID && $0.author == .muse && $0.createdAt.timeIntervalSince1970 > seen
        }.count
    }
    func markChatSeen(_ sessionID: String?) {
        var seen = (UserDefaults.standard.dictionary(forKey: Self.chatLastSeenKey) as? [String: Double]) ?? [:]
        seen[sessionID ?? "main"] = Date().timeIntervalSince1970
        UserDefaults.standard.set(seen, forKey: Self.chatLastSeenKey)
        objectWillChange.send()
    }
    func renameChat(_ sessionID: String, title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let index = chatSessions.firstIndex(where: { $0.id == sessionID }) else { return }
        chatSessions[index].title = clean
        chatSessions[index].hasCustomTitle = true
        persistChatSessions()
    }

    var activeChatTitle: String {
        guard let activeChatSessionID else { return PalL10n.text("Основной чат") }
        return chatSessions.first(where: { $0.id == activeChatSessionID })?.title
            ?? PalL10n.text("Дополнительный чат")
    }

    var latestMuseReply: MuseChatItem? {
        visibleChatItems.last(where: { $0.author == .muse && !$0.text.isEmpty })
    }

    /// A newly paired gadget gets a chat of its own, named after it, so its messages, calls and
    /// Muse's replies stay out of the main chat. Muse creates the chat with its first message.
    private static let gadgetChatKey = "gadgetChatSession"
    func isGadgetChat(_ sessionID: String) -> Bool {
        UserDefaults.standard.string(forKey: Self.gadgetChatKey) == sessionID
    }
    func chatExistsOnServer(_ sessionID: String) -> Bool {
        chatItems.contains { $0.sessionID == sessionID && $0.museMessageID != nil }
    }
    func deleteSideChat(_ sessionID: String) {
        guard !isGadgetChat(sessionID) else { return }
        removeChatLocally(sessionID)
    }
    func ensureGadgetChat() {
        guard UserDefaults.standard.string(forKey: Self.gadgetChatKey) == nil else { return }
        let session = MuseChatSession(id: UUID().uuidString.lowercased(), title: environment.identity.displayName)
        UserDefaults.standard.set(session.id, forKey: Self.gadgetChatKey)
        UserDefaults.standard.set(true, forKey: Self.gadgetGreetingKey)
        chatSessions.append(session)
        persistChatSessions()
        selectChat(session.id)
        environment.diagnostics.record("gadget_chat", detail: "created")
    }

    /// The gadget chat's first message, sent once after a new pairing. Muse names a chat after its
    /// first message, so this gives the chat a name that says what it is, and tells Muse too.
    private static let gadgetGreetingKey = "gadgetChatGreetingPending"
    private func sendGadgetGreetingIfNeeded() {
        guard UserDefaults.standard.bool(forKey: Self.gadgetGreetingKey),
              let chat = UserDefaults.standard.string(forKey: Self.gadgetChatKey),
              activeChatSessionID == chat else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self,
                  self.canSendToMuse,
                  !self.isAwaitingReply,
                  self.activeChatSessionID == chat,
                  UserDefaults.standard.string(forKey: Self.gadgetChatKey) == chat,
                  UserDefaults.standard.bool(forKey: Self.gadgetGreetingKey) else { return }
            UserDefaults.standard.set(false, forKey: Self.gadgetGreetingKey)
            self.environment.diagnostics.record("gadget_chat", detail: "greeting")
            self.sendChat(PalL10n.format("gadget_chat.greeting_format", self.environment.identity.displayName))
        }
    }

    /// True once Muse has the open chat, that is, once a message in it has an ID from Muse.
    var openChatExistsInMuse: Bool {
        activeChatSessionID == nil || visibleChatItems.contains { $0.museMessageID != nil }
    }

    func createSideChat() {
        guard !isSendingChat, !isAwaitingReply else { return }
        let session = MuseChatSession(
            id: UUID().uuidString.lowercased(),
            title: PalL10n.text("Новый чат")
        )
        chatSessions.append(session)
        persistChatSessions()
        selectChat(session.id)
    }

    func selectChat(_ sessionID: String?) {
        guard !isSendingChat, !isAwaitingReply, activeChatSessionID != sessionID else { return }
        clearExperimentalOptions()
        activeChatSessionID = sessionID
        if let sessionID { UserDefaults.standard.set(sessionID, forKey: Self.activeChatSessionKey) }
        else { UserDefaults.standard.removeObject(forKey: Self.activeChatSessionKey) }
        chatTimeline = MuseChatTimeline()
        chatTimeline.setActiveSession(sessionID)
        isMuseThinking = false
        museActivity = nil
        chatTimeline.onNote = { [weak self] note in
            self?.environment.diagnostics.record("late", detail: note)
        }
        wireOtherChatActivity()
        wireOtherChatActivity()
        if let sessionID { otherChatActivity[sessionID] = nil }
        markChatSeen(sessionID)
        replyItemIDs = Dictionary(uniqueKeysWithValues: visibleChatItems.compactMap { item in
            item.museMessageID.map { ($0, item.id) }
        })
        environment.runtime.setChatSession(sessionID)
        if runtimeState == .registered && openChatExistsInMuse {
            syncServerHistory()
        }
    }

    func wireOtherChatActivity() {
        chatTimeline.onOtherSessionActivity = { [weak self] sessionID, text in
            guard let self, sessionID != self.activeChatSessionID else { return }
            if let text, !text.isEmpty { self.otherChatActivity[sessionID] = text }
            else { self.otherChatActivity[sessionID] = nil }
        }
    }

    func refreshDocuments() { documentFiles = environment.documents.files() }

    func loadChatAttachment(_ attachment: MuseSandboxAttachment, openWhenReady: Bool) {
        chatAttachments.loadIfNeeded(
            attachment,
            openWhenReady: openWhenReady,
            runtime: environment.runtime,
            documents: environment.documents,
            onDocumentsChanged: { [weak self] in self?.refreshDocuments() }
        )
    }

    func downloadDocument(_ name: String) {
        guard !isTransferringDocument, let remote = MuseDocumentPath.remotePath(name) else {
            documentStatus = PalL10n.text("Введите безопасное имя файла."); return
        }
        isTransferringDocument = true
        documentStatus = PalL10n.text("Получаем файл из Muse…")
        environment.runtime.readVMDocument(path: remote) { [weak self] result in
            guard let self else { return }
            self.isTransferringDocument = false
            switch result {
            case .success(let data):
                do {
                    _ = try self.environment.documents.save(data, named: remote)
                    self.refreshDocuments()
                    self.documentStatus = PalL10n.text("Файл сохранён на устройстве.")
                } catch { self.documentStatus = Self.describe(error) }
            case .failure(let error):
                if case MuseRuntimeError.requestFailed(403) = error { self.vmFilesAllowed = false }
                self.documentStatus = Self.describe(error)
            }
        }
    }

    func uploadDocument(_ url: URL) {
        guard !isTransferringDocument else { return }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty, data.count <= MuseDocumentPath.maxBytes,
              let remote = MuseDocumentPath.remotePath(url.lastPathComponent) else {
            documentStatus = PalL10n.text("Файл недоступен или больше 1 МБ."); return
        }
        isTransferringDocument = true
        documentStatus = PalL10n.text("Отправляем файл в Muse…")
        environment.runtime.writeVMDocument(path: remote, data: data) { [weak self] result in
            guard let self else { return }
            self.isTransferringDocument = false
            switch result {
            case .success:
                _ = try? self.environment.documents.save(data, named: remote)
                self.refreshDocuments()
                self.documentStatus = PalL10n.text("Файл доступен Muse.")
            case .failure(let error):
                if case MuseRuntimeError.requestFailed(403) = error { self.vmFilesAllowed = false }
                self.documentStatus = Self.describe(error)
            }
        }
    }

    func removeLocalDocument(_ url: URL) {
        environment.documents.remove(url)
        refreshDocuments()
    }

    private func persistChatSessions() {
        if let data = try? JSONEncoder().encode(chatSessions) {
            UserDefaults.standard.set(data, forKey: Self.chatSessionsKey)
        }
    }

    private static func loadChatSessions() -> [MuseChatSession] {
        guard let data = UserDefaults.standard.data(forKey: chatSessionsKey) else { return [] }
        return (try? JSONDecoder().decode([MuseChatSession].self, from: data)) ?? []
    }

    private static func discoverChatSessions(in items: [MuseChatItem], sessions: inout [MuseChatSession]) {
        let orderedIDs = items.compactMap(\.sessionID).reduce(into: [String]()) { ids, id in
            if !ids.contains(id) { ids.append(id) }
        }
        for id in orderedIDs {
            let title = automaticChatTitle(items.first { $0.sessionID == id && $0.author == .user }?.text)
                ?? automaticChatTitle(items.first { $0.sessionID == id }?.text)
                ?? PalL10n.text("Дополнительный чат")
            if let index = sessions.firstIndex(where: { $0.id == id }), !sessions[index].hasCustomTitle {
                sessions[index].title = title
            } else if !sessions.contains(where: { $0.id == id }) {
                sessions.append(MuseChatSession(id: id, title: title))
            }
        }
        if let data = try? JSONEncoder().encode(sessions) { UserDefaults.standard.set(data, forKey: chatSessionsKey) }
    }

    private static func automaticChatTitle(_ text: String?) -> String? {
        guard let text else { return nil }
        let clean = text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return clean.count <= 42 ? clean : String(clean.prefix(41)) + "…"
    }

    var pairedAccount: String? {
        let value = environment.credentialStore.loadDeviceCredentials()?.username ?? ""
        return value.isEmpty ? nil : value
    }

    /// The UI can be opened in a debug history-only mode without a real Muse pairing.
    /// Settings must describe the stored credentials, never that temporary navigation state.
    var hasStoredPairing: Bool {
        environment.credentialStore.loadDeviceCredentials() != nil
    }

    var currentSSIDWasDetected: Bool {
        guard let detected = CurrentWiFi.ssid() else { return false }
        return detected == networkName
    }

    func bindServices() {
        MuseSystemCommandBridge.shared.onStartCall = { [weak self] in
            self?.startCallInOpenChat()
        }
        MuseSystemCommandBridge.shared.onEndCall = { [weak self] in
            self?.endCall()
        }
        MuseSystemCommandBridge.shared.onToggleMute = { [weak self] in
            guard let self, self.voiceCall.phase.isActive else { return nil }
            self.voiceCall.isMuted.toggle()
            return self.voiceCall.isMuted
        }
        MuseSystemCommandBridge.shared.onNewSideChat = { [weak self] in
            self?.createSideChat()
        }
        environment.onPairingRemoved = { [weak self] in self?.didRemovePairing() }
        environment.onPairingRemovalFailure = { [weak self] in
            self?.alertMessage = PalL10n.text("Не удалось удалить пару. Повторите попытку.")
        }
        environment.isCallActive = { [weak self] in
            self?.voiceCall.phase.isActive == true
        }
        environment.shortcuts.waitForCallSpeechPause = { [weak self] ready in
            guard let self else { ready(); return }
            self.voiceCall.waitUntilSpeechPauses(completion: ready)
        }
        environment.shortcuts.onShortcutTransitionChanged = { [weak self] inFlight in
            self?.voiceCall.setShortcutMicMuted(inFlight)
        }
        environment.shortcuts.onTrace = { [weak self] step in
            self?.environment.diagnostics.record("shortcut", detail: step)
        }
        environment.nativeServices.onRemoteStartCall = { [weak self] in
            self?.startRemoteCall() ?? false
        }
        environment.nativeServices.onRemoteHangUp = { [weak self] in
            self?.voiceCall.requestRemoteHangUp() ?? false
        }
        environment.nativeServices.onRemoteSetCallMuted = { [weak self] muted in
            guard let self, self.voiceCall.phase.isActive else { return false }
            self.voiceCall.isMuted = muted
            return true
        }
        environment.nativeServices.callStatusProvider = { [weak self] in
            guard let self else { return ["in_call": false, "call_phase": "idle"] }
            let phaseName: String
            switch self.voiceCall.phase {
            case .idle: phaseName = "idle"
            case .connecting: phaseName = "connecting"
            case .listening: phaseName = "listening"
            case .thinking: phaseName = "thinking"
            case .speaking: phaseName = "speaking"
            case .ended: phaseName = "ended"
            }
            return [
                "in_call": self.voiceCall.phase.isActive,
                "call_phase": phaseName,
                "is_video_call": self.voiceCall.isVideoCall,
                "mic_muted": self.voiceCall.isMuted,
                "speaker_muted": self.voiceCall.isSpeakerMuted,
                "video_hidden": self.voiceCall.isVideoHidden,
                "wake_word_enabled": self.heyMuseEnabled,
                "wake_word_listening": self.heyMuseListening,
            ]
        }
        environment.nativeServices.onCameraPhotoCaptured = nil
        environment.pairing.onStateChange = { [weak self] state in
            guard let self else { return }
            self.pairingState = state
            self.environment.diagnostics.record("pairing_state", detail: MuseDiagnostics.label(state))
            if state == .paired {
                withAnimation(.easeInOut) { self.isPaired = true }
                self.applyIdleTimerPolicy()
            }
        }
        environment.pairing.onNewPairing = { [weak self] in
            guard let self else { return }
            do {
                try self.environment.voiceOutbox.clear()
                self.refreshVoiceOutbox()
            } catch {
                self.environment.diagnostics.record("voice_outbox", detail: "failure:clear_on_pair")
            }
            self.ensureGadgetChat()
        }
        environment.pairing.onLog = { [weak self] message in
            guard let self else { return }
            self.diagnostics.append(message)
            if self.diagnostics.count > 80 { self.diagnostics.removeFirst() }
        }
        environment.runtime.onStateChange = { [weak self] state in
            guard let self else { return }
            self.runtimeState = state
            switch state {
            case .failed:
                // The runtime reports the cause at the failure site, before the state can change again.
                break
            default:
                self.environment.diagnostics.record("runtime_state", detail: MuseDiagnostics.label(state))
            }
            if state == .registered {
                self.sendGadgetGreetingIfNeeded()
                self.pruneDeletedChats()
                self.syncServerHistory()
                self.drainVoiceOutbox()
                self.flushPendingCompletedTimer()
                self.environment.runtime.probeFileAccess { [weak self] allowed in
                    if let allowed { self?.vmFilesAllowed = allowed }
                }
            }
            self.updateCallReadiness(state)
        }
        environment.runtime.onDiagnosticFailure = { [weak self] reason, willRetry in
            self?.environment.diagnostics.record(
                "runtime_state", detail: MuseDiagnostics.runtimeFailureDetail(reason, willRetry: willRetry)
            )
        }
        environment.runtime.onLog = { [weak self] message in
            guard let self else { return }
            self.diagnostics.append(message)
            if self.diagnostics.count > 80 { self.diagnostics.removeFirst() }
        }
        environment.approvals.onPromptChange = { [weak self] prompt in
            self?.approvalPrompt = prompt
        }
        environment.grants.onChange = { [weak self] in self?.refreshGrants() }
        refreshGrants()
        NotificationCenter.default.addObserver(
            forName: .museCardChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.card = note.object as? MuseCard
        }
        chatTimeline.onNote = { [weak self] note in
            self?.environment.diagnostics.record("late", detail: note)
        }
        environment.runtime.onChatRecord = { [weak self] record in
            guard let self else { return }
            self.apply(self.chatTimeline.feed(record))
        }
        environment.runtime.onAgentIdentity = { [weak self] identity in
            self?.agentIdentity = identity
        }
        NotificationCenter.default.addObserver(
            forName: .museAgentNameChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let name = note.object as? String { self?.agentIdentity = MuseAgentIdentity(name: name) }
        }
        environment.runtime.onCommandFinished = { [weak self] command, succeeded in
            self?.showToast(for: command, succeeded: succeeded)
            self?.environment.diagnostics.record("command_finish", detail: "\(command.prefix(96)):\(succeeded ? "success" : "failure")")
        }
        if runtimeState == .registered { drainVoiceOutbox() }
        agentAvatar = environment.vmImages.currentAvatar()
        reloadAvatarAnimations()
        refreshBattery()
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshBattery()
            }
        }
        for name in [UIScreen.brightnessDidChangeNotification, Notification.Name.museBrightnessChanged] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.screenBrightness = Double(UIScreen.main.brightness)
            }
        }
        NotificationCenter.default.addObserver(
            forName: .museSpeechVolumeChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.speechVolume = Double(MuseSpeechVolume.current)
        }
        NotificationCenter.default.addObserver(
            forName: .museDrawnImageChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.drawnImage = note.object as? UIImage
        }
        NotificationCenter.default.addObserver(
            forName: .museDeviceAudioChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.deviceAudio = note.object as? MuseDeviceAudio
        }
        NotificationCenter.default.addObserver(
            forName: .museAvatarChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.agentAvatar = self.environment.vmImages.currentAvatar()
            self.avatarRequested = false
            self.reloadAvatarAnimations()
        }
        NotificationCenter.default.addObserver(
            forName: .museAvatarPreparing,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.avatarsPreparing = note.object as? Int ?? 0
        }
        NotificationCenter.default.addObserver(
            forName: .museAvatarPlay,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let request = note.object as? MuseAvatarPlayRequest else { return }
            self?.avatarOneShot = request.name
            DispatchQueue.main.asyncAfter(deadline: .now() + request.duration) {
                if self?.avatarOneShot == request.name { self?.avatarOneShot = nil }
            }
        }
        applyIdleTimerPolicy()
        publishWidget()
        MuseWidgetPublisher.publishAvatar(environment.vmImages.currentAvatar())
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.environment.chatStore.flush()
                self?.environment.chatCloud.flush()
                self?.environment.chatPeers.stop()
            }
        }
        environment.chatPeers.onHistory = { [weak self] history in self?.applyRemoteHistory(history) }
        environment.chatPeers.onPeerCountChange = { [weak self] count in self?.nearbyGadgetCount = count }
        environment.chatPeers.onLog = { [weak self] message in
            guard let self else { return }
            self.diagnostics.append(message)
            if self.diagnostics.count > 80 { self.diagnostics.removeFirst() }
        }
        environment.chatPeers.publish(chatItems, clearedBefore: environment.chatCloud.clearedBefore)
        startPeerSyncIfAllowed()
        environment.chatCloud.onRemoteChange = { [weak self] in self?.applyCloudHistory() }
        environment.chatCloud.start()
        applyCloudHistory()
        environment.chatCloud.publish(chatItems)
        NotificationCenter.default.addObserver(
            forName: .museCaptionChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.caption = note.object as? String ?? ""
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.environment.runtime.resumeIfNeeded()
            if self.voiceCall.phase.isActive {
                if self.callIsInline, !self.isVoiceCallOpen {
                    self.isVoiceCallOpen = true
                }
                return
            }
            if self.runtimeState == .registered { self.syncServerHistory() }
            self.environment.chatCloud.synchronize()
            self.applyCloudHistory()
            self.startPeerSyncIfAllowed()
            self.syncTimerCardLifecycle()
            guard self.waitingForSettingsReturn else { return }
            self.waitingForSettingsReturn = false
            self.refreshPermissions()
        }
    }

    func refreshPermissions() {
        permissionStates = Dictionary(uniqueKeysWithValues: AppPermission.allCases.map {
            ($0, environment.permissions.status(for: $0))
        })
        environment.permissions.refreshNotificationsStatus { [weak self] state in
            self?.permissionStates[.notifications] = state
        }
    }

    func request(_ permission: AppPermission) {
        environment.diagnostics.record("permission_request", detail: String(describing: permission))
        if permissionStates[permission] == .denied {
            openSystemSettings()
            return
        }
        environment.permissions.request(permission) { [weak self] state in
            self?.permissionStates[permission] = state
            self?.environment.diagnostics.record("permission_result", detail: "\(String(describing: permission)):\(String(describing: state))")
            if permission == .location, state == .granted {
                self?.refreshNetworkName()
            }
        }
    }

    func refreshNetworkName() {
        if let detected = CurrentWiFi.ssid() { networkName = detected }
    }

    func openSystemSettings() {
        waitingForSettingsReturn = true
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    func saveNetworkName() {
        let clean = networkName.trimmingCharacters(in: .whitespacesAndNewlines)
        networkName = clean
        CurrentWiFi.saveFallbackSSID(clean)
    }

    func pasteToken() {
        guard let value = UIPasteboard.general.string, !value.isEmpty else {
            alertMessage = PalL10n.text("В буфере обмена нет текста. Скопируйте SDK Token и попробуйте ещё раз.")
            return
        }
        tokenDraft = value.trimmingCharacters(in: .whitespacesAndNewlines)
        saveToken()
    }

    @discardableResult
    func saveToken() -> Bool {
        let candidate = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try environment.pairing.saveSDKToken(candidate)
            startPeerSyncIfAllowed()
            if UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) == candidate {
                UIPasteboard.general.string = ""
            }
            tokenDraft = ""
            tokenSaved = true
            isEditingToken = false
            return true
        } catch {
            alertMessage = PalL10n.text("Этот SDK Token не похож на действующий ключ Muse. Скопируйте его целиком, без пробелов.")
            return false
        }
    }

    func beginTokenReplacement() {
        isSettingsOpen = false
        tokenDraft = ""
        isEditingToken = true
        isPaired = false
        setupStep = 1
    }

    func cancelTokenReplacement() {
        tokenDraft = ""
        isEditingToken = false
    }

    func startPairing() {
        saveNetworkName()
        environment.diagnostics.record("pairing_start")
        environment.pairing.start()
    }

    func stopPairing() {
        environment.diagnostics.record("pairing_stop")
        environment.pairing.stop()
    }

    func requestAvatar() {
        avatarRequested = true
        sendChat(PalL10n.format("avatar.request_format", environment.identity.displayName))
    }

    /// What the avatar should be doing now. A movement Muse asked for wins until it has played.
    var avatarAnimationName: String {
        avatarOneShot ?? avatarState.rawValue
    }

    private var avatarState: MuseAvatarState {
        if deviceAudio == .speaking { return .speaking }
        if deviceAudio == .listening || isRecordingVoice { return .listening }
        return isAwaitingReply || isMuseThinking || museActivity != nil ? .thinking : .idle
    }

    private func reloadAvatarAnimations() {
        avatarFiles = environment.vmImages.avatarVideoFiles()
        avatarVersion = UUID()
        refreshAvatarBackground()
    }

    private func refreshAvatarBackground() {
        let sampled = avatarFiles[MuseAvatarState.idle.rawValue]
            .flatMap { MuseVMImageService.backgroundColor(ofVideoAt: $0) }
            ?? agentAvatar.flatMap { MuseVMImageService.backgroundColor(from: $0) }
        if let cg = sampled {
            avatarBackgroundColor = Color(cg)
        } else {
            avatarBackgroundColor = MuseVMImageService.currentAppearanceIsDark ? .black : .white
        }
        Logger(subsystem: "com.exrector.MuseGadgetLegacy", category: "avatar")
            .info("avatar background dark=\(MuseVMImageService.currentAppearanceIsDark, privacy: .public) sampled=\(sampled != nil, privacy: .public)")
        NotificationCenter.default.post(
            name: .museAvatarBackgroundChanged, object: UIColor(avatarBackgroundColor)
        )
    }

    /// Appearance changed: re-pick the server's light/dark avatar variants and refresh the backdrop.
    func refreshAvatarAppearance() {
        refreshAvatarBackground()
        environment.vmImages.syncFromVM()
    }

    var chatStatus: String {
        switch deviceAudio {
        case .speaking: return PalL10n.text("Говорит")
        case .listening: return PalL10n.text("Слушает")
        case nil: break
        }
        if isRecordingVoice { return PalL10n.text("Слушает") }
        if let activity = museActivity, !activity.isEmpty { return activity }
        if showsThinkingBubble { return PalL10n.text("Думает…") }
        return runtimeState == .registered
            ? PalL10n.text("Подключено")
            : runtimeState.shortTitle
    }

    func clearAvatar() {
        environment.vmImages.clearAvatar()
    }

    func setScreenBrightness(_ level: Double) {
        screenBrightness = level
        UIScreen.main.brightness = CGFloat(level)
    }

    func setSpeechVolume(_ volume: Double) {
        speechVolume = volume
        MuseSpeechVolume.set(Int(volume.rounded()))
    }

    private func refreshBattery() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        batterySummary = MuseDeviceSummary.text(
            batteryLevel: UIDevice.current.batteryLevel,
            batteryState: UIDevice.current.batteryState,
            freeBytes: (try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()))?[.systemFreeSize] as? Int64
        )
    }

    private func showToast(for command: String, succeeded: Bool) {
        guard let toast = MuseCommandToast(command: command, succeeded: succeeded) else { return }
        commandToast = toast
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.commandToast?.id == toast.id { self?.commandToast = nil }
        }
    }

    func sendChat(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, canSendToMuse else { return }
        let item = MuseChatItem(author: .user, text: clean, sessionID: activeChatSessionID)
        environment.diagnostics.record("chat_send", detail: activeChatSessionID == nil ? "main" : "side")
        chatItems.append(item)
        pendingUserItemID = item.id
        let generation = beginRequest()
        environment.runtime.sendChat(clean, sessionID: activeChatSessionID) { [weak self] result in
            self?.finishRequest(result, generation: generation)
        }
    }

    func clearVoiceOutbox() {
        do {
            try environment.voiceOutbox.clear()
            refreshVoiceOutbox()
            environment.diagnostics.record("voice_outbox", detail: "cleared_by_user")
        } catch {
            environment.diagnostics.record("voice_outbox", detail: "failure:clear_by_user")
            alertMessage = PalL10n.text("Не удалось очистить очередь голосовых заметок.")
        }
    }

    private func refreshVoiceOutbox() {
        do {
            let outbox = try environment.voiceOutbox.snapshot()
            voiceOutboxPendingCount = outbox.entries.filter { $0.state == .pending }.count
            voiceOutboxSendingCount = outbox.entries.filter { $0.state == .sending }.count
            voiceOutboxUncertainCount = outbox.entries.filter { $0.state == .uncertain }.count
        } catch {
            voiceOutboxPendingCount = 0
            voiceOutboxSendingCount = 0
            voiceOutboxUncertainCount = 0
            environment.diagnostics.record("voice_outbox", detail: "failure:load")
        }
    }

    private func drainVoiceOutbox() {
        guard offlineVoiceQueueEnabled, runtimeState == .registered, !isSendingChat, !isDrainingVoiceOutbox,
              environment.voiceOutbox.isAvailable else { return }
        do {
            guard let next = try environment.voiceOutbox.snapshot().entries.first(where: { $0.state == .pending }) else {
                return
            }
            let entry = try environment.voiceOutbox.begin(id: next.id)
            isDrainingVoiceOutbox = true
            refreshVoiceOutbox()
            let item = MuseChatItem(
                author: .user,
                text: PalL10n.format("voice.note_format", entry.durationSeconds),
                sessionID: entry.chatID.isEmpty ? nil : entry.chatID
            )
            chatItems.append(item)
            pendingUserItemID = item.id
            let generation = beginRequest()
            environment.runtime.sendVoiceNote(
                wav: entry.wav,
                sessionID: entry.chatID.isEmpty ? nil : entry.chatID,
                shortReply: shortVoiceReplies
            ) { [weak self] result in
                guard let self else { return }
                DispatchQueue.main.async {
                    let acknowledged: Bool
                    if case .success = result { acknowledged = true } else { acknowledged = false }
                    do {
                        try self.environment.voiceOutbox.finish(id: entry.id, acknowledged: acknowledged)
                    } catch {
                        self.environment.diagnostics.record("voice_outbox", detail: "failure:save_result")
                    }
                    self.isDrainingVoiceOutbox = false
                    self.refreshVoiceOutbox()
                    self.finishRequest(result, generation: generation)
                    self.drainVoiceOutbox()
                }
            }
        } catch {
            environment.diagnostics.record("voice_outbox", detail: "failure:send_pending")
            refreshVoiceOutbox()
        }
    }

    func sendPhoto(_ image: UIImage, caption: String) {
        guard canSendToMuse else { return }
        environment.diagnostics.record("photo_send")
        let clean = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let generation = beginRequest()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let original = image.jpegData(compressionQuality: 0.95)
            let jpeg = original.flatMap { MuseJPEG.bounded($0, maxBytes: 1_048_576, maxDimension: 1_600) }
            let preview = jpeg
                .flatMap { MuseJPEG.bounded($0, maxBytes: 128 * 1024, maxDimension: 640) }
                .flatMap(UIImage.init(data:))
            DispatchQueue.main.async {
                guard let self else { return }
                guard let jpeg else {
                    self.finishRequest(.failure(MuseRuntimeError.payloadTooLarge), generation: generation)
                    return
                }
                let item = MuseChatItem(
                    author: .user,
                    text: clean,
                    image: preview,
                    sessionID: self.activeChatSessionID
                )
                self.chatItems.append(item)
                self.pendingUserItemID = item.id
                self.environment.runtime.sendImage(
                    jpeg: jpeg,
                    message: clean,
                    sessionID: self.activeChatSessionID
                ) { [weak self] result in
                    self?.finishRequest(result, generation: generation)
                }
            }
        }
    }

    func sendDocument(_ url: URL) {
        guard canSendToMuse else { return }
        environment.diagnostics.record("document_send")
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty, data.count <= 2 * 1024 * 1024 else {
            alertMessage = PalL10n.text("Документ недоступен или больше 2 МБ.")
            return
        }
        let filename = url.lastPathComponent.isEmpty ? "document" : url.lastPathComponent
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let item = MuseChatItem(
            author: .user,
            text: "📎 " + filename,
            sessionID: activeChatSessionID
        )
        chatItems.append(item)
        pendingUserItemID = item.id
        let generation = beginRequest()
        environment.runtime.sendDocument(
            data: data,
            filename: filename,
            mimeType: mime,
            sessionID: activeChatSessionID
        ) { [weak self] result in
            self?.finishRequest(result, generation: generation)
        }
    }

    var canSendToMuse: Bool {
        runtimeState == .registered && !isSendingChat
    }

    var canRecordVoiceNote: Bool {
        canSendToMuse || (offlineVoiceQueueEnabled && environment.voiceOutbox.isAvailable)
    }

    var canSubmitVoiceNote: Bool {
        canSendToMuse || (offlineVoiceQueueEnabled && environment.voiceOutbox.isAvailable)
    }

    var voiceOutboxStatus: String {
        guard environment.voiceOutbox.isAvailable else {
            return PalL10n.text("Защищённое хранилище очереди недоступно.")
        }
        return PalL10n.format(
            "voice.outbox_status_format",
            voiceOutboxPendingCount,
            voiceOutboxSendingCount,
            voiceOutboxUncertainCount
        )
    }

    var canUseCamera: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
            && environment.permissions.status(for: .camera) != .denied
            && environment.permissions.status(for: .camera) != .restricted
    }

    func explainCameraUnavailable() {
        alertMessage = PalL10n.text("Камера недоступна. Разрешите доступ к камере в системных настройках.")
    }

    func beginHeldVoiceRecording() {
        guard canRecordVoiceNote, !isRecordingVoice else { return }
        switch environment.permissions.status(for: .microphone) {
        case .granted:
            startVoiceRecording()
        case .notDetermined:
            // The prompt takes the finger off the button, so recording starts on the next press.
            environment.permissions.request(.microphone) { [weak self] state in
                self?.permissionStates[.microphone] = state
            }
        default:
            alertMessage = PalL10n.text("Микрофон недоступен. Разрешите доступ к микрофону в системных настройках.")
        }
    }

    func endHeldVoiceRecording() {
        guard isRecordingVoice else { return }
        environment.nativeServices.stopVoiceRecording()
    }

    func toggleVoiceRecording() {
        if isRecordingVoice {
            environment.nativeServices.stopVoiceRecording()
            return
        }
        guard canRecordVoiceNote else { return }
        switch environment.permissions.status(for: .microphone) {
        case .granted:
            startVoiceRecording()
        case .notDetermined:
            environment.permissions.request(.microphone) { [weak self] state in
                self?.permissionStates[.microphone] = state
                if state == .granted { self?.startVoiceRecording() }
            }
        default:
            alertMessage = PalL10n.text("Микрофон недоступен. Разрешите доступ к микрофону в системных настройках.")
        }
    }

    private func startVoiceRecording() {
        KohakuIrodoriVoice.shared.stop()
        environment.diagnostics.record("voice_record_start")
        pendingVoiceNote = nil
        isRecordingVoice = true
        recordingSeconds = 0
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.recordingSeconds += 1
        }
        environment.nativeServices.recordVoiceNote { [weak self] result in
            self?.finishVoiceRecording(result)
        }
    }

    private func finishVoiceRecording(_ result: CommandResult) {
        recordingTimer?.invalidate()
        recordingTimer = nil
        isRecordingVoice = false
        guard result.success,
              let encoded = result.value["data_base64"] as? String,
              let wav = Data(base64Encoded: encoded) else {
            let detail = result.success ? "failure:invalid_audio" : MuseDiagnostics.voiceRecordingFailureDetail(result)
            environment.diagnostics.record("voice_record_finish", detail: detail)
            chatItems.append(MuseChatItem(author: .system, text: PalL10n.text("Не удалось записать голосовую заметку.")))
            return
        }
        let durationMS = result.value["duration_ms"] as? Int ?? 0
        guard durationMS >= 500, canSubmitVoiceNote else {
            let detail = durationMS < 500 ? "discarded:too_short" : "failure:send_unavailable"
            environment.diagnostics.record("voice_record_finish", detail: detail)
            if voiceRecordMode == .hold { showVoiceHint(PalL10n.text("Удерживайте кнопку, чтобы говорить")) }
            return
        }
        environment.diagnostics.record("voice_record_finish", detail: "success")
        let note = MusePendingVoiceNote(wav: wav, seconds: max(durationMS / 1_000, 1))
        if confirmsVoiceNotes {
            pendingVoiceNote = note
        } else if !submit(note) {
            pendingVoiceNote = note
        }
    }

    func sendPendingVoiceNote() {
        guard let note = pendingVoiceNote, canSubmitVoiceNote, submit(note) else { return }
        pendingVoiceNote = nil
    }

    private func submit(_ note: MusePendingVoiceNote) -> Bool {
        if offlineVoiceQueueEnabled, environment.voiceOutbox.isAvailable {
            do {
                _ = try environment.voiceOutbox.enqueue(
                    chatID: activeChatSessionID ?? "",
                    wav: note.wav,
                    durationSeconds: note.seconds
                )
                environment.diagnostics.record("voice_outbox", detail: "queued")
                refreshVoiceOutbox()
                showVoiceHint(PalL10n.text("Голосовая заметка добавлена в очередь."))
                drainVoiceOutbox()
                return true
            } catch {
                environment.diagnostics.record("voice_outbox", detail: "failure:enqueue")
                alertMessage = PalL10n.text("Не удалось сохранить голосовую заметку в защищённую очередь.")
                return false
            }
        }
        guard canSendToMuse else { return false }
        sendImmediately(note)
        return true
    }

    private func sendImmediately(_ note: MusePendingVoiceNote) {
        environment.diagnostics.record("voice_send")
        let item = MuseChatItem(
            author: .user,
            text: PalL10n.format("voice.note_format", note.seconds),
            sessionID: activeChatSessionID
        )
        chatItems.append(item)
        pendingUserItemID = item.id
        let generation = beginRequest()
        environment.runtime.sendVoiceNote(
            wav: note.wav,
            sessionID: activeChatSessionID,
            shortReply: shortVoiceReplies
        ) { [weak self] result in
            self?.finishRequest(result, generation: generation)
        }
    }

    private func showVoiceHint(_ text: String) {
        voiceHint = text
        voiceHintReset?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.voiceHint = nil }
        voiceHintReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func startPeerSyncIfAllowed() {
        if isPeerSyncEnabled, let token = environment.credentialStore.loadSDKToken() {
            environment.chatPeers.start(token: token)
        } else {
            environment.chatPeers.stop()
        }
    }

    private func applyCloudHistory() {
        if let remote = environment.chatCloud.remoteHistory() { applyRemoteHistory(remote) }
    }

    private func applyRemoteHistory(_ remote: MuseSyncedHistory) {
        let cloud = environment.chatCloud
        let merged = MuseChatMerge.merge(local: chatItems, remote: remote, clearedBefore: cloud.clearedBefore)
        cloud.clearedBefore = merged.clearedBefore
        let fingerprint = { (items: [MuseChatItem]) in items.map { "\($0.id)|\($0.updatedAt.timeIntervalSince1970)" } }
        guard fingerprint(merged.items) != fingerprint(chatItems) else { return }
        let previousItems = chatItems
        chatItems = merged.items
        speakNewSyncedReply(old: previousItems, new: merged.items)
        replyItemIDs.removeAll()
        for item in merged.items {
            if let messageID = item.museMessageID { replyItemIDs[messageID] = item.id }
        }
    }

    var peerSyncStatus: String {
        guard isPeerSyncEnabled else { return PalL10n.text("Гаджеты в вашей сети не обмениваются историей.") }
        guard environment.credentialStore.loadSDKToken() != nil else {
            return PalL10n.text("Сначала сохраните SDK Token: по нему гаджеты узнают друг друга.")
        }
        let state = nearbyGadgetCount > 0
            ? PalL10n.format("peer.count_format", nearbyGadgetCount)
            : PalL10n.text("Других гаджетов рядом пока нет.")
        return state + " " + PalL10n.text("Текст чата передаётся в зашифрованном виде напрямую гаджетам с тем же SDK Token, пока приложение открыто на обоих. Apple ID может быть разным.")
    }

    var cloudSyncStatus: String {
        guard isCloudSyncEnabled else { return PalL10n.text("Текст чата хранится только на этом устройстве.") }
        guard environment.chatCloud.isAccountAvailable else {
            return PalL10n.text("На устройстве не выполнен вход в iCloud, поэтому синхронизация не работает.")
        }
        return PalL10n.text("Текст чата появится на устройствах с тем же Apple ID, обычно в течение нескольких минут. Фото остаются там, где их сделали.")
    }

    @discardableResult
    private func beginRequest() -> Int {
        KohakuIrodoriVoice.shared.stop()
        clearExperimentalOptions()
        requestGeneration += 1
        chatTimeline.expectRequest()
        isSendingChat = true
        isAwaitingReply = true
        museActivity = nil
        museActivitySince = Date()
        return requestGeneration
    }

    private func finishRequest(_ result: Result<[String: Any], Error>, generation: Int) {
        guard generation == requestGeneration else { return }
        isSendingChat = false
        switch result {
        case .success(let response):
            environment.diagnostics.record("request_finish", detail: "success")
            let payload = response["result"] as? [String: Any] ?? response
            if let messageID = (payload["message_id"] as? String) ?? (payload["reply_to_message_id"] as? String),
               let itemID = pendingUserItemID,
               let index = chatItems.firstIndex(where: { $0.id == itemID }) {
                chatItems[index].museMessageID = messageID
            }
            pendingUserItemID = nil
            apply(chatTimeline.acknowledge(response))
        case .failure(let error):
            environment.diagnostics.record("request_finish", detail: MuseDiagnostics.requestFailureDetail(error))
            pendingUserItemID = nil
            chatTimeline.abandonRequest()
            finishWaitingForReply()
            chatItems.append(MuseChatItem(
                author: .system,
                text: Self.describe(error),
                sessionID: activeChatSessionID
            ))
            if isKohakuPhoneOpen { kohakuPhone.handleSendFailure(Self.describe(error)) }
        }
        drainVoiceOutbox()
        flushPendingCompletedTimer()
    }

    private func finishWaitingForReply() {
        isAwaitingReply = false
        isMuseThinking = false
        museActivity = nil
        museActivitySince = nil
        markChatSeen(activeChatSessionID)
    }

    private func apply(_ updates: [MuseChatUpdate]) {
        for update in updates {
            switch update {
            case .userMessage(let messageID, let text):
                if let itemID = replyItemIDs[messageID],
                   let index = chatItems.firstIndex(where: { $0.id == itemID }) {
                    chatItems[index].text = text
                } else if let pendingID = pendingUserItemID,
                          let index = chatItems.firstIndex(where: { $0.id == pendingID && $0.museMessageID == nil }) {
                    chatItems[index].museMessageID = messageID
                    replyItemIDs[messageID] = chatItems[index].id
                    pendingUserItemID = nil
                } else if let index = chatItems.lastIndex(where: {
                    $0.sessionID == activeChatSessionID && $0.author == .user && $0.museMessageID == nil
                        && $0.text == text && abs($0.createdAt.timeIntervalSinceNow) < 30
                }) {
                    chatItems[index].museMessageID = messageID
                    replyItemIDs[messageID] = chatItems[index].id
                    liveCallItemIDs.remove(chatItems[index].id)
                } else if !text.isEmpty {
                    let item = MuseChatItem(
                        author: .user,
                        text: text,
                        museMessageID: messageID,
                        sessionID: activeChatSessionID
                    )
                    replyItemIDs[messageID] = item.id
                    chatItems.append(item)
                }
            case .reply(let messageID, let text, let done):
                if let itemID = replyItemIDs[messageID],
                   let index = chatItems.firstIndex(where: { $0.id == itemID }) {
                    chatItems[index].text = text
                } else if !text.isEmpty,
                          let standIn = chatItems.lastIndex(where: {
                              liveCallItemIDs.contains($0.id) && $0.author == .muse
                                  && $0.sessionID == activeChatSessionID
                                  && ($0.text == text || text.hasPrefix($0.text) || $0.text.hasPrefix(text))
                          }) {
                    chatItems[standIn].text = text
                    chatItems[standIn].museMessageID = messageID
                    replyItemIDs[messageID] = chatItems[standIn].id
                    liveCallItemIDs.remove(chatItems[standIn].id)
                } else if !text.isEmpty {
                    let item = MuseChatItem(
                        author: .muse,
                        text: text,
                        museMessageID: messageID,
                        sessionID: activeChatSessionID
                    )
                    let keys = Self.resourceKeys(in: text)
                    if !keys.isEmpty {
                        pruneDuplicatePresentationItems(matching: keys, in: activeChatSessionID)
                    }
                    replyItemIDs[messageID] = item.id
                    chatItems.append(item)
                }
                if done {
                    finishWaitingForReply()
                    if voiceCall.isAwaitingRemoteHangUp { voiceCall.notifyServerTurnSettled() }
                    speakReplyWithIrodori(id: messageID, text: text)
                }
                else if !text.isEmpty {
                    isMuseThinking = false
                    museActivity = nil
                    if isKohakuPhoneOpen { kohakuPhone.handlePartialReply(text) }
                }
            case .lateReply(let messageID, let text, let done):
                if let itemID = replyItemIDs[messageID],
                   let index = chatItems.firstIndex(where: { $0.id == itemID }) {
                    chatItems[index].text = text
                } else if !text.isEmpty {
                    let item = MuseChatItem(author: .muse, text: text, museMessageID: messageID, sessionID: activeChatSessionID)
                    let keys = Self.resourceKeys(in: text)
                    if !keys.isEmpty {
                        pruneDuplicatePresentationItems(matching: keys, in: activeChatSessionID)
                    }
                    replyItemIDs[messageID] = item.id
                    chatItems.append(item)
                    environment.diagnostics.record("late_reply")
                }
                if done { speakReplyWithIrodori(id: messageID, text: text) }
                else if isKohakuPhoneOpen, !text.isEmpty { kohakuPhone.handlePartialReply(text) }
            case .presentation(let id, let text, let late):
                guard replyItemIDs[id] == nil else { break }
                let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                let marker = PalL10n.text(String(lines.first ?? ""))
                let body = lines.count > 1 ? "\n" + lines[1] : ""
                let fullText = marker + body
                let keys = Self.resourceKeys(in: fullText)
                if !keys.isEmpty && hasRecentMuseResource(keys, in: activeChatSessionID) {
                    break
                }
                let item = MuseChatItem(author: .muse, text: fullText, museMessageID: id, sessionID: activeChatSessionID)
                replyItemIDs[id] = item.id
                chatItems.append(item)
                environment.diagnostics.record("presentation", detail: late ? "late" : "current")
            case .replyQuestion(let question):
                let key = optionKey(question)
                if question.hasSelection {
                    if consumedOptionKeys.count < 1024 { consumedOptionKeys.insert(key) }
                    if experimentalReplyQuestion.map({ optionKey($0) }) == key { clearExperimentalOptions() }
                    break
                }
                guard Self.experimentalOptionsEnabled, question.chatID == activeChatSessionID,
                      consumedOptionKeys.count < 1024,
                      !consumedOptionKeys.contains(key) else { break }
                experimentalReplyQuestion = question
                experimentalOptionGate = MuseReplySelectionGate(question: question)
            case .otherMessage:
                syncServerHistory()
            case .activity(let text):
                if let text {
                    isMuseThinking = true
                    if museActivitySince == nil { museActivitySince = Date() }
                    museActivity = text.isEmpty ? nil : text
                } else {
                    isMuseThinking = false
                    museActivity = nil
                    museActivitySince = nil
                }
            case .finished:
                finishWaitingForReply()
                if voiceCall.isAwaitingRemoteHangUp { voiceCall.notifyServerTurnSettled() }
            }
        }
    }

    /// Stops waiting, not Muse: Muse has no cancel route for chat, so its reply still arrives over `/chat/subscribe`.
    func stopCurrentReply() {
        guard isSendingChat || isAwaitingReply else { return }
        requestGeneration += 1
        pendingUserItemID = nil
        isSendingChat = false
        chatTimeline.stopCurrentReply()
        finishWaitingForReply()
    }

    static func resourceKeys(in text: String) -> Set<String> {
        let attachments = MuseSandboxMarkup.parse(text).attachments
        return Set(attachments.map { MuseChatTimeline.canonicalResourceKey($0.vmPath) })
    }

    private func hasRecentMuseResource(_ keys: Set<String>, in sessionID: String?) -> Bool {
        let recent = chatItems.suffix(8).filter { $0.author == .muse && $0.sessionID == sessionID }
        return recent.contains { !Self.resourceKeys(in: $0.text).isDisjoint(with: keys) }
    }

    private func pruneDuplicatePresentationItems(matching keys: Set<String>, in sessionID: String?) {
        let removed = chatItems.filter { item in
            guard item.author == .muse, item.sessionID == sessionID,
                  let mid = item.museMessageID, mid.contains("#") else { return false }
            let itemKeys = Self.resourceKeys(in: item.text)
            return !itemKeys.isEmpty && itemKeys.isSubset(of: keys)
        }
        guard !removed.isEmpty else { return }
        let removedIDs = Set(removed.map(\.id))
        chatItems.removeAll { removedIDs.contains($0.id) }
        for item in removed {
            if let mid = item.museMessageID { replyItemIDs.removeValue(forKey: mid) }
        }
    }

    static func deduplicatingPresentationMedia(in items: [MuseChatItem]) -> [MuseChatItem] {
        var canonicalBySession: [String?: Set<String>] = [:]
        for item in items where item.author == .muse {
            if let mid = item.museMessageID, mid.contains("#") { continue }
            let keys = resourceKeys(in: item.text)
            if !keys.isEmpty {
                canonicalBySession[item.sessionID, default: []].formUnion(keys)
            }
        }
        return items.filter { item in
            guard item.author == .muse,
                  let mid = item.museMessageID, mid.contains("#"),
                  let nonPresentationKeys = canonicalBySession[item.sessionID] else {
                return true
            }
            let itemKeys = resourceKeys(in: item.text)
            return itemKeys.isEmpty || !itemKeys.isSubset(of: nonPresentationKeys)
        }
    }

    private func syncServerHistory() {
        if serverHistorySyncInFlight {
            pendingServerHistorySync = true
            return
        }
        let requestedSession = activeChatSessionID
        serverHistorySyncInFlight = true
        isRefreshingChats = true
        environment.runtime.fetchChatHistory(limit: 50, sessionID: requestedSession) { [weak self] result in
            guard let self else { return }
            self.serverHistorySyncInFlight = false
            self.isRefreshingChats = false
            defer {
                if self.pendingServerHistorySync {
                    self.pendingServerHistorySync = false
                    self.syncServerHistory()
                }
            }
            guard self.activeChatSessionID == requestedSession else { return }
            guard case .success(let data) = result else { return }
            let server = MuseServerHistory.parse(data)
            if !self.liveCallItemIDs.isEmpty, !self.isVoiceCallOpen {
                // Remove only stand-in items that are now represented by real server messages.
                self.chatItems.removeAll { item in
                    guard self.liveCallItemIDs.contains(item.id) else { return false }
                    return server.contains { $0.author == item.author && $0.text == item.text }
                }
                self.liveCallItemIDs = self.liveCallItemIDs.filter { id in
                    self.chatItems.contains { $0.id == id }
                }
                if self.liveCallItemIDs.isEmpty { self.liveCallStartedAt = nil }
            }
            guard !server.isEmpty else { return }
            let mergedRaw = MuseChatMerge.mergeServer(
                local: self.chatItems,
                server: server,
                clearedBefore: self.environment.chatCloud.clearedBefore
            )
            let merged = Self.deduplicatingPresentationMedia(in: mergedRaw)
            let fingerprint = { (items: [MuseChatItem]) in
                items.map { "\($0.id)|\($0.museMessageID ?? "")|\($0.text)|\($0.updatedAt.timeIntervalSince1970)" }
            }
            Self.discoverChatSessions(in: merged, sessions: &self.chatSessions)
            guard fingerprint(merged) != fingerprint(self.chatItems) else { return }
            let previousItems = self.chatItems
            self.chatItems = merged
            self.speakNewSyncedReply(old: previousItems, new: merged)
            self.replyItemIDs = Dictionary(uniqueKeysWithValues: merged.compactMap { item in
                item.museMessageID.map { ($0, item.id) }
            })
        }
    }

    /// The gadget cannot list the account's chats (muse-gadget-sdk#336), so it cannot see one deleted
    /// in the Muse app. A chat that existed, having messages with IDs from Muse, is removed locally
    /// only when Muse explicitly reports HTTP 404/410 (never on a transient empty payload).
    private func pruneDeletedChats() {
        let existed = chatSessions.filter { session in
            chatItems.contains { $0.sessionID == session.id && $0.museMessageID != nil }
        }
        for session in existed {
            environment.runtime.fetchChatHistory(limit: 1, sessionID: session.id) { [weak self] result in
                guard let self else { return }
                let gone: Bool
                switch result {
                case .failure(MuseRuntimeError.requestFailed(let status)): gone = status == 404 || status == 410
                case .failure, .success: gone = false
                }
                guard gone else { return }
                self.environment.diagnostics.record("chat_pruned")
                self.removeChatLocally(session.id)
            }
        }
    }

    private func removeChatLocally(_ sessionID: String) {
        if activeChatSessionID == sessionID {
            let gadget = UserDefaults.standard.string(forKey: Self.gadgetChatKey)
            let next = gadget != sessionID && chatSessions.contains(where: { $0.id == gadget }) ? gadget : nil
            guard !isSendingChat, !isAwaitingReply else { return }
            selectChat(next)
        }
        chatSessions.removeAll { $0.id == sessionID }
        persistChatSessions()
        chatItems.removeAll { $0.sessionID == sessionID }
        if UserDefaults.standard.string(forKey: Self.gadgetChatKey) == sessionID {
            // The gadget's own chat was deleted in Muse: it gets a new one, greeted as after pairing.
            UserDefaults.standard.removeObject(forKey: Self.gadgetChatKey)
            ensureGadgetChat()
            sendGadgetGreetingIfNeeded()
        }
    }

    func refreshChatSessions() {
        pruneDeletedChats()
        syncServerHistory()
    }

    func beginConnectingChat() {
        connectChatReference = UIPasteboard.general.string ?? ""
        connectChatName = ""
        isConnectChatOpen = true
    }

    func connectExistingChat() {
        guard let id = MuseChatSessionReference.id(from: connectChatReference) else {
            alertMessage = PalL10n.text("Вставьте ссылку на чат Muse или его ID.")
            return
        }
        if let index = chatSessions.firstIndex(where: { $0.id == id }) {
            let name = connectChatName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                chatSessions[index].title = name
                chatSessions[index].hasCustomTitle = true
                persistChatSessions()
            }
            isConnectChatOpen = false
            selectChat(id)
            alertMessage = PalL10n.text("Этот чат уже подключён. Я открыл его.")
            return
        }
        let name = connectChatName.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortID = String(id.prefix(8))
        chatSessions.append(MuseChatSession(
            id: id,
            title: name.isEmpty ? PalL10n.format("connected_chat.title_format", shortID) : name,
            hasCustomTitle: !name.isEmpty
        ))
        persistChatSessions()
        isConnectChatOpen = false
        selectChat(id)
    }

    private func publishWidget() {
        MuseWidgetPublisher.publish(name: agentIdentity?.name, card: card)
    }

    private func updateCallReadiness(_ state: MuseRuntimeState) {
        callReadiness?.cancel()
        guard state == .registered else {
            isCallReady = false
            syncHeyMuse()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.isCallReady = true
            self?.syncHeyMuse()
        }
        callReadiness = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func handleVoiceCallPhaseChange(_ phase: MuseVoiceCall.Phase) {
        if phase.isActive {
            wasVoiceCallActive = true
            KohakuIrodoriVoice.shared.stop()
        } else if wasVoiceCallActive {
            wasVoiceCallActive = false
            // The call's final transcript can land just after hang-up; do not
            // read it back with irodori on top of the call that just ended.
            irodoriSuppressUntil = Date().addingTimeInterval(5)
        }
        callAutoDismissWork?.cancel()
        callAutoDismissWork = nil
        syncHeyMuse()
        if !phase.isActive {
            flushPendingCompletedTimer()
        }
        if case .ended = phase, isVoiceCallOpen {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isVoiceCallOpen, !self.voiceCall.phase.isActive else { return }
                self.dismissCallUI()
            }
            callAutoDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        }
    }

    private func syncTimerCardLifecycle() {
        cardTimerWorkItem?.cancel()
        cardTimerWorkItem = nil
        MuseTimerNotificationScheduler.scheduleOrCancel(
            for: card,
            notificationTitle: PalL10n.text("Таймер завершён")
        )
        guard let card, card.kind == .timer,
              let signature = card.timerSignature,
              let remaining = card.remainingTimerSeconds() else {
            pendingCompletedTimerCard = nil
            return
        }
        if UserDefaults.standard.string(forKey: Self.completedTimerSignatureKey) == signature {
            return
        }
        if remaining > 0 {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.card?.timerSignature == signature else { return }
                self.completeTimerCard(card, playForegroundSound: true)
            }
            cardTimerWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        } else if remaining >= -300 {
            let shouldPlayInApp = (permissionStates[.notifications] ?? .notDetermined) != .granted
            completeTimerCard(card, playForegroundSound: shouldPlayInApp)
        } else {
            UserDefaults.standard.set(signature, forKey: Self.completedTimerSignatureKey)
        }
    }

    private func completeTimerCard(_ card: MuseCard, playForegroundSound: Bool) {
        guard let signature = card.timerSignature,
              UserDefaults.standard.string(forKey: Self.completedTimerSignatureKey) != signature else { return }
        UserDefaults.standard.set(signature, forKey: Self.completedTimerSignatureKey)
        MuseTimerNotificationScheduler.clearDeliveredAndPending()
        if playForegroundSound, UIApplication.shared.applicationState == .active {
            MuseTimerChime.shared.play()
        }
        let toast = MuseCommandToast(
            text: PalL10n.format("timer.finished_toast_format", card.title),
            succeeded: true
        )
        commandToast = toast
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            if self?.commandToast?.id == toast.id { self?.commandToast = nil }
        }
        environment.diagnostics.record("timer_finish")
        if notifyMuseOnTimerEnd {
            pendingCompletedTimerCard = card
            flushPendingCompletedTimer()
        }
    }

    private func flushPendingCompletedTimer() {
        guard notifyMuseOnTimerEnd, let finishedCard = pendingCompletedTimerCard else { return }
        if (finishedCard.remainingTimerSeconds() ?? -999) < -300 {
            pendingCompletedTimerCard = nil
            return
        }
        guard canSendToMuse, !voiceCall.phase.isActive else { return }
        pendingCompletedTimerCard = nil
        sendChat(PalL10n.format("timer.finished_chat_format", finishedCard.title))
    }

    private func syncHeyMuse() {
        heyMuseService.configure(
            enabled: heyMuseEnabled,
            runtimeReady: isCallReady && runtimeState == .registered,
            voiceCallsEnabled: anyLiveCallEnabled,
            callActive: voiceCall.phase.isActive || (isVoiceCallOpen && voiceCall.phase == .idle) || isRecordingVoice,
            mainScreenVisible: !isSettingsOpen
        )
    }

    func toggleHeyMuseFromMainScreen() {
        // Hey Muse is an independent feature toggle: it never touches the microphone mute state
        // nor the live-call setting, during a call or outside one (owner rule 2026-12-18).
        heyMuseEnabled.toggle()
    }

    func openVoiceCall() {
        // Re-present the call UI if a call is already active (e.g. after dismissing the sheet),
        // keeping the single active MuseVoiceCall and callID intact.
        if voiceCall.phase.isActive {
            callAutoDismissWork?.cancel()
            callAutoDismissWork = nil
            isVoiceCallOpen = true
            UIApplication.shared.isIdleTimerDisabled = true
            return
        }
        // The call still waits up to 15 s for Muse if the connection drops just before a tap.
        // Allow re-opening directly over an already ended call card so "Hey Muse" works hands-free.
        guard isCallReady, !isRecordingVoice else { return }
        callAutoDismissWork?.cancel()
        callAutoDismissWork = nil
        isVoiceCallOpen = true
        UIApplication.shared.isIdleTimerDisabled = true
        _ = startCallInOpenChat()
    }

    /// Starts a call for the remote `call.start` command using exactly the same
    /// readiness and presentation path as the visible call button.
    private func startRemoteCall() -> Bool {
        guard isCallReady, !isRecordingVoice, !voiceCall.phase.isActive else { return false }
        callAutoDismissWork?.cancel()
        callAutoDismissWork = nil
        isVoiceCallOpen = true
        UIApplication.shared.isIdleTimerDisabled = true
        return startCallInOpenChat()
    }

    /// A side chat Muse has not created yet has no server thread to call. Never silently move that
    /// call to MAIN: the owner must create the selected thread with its first message.
    @discardableResult
    func startCallInOpenChat() -> Bool {
        isUserEndingCall = false
        let route = MuseChatCallRoute.resolve(
            activeSessionID: activeChatSessionID,
            existsInMuse: openChatExistsInMuse
        )
        guard route != .unavailable else {
            alertMessage = PalL10n.text("Сначала отправьте сообщение в выбранный чат, затем начните звонок.")
            isVoiceCallOpen = false
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
            environment.diagnostics.record("call", detail: "rejected:side_chat_not_created")
            return false
        }
        let thread: String?
        switch route {
        case .main: thread = nil
        case .thread(let id): thread = id
        case .unavailable: return false
        }
        // Reassert the shared state immediately before transport startup. This also covers a
        // remote call request arriving in the same run-loop turn as a Settings change.
        voiceCall.isMuted = MuseCallMicrophonePolicy.isMuted(microphoneEnabled: heyMuseEnabled)
        environment.diagnostics.record("call", detail: thread == nil ? "thread=main" : "thread=side")
        voiceCall.start(threadID: thread)
        return true
    }

    static let callSpeakingAnimation = "call_speaking"
    @Published var callAvatarRequested = false

    /// Asks Muse to draw the talking animation a call plays, leaving its other animations alone.
    func requestCallAvatar() {
        callAvatarRequested = true
        sendChat(PalL10n.format("avatar.call_request_format", environment.identity.displayName))
    }

    /// Hides the call UI without touching the underlying MuseVoiceCall media session.
    func dismissCallUI() {
        callAutoDismissWork?.cancel()
        callAutoDismissWork = nil
        if isVoiceCallOpen {
            environment.diagnostics.record("call", detail: "ui_dismiss")
        }
        isVoiceCallOpen = false
        applyIdleTimerPolicy()
        if !voiceCall.phase.isActive {
            syncServerHistory()
        }
    }

    /// Explicitly ends the active call from a direct user hang-up action, then hides the UI.
    func endCall() {
        isUserEndingCall = true
        if voiceCall.phase.isActive {
            environment.diagnostics.record("call", detail: "user_hangup")
            voiceCall.hangUp()
        }
        dismissCallUI()
    }

    /// Runs when the modal sheet finishes dismissing (including layout switches or swipe-down).
    /// Must never call `hangUp()`: UI dismissal is decoupled from the call lifecycle.
    func voiceCallDismissed() {
        isUserEndingCall = false
        applyIdleTimerPolicy()
        if !voiceCall.phase.isActive {
            syncServerHistory()
        }
    }

    private func applyIdleTimerPolicy() {
        // Native commands run only while the app is visible, so a sleeping gadget cannot serve them.
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake && isPaired
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case MuseRuntimeError.payloadTooLarge:
            return PalL10n.text("Файл слишком большой для отправки в Muse.")
        case MuseRuntimeError.requestTimedOut:
            return PalL10n.text("Muse не подтвердил сообщение вовремя. Попробуйте ещё раз.")
        case MuseRuntimeError.requestFailed(let status):
            return PalL10n.format("send.http_error_format", status)
        default:
            return PalL10n.text("Не удалось отправить сообщение. Канал Muse переподключится автоматически.")
        }
    }

    func answerApproval(granted: Bool) {
        environment.approvals.answer(granted: granted)
    }

    func revokeShortcut(_ name: String) {
        environment.grants.revokeShortcut(name)
    }

    func revokeDevice(_ device: MuseLANGrant) {
        environment.grants.revokeLANDevice(device)
    }

    private func refreshGrants() {
        approvedShortcuts = environment.grants.shortcuts
        approvedDevices = environment.grants.lanDevices
    }

    func clearChatHistory() {
        environment.chatCloud.clearedBefore = Date()
        chatItems.removeAll()
        replyItemIDs.removeAll()
        chatAttachments.clear()
        environment.chatStore.clear()
        environment.chatCloud.flush()
    }

    func forgetPairing() {
        environment.forgetPairing()
    }

    private func didRemovePairing() {
        isSettingsOpen = false
        UserDefaults.standard.removeObject(forKey: Self.gadgetChatKey)
        UserDefaults.standard.removeObject(forKey: Self.gadgetGreetingKey)
        refreshVoiceOutbox()
        chatAttachments.clear()
        isPaired = false
        setupStep = 3
        applyIdleTimerPolicy()
    }

    func restartGuide() {
        isSettingsOpen = false
        isPaired = false
        setupStep = 0
    }

    /// True while a saved pairing exists, so the setup guide can be closed without finishing it.
    var canLeaveSetup: Bool { environment.credentialStore.loadDeviceCredentials() != nil }

    func leaveSetup() {
        guard canLeaveSetup else { return }
        if pairingState.isBusy { stopPairing() }
        cancelTokenReplacement()
        isPaired = true
        applyIdleTimerPolicy()
    }

    func resetApp() {
        (UIApplication.shared.delegate as? AppDelegate)?.resetToFirstLaunch()
    }
}

struct MuseAppView: View {
    @StateObject private var model: MuseAppModel
    @ObservedObject private var diagnostics: MuseDiagnostics
    @Environment(\.colorScheme) private var colorScheme

    init(environment: AppEnvironment) {
        _model = StateObject(wrappedValue: MuseAppModel(environment: environment))
        _diagnostics = ObservedObject(wrappedValue: environment.diagnostics)
    }

    var body: some View {
        ZStack {
            MuseTheme.background.ignoresSafeArea()
            if model.isPaired {
                Group {
                    if model.minimalMode {
                        MuseMinimalStageView(model: model, call: model.voiceCall)
                    } else {
                        MuseMainTabs(model: model)
                    }
                }
                    .onChange(of: colorScheme) { _ in model.refreshAvatarAppearance() }
                    .preferredColorScheme(model.appearanceMode.preferredColorScheme)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    .alert(
                        model.approvalPrompt?.title ?? "",
                        isPresented: Binding(
                            // On iOS 15–18, a parent alert behind an active modal call `.sheet`
                            // is silently dropped by UIKit; the call sheet presents its own alert.
                            get: { model.approvalPrompt != nil && !model.isKohakuPhoneOpen && !(model.isVoiceCallOpen && !model.callIsInline && !model.minimalMode) },
                            set: { _ in }
                        ),
                        presenting: model.approvalPrompt
                    ) { _ in
                        Button("Запретить", role: .cancel) { model.answerApproval(granted: false) }
                        Button("Разрешить") { model.answerApproval(granted: true) }
                    } message: { prompt in
                        Text(prompt.message)
                    }
            } else {
                MuseOnboarding(model: model)
                    .transition(.opacity)
            }
        }
        .alert("Pal Again", isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("Понятно", role: .cancel) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .alert(PalL10n.text("Помочь улучшить Pal Again?"), isPresented: Binding(
            // Asked once the gadget is paired, not on top of the first setup steps.
            get: { diagnostics.shouldAskForConsent && model.isPaired },
            set: { _ in }
        )) {
            Button(PalL10n.text("Не сейчас"), role: .cancel) { diagnostics.setSharingEnabled(false) }
            Button(PalL10n.text("Отправлять статистику тестирования")) { diagnostics.setSharingEnabled(true) }
        } message: {
            Text(PalL10n.text("Приложение может отправлять разработчику анонимную статистику использования: этапы настройки и подключения, используемые функции, результаты команд, ошибки, модель устройства, версию iOS и приложения, а также отчёты о сбоях. Текст чата, токены, имя гаджета, файлы, фото и аудио никогда не отправляются. Это можно выключить в настройках."))
        }
        // A sheet: a centred card on iPad, nearly the whole screen on an iPhone.
        // Dismissing the sheet only hides the UI (`dismissCallUI`) and never hangs up the call.
        .sheet(isPresented: Binding(
            get: { model.isVoiceCallOpen && !model.callIsInline && !model.minimalMode },
            set: { presented in
                if !presented, !model.callIsInline, !model.minimalMode {
                    model.dismissCallUI()
                }
            }
        ), onDismiss: model.voiceCallDismissed) {
            MuseVoiceCallView(model: model, call: model.voiceCall)
                .alert(
                    model.approvalPrompt?.title ?? "",
                    isPresented: Binding(
                        get: { model.approvalPrompt != nil },
                        set: { _ in }
                    ),
                    presenting: model.approvalPrompt
                ) { _ in
                    Button("Запретить", role: .cancel) { model.answerApproval(granted: false) }
                    Button("Разрешить") { model.answerApproval(granted: true) }
                } message: { prompt in
                    Text(prompt.message)
                }
        }
        .sheet(isPresented: $model.isKohakuPhoneOpen) {
            // Approval prompts must be answerable without leaving the phone screen:
            // an alert on the parent view is dropped behind this sheet (kohaku).
            KohakuPhoneView(model: model)
                .alert(
                    model.approvalPrompt?.title ?? "",
                    isPresented: Binding(
                        get: { model.approvalPrompt != nil },
                        set: { _ in }
                    ),
                    presenting: model.approvalPrompt
                ) { _ in
                    Button("Запретить", role: .cancel) { model.answerApproval(granted: false) }
                    Button("Разрешить") { model.answerApproval(granted: true) }
                } message: { prompt in
                    Text(prompt.message)
                }
        }
        .sheet(isPresented: $model.isConnectChatOpen) {
            NavigationView {
                Form {
                    Section {
                        TextField(PalL10n.text("Ссылка или ID чата"), text: $model.connectChatReference)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                        TextField(PalL10n.text("Название на этом устройстве (необязательно)"), text: $model.connectChatName)
                    } footer: {
                        Text(PalL10n.text("Скопируйте ссылку на дополнительный чат в Muse. Pal Again извлечёт из неё ID и будет отправлять сообщения именно в этот чат."))
                    }
                }
                .navigationTitle(PalL10n.text("Подключить чат"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(PalL10n.text("Отмена")) { model.isConnectChatOpen = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(PalL10n.text("Подключить"), action: model.connectExistingChat)
                    }
                }
            }
        }
    }
}

private enum MuseTheme {
    // Solid on purpose: an iPhone 6s struggles with blur behind a scrolling chat.
    static let bar = Color(UIColor.secondarySystemBackground)
    static let accent = Color(red: 0.00, green: 0.64, blue: 0.72)
    static let blue = Color(red: 0.05, green: 0.52, blue: 0.92)
    static let mint = Color(red: 0.00, green: 0.67, blue: 0.57)
    static let card = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.085)
            : UIColor(white: 1, alpha: 0.86)
    })
    static let elevated = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.10)
            : UIColor(white: 0, alpha: 0.055)
    })
    static let stroke = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.13)
            : UIColor(white: 0, alpha: 0.10)
    })
    static let secondary = Color(UIColor.secondaryLabel)
    static let background = LinearGradient(
        colors: [
            Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.025, green: 0.075, blue: 0.10, alpha: 1) : UIColor(red: 0.91, green: 0.98, blue: 1.00, alpha: 1) }),
            Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.02, green: 0.11, blue: 0.13, alpha: 1) : UIColor(red: 0.95, green: 1.00, blue: 0.98, alpha: 1) }),
            Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.02, green: 0.05, blue: 0.09, alpha: 1) : UIColor(red: 0.92, green: 0.97, blue: 1.00, alpha: 1) })
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

private struct MuseCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(18)
            .background(MuseTheme.card)
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(MuseTheme.stroke, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

private extension View {
    func museCard() -> some View { modifier(MuseCardModifier()) }

    @ViewBuilder
    func chatKeyboardDismissBehavior(isFocused: FocusState<Bool>.Binding) -> some View {
        let dragToDismiss = DragGesture(minimumDistance: 8)
            .onChanged { value in
                if value.translation.height > 4 { isFocused.wrappedValue = false }
            }

        if #available(iOS 16.0, *) {
            self
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(dragToDismiss)
                .onTapGesture { isFocused.wrappedValue = false }
        } else {
            self
                .simultaneousGesture(dragToDismiss)
                .onTapGesture { isFocused.wrappedValue = false }
        }
    }
}

private struct MusePrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let pressedOpacity: Double = configuration.isPressed ? 0.72 : 1.0
        return configuration.label
            .font(.headline)
            .foregroundColor(.white)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(
                LinearGradient(
                    colors: [MuseTheme.accent, MuseTheme.blue],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .opacity(pressedOpacity)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
    }
}

private struct MuseSecondaryButtonStyle: ButtonStyle {
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundColor(destructive ? .red : MuseTheme.accent)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(MuseTheme.card.opacity(configuration.isPressed ? 0.65 : 1))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(destructive ? Color.red.opacity(0.35) : MuseTheme.stroke, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct SettingsSectionLabel: View {
    let title: String

    var body: some View {
        Text(PalL10n.key(title))
            .font(.caption.weight(.semibold))
            .foregroundColor(MuseTheme.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct MuseOnboarding: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        ZStack {
            guide
            if model.isSettingsOpen { MuseSettingsCover(model: model) }
        }
    }

    private var guide: some View {
        VStack(spacing: 0) {
            onboardingHeader
            ScrollView(showsIndicators: false) {
                Group {
                    switch model.setupStep {
                    case 0: WelcomeStep(model: model)
                    case 1: TokenStep(model: model)
                    case 2: PermissionsStep(model: model)
                    default: PairingStep(model: model)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 34)
            }
            .id(model.setupStep)
        }
    }

    private var onboardingHeader: some View {
        VStack(spacing: 14) {
            HStack {
                PalAppIconMark(size: 38)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Pal Again").font(.headline)
                    Text("Make Old Devices Smart Again")
                        .font(.caption)
                        .foregroundColor(MuseTheme.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if model.canLeaveSetup {
                    Button("Вернуться") { withAnimation(.easeInOut) { model.leaveSetup() } }
                        .font(.caption.weight(.bold))
                        .buttonStyle(.bordered)
                        .tint(MuseTheme.blue)
                }
                Text("\(min(model.setupStep + 1, 4)) / 4")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(MuseTheme.secondary)
                // Settings on every step, so Reset App and the rest are always reachable.
                MuseSettingsButton(model: model, showsTitle: false)
                    .foregroundColor(MuseTheme.accent)
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(MuseTheme.elevated)
                    Capsule()
                        .fill(LinearGradient(colors: [MuseTheme.accent, MuseTheme.blue], startPoint: .leading, endPoint: .trailing))
                        .frame(width: proxy.size.width * CGFloat(min(model.setupStep + 1, 4)) / 4)
                }
            }
            .frame(height: 5)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .background(MuseTheme.bar)
    }
}

private struct PalAppIconMark: View {
    let size: CGFloat

    private static var bundleIcon: UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last else {
            return nil
        }
        return UIImage(named: name)
    }

    var body: some View {
        if let image = Self.bundleIcon {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                        .stroke(MuseTheme.stroke, lineWidth: 0.75)
                )
                .accessibilityHidden(true)
        } else {
            MuseMark(size: size)
        }
    }
}

private struct MuseMark: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [MuseTheme.accent, MuseTheme.blue], startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: "sparkles")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundColor(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

private struct StepIntro: View {
    let eyebrow: String
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(PalL10n.key(eyebrow))
                .font(.caption.weight(.bold))
                .foregroundColor(MuseTheme.mint)
            Text(PalL10n.key(title))
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
                .fixedSize(horizontal: false, vertical: true)
            Text(PalL10n.key(text))
                .font(.body)
                .foregroundColor(MuseTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct WelcomeStep: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            StepIntro(
                eyebrow: "Добро пожаловать",
                title: isPad ? "Старый iPad — новый гаджет для Muse" : "Старый iPhone — новый гаджет для Muse",
                text: "Пять простых шагов. Мы спрячем Bluetooth, ключи и протоколы под капот и будем объяснять только то, что нужно нажать."
            )

            VStack(spacing: 16) {
                FeatureLine(icon: "message.fill", title: "Muse как чат", text: "Сообщения и ответы — на главном экране.")
                FeatureLine(icon: "square.grid.2x2.fill", title: isPad ? "Возможности iPad" : "Возможности iPhone", text: "Экран, голос, камера, геопозиция и датчики.")
                FeatureLine(icon: "lock.shield.fill", title: "Личные данные защищены", text: "Ключ хранится только в системной Связке ключей.")
            }
            .museCard()

            Button("Начать настройку") {
                withAnimation { model.setupStep = 1 }
            }
            .buttonStyle(MusePrimaryButtonStyle())
        }
    }
}

private struct FeatureLine: View {
    let icon: String
    let title: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.headline)
                .foregroundColor(MuseTheme.mint)
                .frame(width: 34, height: 34)
                .background(MuseTheme.mint.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(PalL10n.key(title)).font(.headline)
                Text(PalL10n.key(text)).font(.subheadline).foregroundColor(MuseTheme.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct TokenStep: View {
    @ObservedObject var model: MuseAppModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            StepIntro(
                eyebrow: "Шаг 2",
                title: "Добавьте ключ Muse",
                text: "Скопируйте личный SDK Token на этом устройстве. Приложение само вставит его и сразу уберёт в Связку ключей."
            )

            VStack(alignment: .leading, spacing: 14) {
                Label {
                    Text(PalL10n.key(model.tokenSaved ? "Ключ сохранён" : "SDK Token"))
                } icon: {
                    Image(systemName: model.tokenSaved ? "checkmark.circle.fill" : "key.fill")
                }
                    .font(.headline)
                    .foregroundColor(model.tokenSaved ? MuseTheme.mint : .primary)

                if !model.tokenSaved || model.isEditingToken {
                    SecureField("mgst_…", text: $model.tokenDraft)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .padding(14)
                        .background(MuseTheme.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                    Button {
                        model.pasteToken()
                    } label: {
                        Label("Вставить из буфера", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(MuseSecondaryButtonStyle())

                    Button("Сохранить введённый ключ") { model.saveToken() }
                        .buttonStyle(MuseSecondaryButtonStyle())
                        .disabled(model.tokenDraft.isEmpty)

                    if model.tokenSaved {
                        Button("Оставить прежний ключ") { model.cancelTokenReplacement() }
                            .font(.subheadline.weight(.semibold))
                    }
                } else {
                    Text("Сам ключ больше не показывается и не попадает в журналы приложения.")
                        .font(.subheadline)
                        .foregroundColor(MuseTheme.secondary)
                    Button("Заменить SDK Token") { model.isEditingToken = true }
                        .font(.subheadline.weight(.semibold))
                }

                Button("Получить ключ на gadgets.muse.ai ↗") {
                    if let url = URL(string: "https://gadgets.muse.ai") { openURL(url) }
                }
                .font(.subheadline.weight(.semibold))
            }
            .museCard()

            Button("Дальше") {
                // Typing/pasting into the field should have the same path as the
                // clipboard shortcut. The old UI required a second, separate
                // "Save token" tap before this button became usable.
                guard (!model.isEditingToken && model.tokenSaved) || model.saveToken() else { return }
                withAnimation { model.setupStep = 2 }
            }
                .buttonStyle(MusePrimaryButtonStyle())
                .disabled((!model.tokenSaved || model.isEditingToken) && model.tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity((model.tokenSaved && !model.isEditingToken) || !model.tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 1 : 0.45)
        }
    }
}

private struct PermissionsStep: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            StepIntro(
                eyebrow: "Шаг 3",
                title: "Разрешите всё для полной работы",
                text: "Рекомендуем разрешить все возможности: они нужны для функций Muse Gadget SDK. Без отдельного разрешения соответствующая функция или команда Muse работать не будет. Всё можно изменить позже в Настройках."
            )

            VStack(spacing: 4) {
                ForEach(AppPermission.allCases, id: \.self) { permission in
                    PermissionRow(
                        permission: permission,
                        state: model.permissionStates[permission] ?? .notDetermined,
                        action: { model.request(permission) }
                    )
                    if permission != AppPermission.allCases.last { Divider().overlay(MuseTheme.stroke) }
                }
            }
            .museCard()

            Text("Для создания пары уже сейчас нужны Bluetooth, локальная сеть и геопозиция. Камера, микрофон и датчики нужны для соответствующих команд Muse.")
                .font(.footnote)
                .foregroundColor(MuseTheme.secondary)

            Button("Дальше") { withAnimation { model.setupStep = 3 } }
                .buttonStyle(MusePrimaryButtonStyle())
        }
        .onAppear { model.refreshPermissions() }
    }
}

/// Apple Home is not an AppPermission (it lives in MuseHomeKit), but it belongs in the same list.
private struct HomeKitPermissionRow: View {
    @ObservedObject var service: MuseHomeKit
    let openSettings: () -> Void

    private var state: PermissionState {
        guard service.connected else { return .notDetermined }
        if service.authorized { return .granted }
        return service.loaded ? .denied : .notDetermined
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "house.fill")
                        .foregroundColor(!MuseHomeKit.isOSSupported ? MuseTheme.secondary : (state == .granted ? MuseTheme.mint : MuseTheme.blue))
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(PalL10n.text("Дом (Apple Home)")).font(.subheadline.weight(.semibold))
                        if MuseHomeKit.isOSSupported {
                            Text(PalL10n.text("Muse управляет светом, розетками, климатом, сценами и автоматизациями из приложения «Дом»."))
                                .font(.caption).foregroundColor(MuseTheme.secondary)
                        } else {
                            Text(PalL10n.text("Недоступно на этой версии ОС. Apple прекратила поддержку старой архитектуры HomeKit — требуется iOS 16.2 / iPadOS 16.2 или новее (iPhone 6s и iOS 15 не поддерживаются)."))
                                .font(.caption).foregroundColor(MuseTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Spacer(minLength: 8)
                Button(MuseHomeKit.isOSSupported ? state.buttonTitle : PalL10n.text("Недоступно")) {
                    guard MuseHomeKit.isOSSupported else { return }
                    switch state {
                    case .notDetermined: service.connect()
                    case .denied: openSettings()
                    default: break
                    }
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.bordered)
                .tint(!MuseHomeKit.isOSSupported ? MuseTheme.secondary : (state == .granted ? MuseTheme.mint : MuseTheme.blue))
                .disabled(!MuseHomeKit.isOSSupported || state == .granted)
            }
            .opacity(MuseHomeKit.isOSSupported ? 1 : 0.65)
            if MuseHomeKit.isOSSupported, service.connected {
                VStack(alignment: .leading, spacing: 8) {
                    if service.authorized {
                        Text(service.loaded
                            ? PalL10n.format("homekit.summary_format", service.roomCount, service.accessoryCount, service.scenes.count, service.automationCount)
                            : PalL10n.text("Загружаю дом…"))
                            .font(.caption)
                            .foregroundColor(MuseTheme.secondary)
                    } else if service.loaded {
                        Text(PalL10n.text("Нет доступа к Apple Home. Разрешите «Дом» для приложения в настройках iOS."))
                            .font(.caption)
                            .foregroundColor(MuseTheme.secondary)
                    }
                    Button(PalL10n.text("Отключить Apple Home"), role: .destructive) { service.disconnect() }
                        .font(.caption.weight(.semibold))
                }
                .padding(.leading, 42)
            }
        }
        .padding(.vertical, 9)
        .onAppear { if service.connected { service.refresh() } }
    }
}

/// Apple Health requires explicit owner opt-in for read and write categories.
private struct HealthKitPermissionRow: View {
    @ObservedObject var service: MuseHealthKit
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "heart.fill")
                        .foregroundColor(!MuseHealthKit.isAvailable ? MuseTheme.secondary : (service.connected ? MuseTheme.mint : MuseTheme.blue))
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(PalL10n.text("Здоровье (Apple Health)")).font(.subheadline.weight(.semibold))
                        if MuseHealthKit.isAvailable {
                            Text(PalL10n.text("Чтение и запись: Muse получает сводки и может записывать показатели по вашей просьбе (вес, воду, давление, питание, сон, тренировки, самочувствие). Для синхронизации между iPhone и iPad включите «Здоровье» в iCloud."))
                                .font(.caption).foregroundColor(MuseTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(PalL10n.text("Недоступно на этом устройстве. Apple Health поддерживается на iPhone и на iPad с iPadOS 17 или новее."))
                                .font(.caption).foregroundColor(MuseTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Spacer(minLength: 8)
                Button(!MuseHealthKit.isAvailable
                    ? PalL10n.text("Недоступно")
                    : (service.connected ? PalL10n.text("Подключено") : PalL10n.text("Подключить"))) {
                    guard MuseHealthKit.isAvailable, !service.connected else { return }
                    service.connect()
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.bordered)
                .tint(!MuseHealthKit.isAvailable ? MuseTheme.secondary : (service.connected ? MuseTheme.mint : MuseTheme.blue))
                .disabled(!MuseHealthKit.isAvailable || service.connected || service.requesting)
            }
            .opacity(MuseHealthKit.isAvailable ? 1 : 0.65)
            if service.requesting {
                ProgressView(PalL10n.text("health.requesting_access"))
                    .font(.caption)
                    .padding(.leading, 42)
            }
            if !service.status.isEmpty {
                Text(service.status)
                    .font(.caption)
                    .foregroundColor(MuseTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 42)
                    .accessibilityIdentifier("health.authorization.status")
            }
            if MuseHealthKit.isAvailable, service.connected {
                VStack(alignment: .leading, spacing: 8) {
                    Text(PalL10n.text("Если данные с iPhone или Apple Watch не видны на этом устройстве, проверьте Настройки iOS → Apple Account → iCloud → Здоровье. Категории можно изменить в приложении «Здоровье» → Доступ → Pal Again."))
                        .font(.caption)
                        .foregroundColor(MuseTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 14) {
                        Button(PalL10n.text("Обновить категории")) { service.connect() }
                            .font(.caption.weight(.semibold))
                            .disabled(service.requesting)
                        Button(PalL10n.text("Настройки доступа")) { openSettings() }
                            .font(.caption.weight(.semibold))
                        Button(PalL10n.text("Отключить Apple Health"), role: .destructive) { service.disconnect() }
                            .font(.caption.weight(.semibold))
                    }
                }
                .padding(.leading, 42)
            }
        }
        .padding(.vertical, 9)
    }
}

private struct PermissionRow: View {
    let permission: AppPermission
    let state: PermissionState
    let action: () -> Void
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        Group {
            if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 10) {
                    permissionDescription
                    permissionButton.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(spacing: 12) {
                    permissionDescription
                    Spacer(minLength: 8)
                    permissionButton
                }
            }
        }
        .padding(.vertical, 9)
    }

    private var permissionDescription: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: permission.icon)
                .foregroundColor(state == .granted ? MuseTheme.mint : MuseTheme.blue)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.localizedTitle).font(.subheadline.weight(.semibold))
                Text(permission.explanation).font(.caption).foregroundColor(MuseTheme.secondary)
            }
        }
    }

    private var permissionButton: some View {
        Button(state.buttonTitle, action: action)
            .font(.caption.weight(.bold))
            .buttonStyle(.bordered)
            .tint(state == .granted ? MuseTheme.mint : MuseTheme.blue)
            .disabled(state == .granted || state == .restricted)
    }
}

private struct PairingStep: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            StepIntro(
                eyebrow: "Шаг 4",
                title: "Соедините устройства",
                text: "Оставьте этот экран открытым и возьмите основной телефон с приложением Muse."
            )

            VStack(alignment: .leading, spacing: 18) {
                PairInstruction(number: "1", text: "На основном телефоне откройте Muse.")
                PairInstruction(number: "2", text: "Зайдите в Settings → Devices и включите Developer Mode.")
                PairInstruction(number: "3", text: PalL10n.format("pairing.choose_device_format", model.deviceName))
            }
            .museCard()

            HStack(spacing: 12) {
                PairPulse(active: model.pairingState.isBusy)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.pairingState.friendlyTitle).font(.headline)
                    Text(model.deviceName).font(.caption.monospaced()).foregroundColor(MuseTheme.secondary)
                }
                Spacer()
            }
            .museCard()

            if model.pairingState.isBusy {
                Button("Остановить поиск") { model.stopPairing() }
                    .buttonStyle(MuseSecondaryButtonStyle())
            } else {
                Button("Начать создание пары") { model.startPairing() }
                    .buttonStyle(MusePrimaryButtonStyle())
            }
        }
    }
}

private struct PairInstruction: View {
    let number: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            Text(number)
                .font(.subheadline.weight(.bold))
                .frame(width: 30, height: 30)
                .background(MuseTheme.accent.opacity(0.20))
                .clipShape(Circle())
            Text(PalL10n.key(text)).font(.body)
            Spacer(minLength: 0)
        }
    }
}

private struct PairPulse: View {
    let active: Bool
    @State private var pulse = false

    var body: some View {
        ZStack {
            if active {
                Circle()
                    .stroke(MuseTheme.mint.opacity(0.45), lineWidth: 2)
                    .scaleEffect(pulse ? 1.65 : 0.9)
                    .opacity(pulse ? 0 : 1)
            }
            Circle().fill(active ? MuseTheme.mint : MuseTheme.secondary)
        }
        .frame(width: 16, height: 16)
        .onAppear {
            withAnimation(.easeOut(duration: 1.25).repeatForever(autoreverses: false)) { pulse = true }
        }
    }
}

/// A short note that a command acted on the device. Only for things a person can notice or would
/// want to know about; captions, cards and sensors already show themselves or do nothing visible.
struct MuseCommandToast: Equatable {
    let id = UUID()
    let text: String
    let succeeded: Bool

    private static let titles: [String: String] = [
        "torch.set": "Фонарик",
        "haptics.impact": "Вибрация",
        "shortcuts.run": "Быстрая команда",
        "display.set_brightness": "Яркость",
        "camera.capture": "Снимок камеры",
        "location.current": "Местоположение",
        "lan.request": "Запрос в локальную сеть",
        "display.set_avatar": "Аватар Muse",
        "call.start": "Начало звонка",
        "call.hangup": "Завершение звонка",
        "call.status": "Статус звонка и микрофона",
        "call.mute": "Микрофон звонка",
        "call.unmute": "Микрофон звонка",
        "notification.schedule": "Уведомление",
        "notification.cancel": "Уведомление",
        "clipboard.set": "Буфер обмена"
    ]

    init?(command: String, succeeded: Bool) {
        guard let title = Self.titles[command] else { return nil }
        self.succeeded = succeeded
        text = PalL10n.format(
            succeeded ? "command.done_format" : "command.failed_format",
            PalL10n.text(title)
        )
    }

    init(text: String, succeeded: Bool) {
        self.text = text
        self.succeeded = succeeded
    }
}

enum MuseDeviceSummary {
    static func text(batteryLevel: Float, batteryState: UIDevice.BatteryState, freeBytes: Int64?) -> String {
        var parts: [String] = []
        if batteryLevel >= 0 {
            let percent = Int((batteryLevel * 100).rounded())
            let charging = batteryState == .charging || batteryState == .full
            parts.append(PalL10n.format(charging ? "device.battery_charging_format" : "device.battery_format", percent))
        }
        if let freeBytes {
            let size = ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)
            parts.append(PalL10n.format("device.free_format", size))
        }
        return parts.joined(separator: " · ")
    }
}

struct MusePendingVoiceNote {
    let wav: Data
    let seconds: Int
}

/// Settings over whatever is on screen, closed with the cross. The setup guide opens them too, so
/// Settings, including Reset App, are always within reach.
private struct MuseSettingsCover: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        NavigationView { MuseSettingsView(model: model, diagnostics: model.environment.diagnostics) }
            .navigationViewStyle(.stack)
            .background(Color(UIColor.systemBackground))
            .overlay(alignment: .topLeading) {
                Button { model.isSettingsOpen = false } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, MuseTheme.accent)
                        .shadow(color: Color.black.opacity(0.18), radius: 4, y: 2)
                        .padding(16)
                }
                .accessibilityLabel(PalL10n.text("Закрыть"))
            }
    }
}

private struct MuseMainTabs: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        // Settings cover the chat instead of replacing it, so the draft, the scroll position and the
        // avatar stay as they were. A tab bar would cost the chat a whole row of an old phone's screen.
        ZStack {
            NavigationView { MuseChatView(model: model) }
                .navigationViewStyle(.stack)
            if model.isSettingsOpen { MuseSettingsCover(model: model) }
        }
        .accentColor(MuseTheme.mint)
        .overlay(alignment: .top) {
            if let toast = model.commandToast {
                Label(toast.text, systemImage: toast.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(toast.succeeded ? MuseTheme.mint : Color.orange)
                    .clipShape(Capsule())
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .accessibilityAddTraits(.isStaticText)
            }
        }
    }
}

/// An image Muse put on the screen. A tap opens it in QuickLook with pinch-to-zoom and share.
private struct MuseDrawnImagePanel: View {
    let image: UIImage
    let dismiss: () -> Void
    @State private var preview: MuseDocumentPreview?

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: 280)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture(perform: openPreview)
            .overlay(alignment: .topTrailing) {
                Button(action: dismiss) {
                    // Dark behind white, so it shows on a light picture as well as a dark one.
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.white)
                        .background(Circle().fill(Color.black.opacity(0.6)))
                        .padding(8)
                }
                .accessibilityLabel(PalL10n.text("Закрыть"))
            }
            .accessibilityElement(children: .contain)
            .sheet(item: $preview) { item in
                MuseQuickLook(url: item.url)
            }
    }

    private func openPreview() {
        guard let data = image.pngData() ?? image.jpegData(compressionQuality: 0.95) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("muse-drawn-image.png")
        try? data.write(to: url, options: .atomic)
        preview = MuseDocumentPreview(url: url)
    }
}

/// Grows with the text up to a limit, then scrolls. iOS 15 has no multi-line TextField, so a hidden
/// copy of the text sets the height of a TextEditor. Return starts a new line; the arrow sends.
private struct MuseComposerField: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        Text(text.isEmpty ? " " : text + " ")
            .font(.body)
            .opacity(0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
            .frame(minHeight: 46, maxHeight: 150, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
            .overlay(editor)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(PalL10n.key("Сообщение для Muse"))
                        .font(.body)
                        .foregroundColor(MuseTheme.secondary)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 12)
                        .allowsHitTesting(false)
                }
            }
            .background(MuseTheme.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))
    }

    @ViewBuilder
    private var editor: some View {
        let field = TextEditor(text: $text)
            .font(.body)
            .focused(isFocused)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .accessibilityLabel(PalL10n.text("Сообщение для Muse"))
        if #available(iOS 16.0, *) {
            field.scrollContentBackground(.hidden)
        } else {
            field
        }
    }
}

/// Collapses a keyboard avoidance inset frozen in place by a resume from suspension:
/// ignoring and re-respecting the keyboard safe area makes SwiftUI re-read the real
/// (absent) keyboard frame and drop the hole.
private struct MuseFlushKeyboardInset: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active {
            content.ignoresSafeArea(.keyboard)
        } else {
            content
        }
    }
}

private struct MuseChatView: View {
    @ObservedObject var model: MuseAppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var draft = ""
    @State private var flushKeyboardInset = false
    @FocusState private var isComposerFocused: Bool

    private static let bottomAnchor = "chat-bottom"

    private enum ScreenLayout {
        case phone, iPadUpright, iPadSideways

        /// A narrow iPad window has no more room than a phone. The upright/sideways choice
        /// follows the interface orientation, not the live geometry: a docked keyboard shrinks
        /// the avoided height, and switching branches on that would rebuild the composer and
        /// drop its focus the very moment the keyboard appears.
        init(size: CGSize, interfaceIsWide: Bool) {
            guard UIDevice.current.userInterfaceIdiom == .pad, size.width >= 600 else {
                self = .phone
                return
            }
            self = interfaceIsWide ? .iPadSideways : .iPadUpright
        }
    }

    /// The scene's orientation, which a showing keyboard never changes.
    private var interfaceIsWide: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        switch scene?.interfaceOrientation {
        case .landscapeLeft, .landscapeRight: return true
        default: return false
        }
    }

    var body: some View {
        GeometryReader { geometry in
            switch ScreenLayout(size: geometry.size, interfaceIsWide: interfaceIsWide) {
            case .phone:
                chat(onPhone: true, phoneLandscape: interfaceIsWide)
            case .iPadUpright:
                // A call takes the avatar's square only, so Muse's card, picture and caption
                // beside it stay in view.
                VStack(spacing: 0) {
                    MuseAvatarTopBand(model: model)
                    chat(onPhone: false)
                }
            case .iPadSideways:
                HStack(spacing: 0) {
                    MuseAvatarSidePanel(model: model)
                        .frame(width: geometry.size.width * 0.38)
                    Divider()
                    chat(onPhone: false)
                }
            }
        }
        // Where a call shows: beside the chat on an iPad, as a card over it on a phone.
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { updateInlineCall(for: proxy.size) }
                .onChange(of: proxy.size) { updateInlineCall(for: $0) }
                .onChange(of: horizontalSizeClass) { _ in updateInlineCall(for: proxy.size) }
        })
        // Going inactive with the keyboard up suspends the app mid-dismiss: on return iOS can
        // keep the avoidance inset without the keyboard, a hole the height of a keyboard. So the
        // keyboard is fully closed on the way out, at willResignActive, early enough for the
        // dismiss to finish before suspension; on return the layout is full screen and a global
        // resign plus an inset flush clear anything the system still holds. Typing resumes by
        // tapping the composer, as in any messenger.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            isComposerFocused = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            flushKeyboardInset = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { flushKeyboardInset = false }
        }
        .modifier(MuseFlushKeyboardInset(active: flushKeyboardInset))
    }

    private func updateInlineCall(for size: CGSize) {
        guard UIApplication.shared.applicationState == .active,
              size.width > 0, size.height > 0 else { return }
        // On iPad, keep inline beside chat whenever width is regular.
        // On iPhone, always present calls in the dedicated modal sheet so rotating between
        // Portrait and Landscape (or switching to Portrait-only Shortcuts) never tears down
        // the call UI, drops the video layer, or flickers between inline and sheet modes.
        let inline: Bool
        if UIDevice.current.userInterfaceIdiom == .pad {
            inline = horizontalSizeClass != .compact
        } else {
            inline = false
        }
        if model.callIsInline != inline { model.callIsInline = inline }
    }

    private func chat(onPhone: Bool, phoneLandscape: Bool = false) -> some View {
        let screenInChat = onPhone
        return VStack(spacing: 0) {
            if onPhone {
                MuseChatHeader(model: model, card: phoneLandscape ? model.card : nil)
                if model.voiceCall.phase.isActive && !model.isVoiceCallOpen && !model.callIsInline {
                    Button(action: model.openVoiceCall) {
                        HStack(spacing: 8) {
                            Image(systemName: model.voiceCall.isVideoCall ? "video.fill" : "phone.fill")
                                .font(.caption.weight(.semibold))
                            Text(PalL10n.text("Идёт звонок с Muse — вернуться"))
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Image(systemName: "chevron.up")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(MuseTheme.mint)
                    }
                }
            }

            if MuseHomeKit.enabled && MuseHomeKit.isOSSupported {
                MuseHomeKitStatus(service: model.environment.homeKit)
            }

            if screenInChat, !phoneLandscape, let card = model.card {
                MuseWidgetCard(card: card, compact: true) { model.card = nil }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .background(MuseTheme.bar)
                    .overlay(alignment: .bottom) { Divider() }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            if screenInChat, MuseAppVersion.isTestFlight {
                MuseTestFlightCard()
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .background(MuseTheme.bar)
                    .overlay(alignment: .bottom) { Divider() }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            if screenInChat, let image = model.drawnImage {
                MuseDrawnImagePanel(image: image) { model.drawnImage = nil }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(MuseTheme.bar)
                    .overlay(alignment: .bottom) { Divider() }
            }

            ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 18) {
                    if screenInChat, !model.caption.isEmpty {
                        ChatBubble(text: model.caption, isMuse: true, model: model)
                    }

                    ForEach(model.visibleChatItems) { item in
                        ChatBubble(
                            text: item.hasRemoteImage && item.image == nil
                                ? [PalL10n.text("📷 Фото с другого устройства"), item.text].filter { !$0.isEmpty }.joined(separator: "\n")
                                : item.text,
                            isMuse: item.author != .user,
                            image: item.image,
                            model: model
                        )
                    }

                    if let question = model.experimentalReplyQuestion,
                       model.canChooseExperimentalOption {
                        VStack(alignment: .leading, spacing: 10) {
                            if !question.title.isEmpty {
                                Text(question.title).font(.subheadline)
                            }
                            ForEach(question.choices.indices, id: \.self) { index in
                                Button {
                                    model.chooseExperimentalOption(index)
                                } label: {
                                    Text(question.choices[index])
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    }

                    if model.showsThinkingBubble {
                        ThinkingBubble(text: model.museActivity, since: model.museActivitySince)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    Spacer(minLength: 70)
                        .id(Self.bottomAnchor)
                }
                .padding(20)
            }
            .chatKeyboardDismissBehavior(isFocused: $isComposerFocused)
            .environment(\.openURL, OpenURLAction { url in
                guard let vmPath = MuseSandboxMarkup.vmPath(from: url.absoluteString) else {
                    return .systemAction
                }
                let name = (vmPath as NSString).lastPathComponent
                let ext = (name as NSString).pathExtension.lowercased()
                let isImage = ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp"].contains(ext)
                model.loadChatAttachment(
                    MuseSandboxAttachment(vmPath: vmPath, displayName: name, isImage: isImage),
                    openWhenReady: true
                )
                return .handled
            })
            .sheet(item: Binding(
                get: { model.chatAttachments.activePreview },
                set: { model.chatAttachments.activePreview = $0 }
            )) { item in
                MuseQuickLook(url: item.url)
            }
            .onAppear {
                proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
            }
            .onChange(of: model.visibleChatItems.count) { _ in
                withAnimation { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
            }
            .onChange(of: model.visibleChatItems.last?.text) { _ in
                proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
            }
            .onChange(of: model.showsThinkingBubble) { shown in
                guard shown else { return }
                withAnimation { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
            }
            }

            MuseAttachmentComposer(model: model, draft: $draft, overlay: false,
                                   showsMenu: !model.isRecordingVoice && model.pendingVoiceNote == nil) {
                if model.isRecordingVoice {
                    HStack(spacing: 10) {
                        Image(systemName: "waveform").foregroundColor(.red)
                        Text(model.voiceRecordMode == .hold
                             ? PalL10n.format("recording.release_format", model.recordingSeconds)
                             : PalL10n.format("recording.progress_format", model.recordingSeconds))
                            .font(.subheadline.monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 15)
                    .frame(minHeight: 46)
                    .background(MuseTheme.elevated)
                    .clipShape(Capsule())
                } else if let note = model.pendingVoiceNote {
                    HStack(spacing: 10) {
                        Button { model.pendingVoiceNote = nil } label: {
                            Image(systemName: "trash")
                                .font(.headline)
                                .frame(width: 40, height: 44)
                        }
                        .accessibilityLabel(PalL10n.text("Удалить заметку"))
                        Text(PalL10n.format("voice.note_format", note.seconds))
                            .font(.subheadline.monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                    }
                    .padding(.trailing, 6)
                    .frame(minHeight: 46)
                    .background(MuseTheme.elevated)
                    .clipShape(Capsule())
                } else {
                    MuseComposerField(text: $draft, isFocused: $isComposerFocused)
                        .disabled(model.runtimeState != .registered)
                }

                if (model.isSendingChat || model.isAwaitingReply) && !model.isRecordingVoice {
                    Button(action: model.stopCurrentReply) {
                        Image(systemName: "stop.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .background(MuseTheme.accent)
                            .clipShape(Circle())
                    }
                    .accessibilityLabel(PalL10n.text("Остановить ответ"))
                } else if model.pendingVoiceNote != nil && !model.isRecordingVoice {
                    Button(action: model.sendPendingVoiceNote) {
                        Image(systemName: "arrow.up")
                            .font(.headline.weight(.bold))
                            .foregroundColor(model.canSubmitVoiceNote ? .white : MuseTheme.secondary)
                            .frame(width: 44, height: 44)
                            .background(model.canSubmitVoiceNote ? MuseTheme.accent : MuseTheme.elevated)
                            .clipShape(Circle())
                    }
                    .disabled(!model.canSubmitVoiceNote)
                    .accessibilityLabel(PalL10n.text(
                        model.canSendToMuse ? "Отправить" : "Сохранить в очередь голосовых заметок"
                    ))
                // Stays the same view across recording, or a held press would be cancelled.
                } else if hasDraft && !model.isRecordingVoice {
                    Button(action: sendDraft) {
                        Image(systemName: model.isSendingChat ? "ellipsis" : "arrow.up")
                            .font(.headline.weight(.bold))
                            .foregroundColor(canSend ? .white : MuseTheme.secondary)
                            .frame(width: 44, height: 44)
                            .background(canSend ? MuseTheme.accent : MuseTheme.elevated)
                            .clipShape(Circle())
                    }
                    .disabled(!canSend)
                    .accessibilityLabel("Отправить")
                } else {
                    HStack(spacing: 8) {
                        if model.anyLiveCallEnabled { VoiceCallButton(model: model) }
                        VoiceRecordButton(model: model)
                    }
                }
            }
            .id(model.activeChatSessionID)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(MuseTheme.bar)
            .overlay(alignment: .top) {
                if let voiceHint = model.voiceHint {
                    Text(voiceHint)
                        .font(.caption2)
                        .foregroundColor(MuseTheme.secondary)
                        .offset(y: -17)
                }
            }
        }
        .background(MuseTheme.background.ignoresSafeArea())
        .navigationBarHidden(true)
        .fullScreenCover(item: $model.fullScreenReply) { item in
            MuseFullScreenReply(item: item) { model.fullScreenReply = nil }
        }
    }

    private var hasDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        model.canSendToMuse && hasDraft
    }

    private func sendDraft() {
        guard canSend else { return }
        let message = draft
        draft = ""
        model.sendChat(message)
    }
}

/// Muse's face: its still picture, with the videos over it as soon as they are ready, or a
/// placeholder that fills the whole square and says the avatar is still being synced.
private struct MuseAvatarFace: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        ZStack {
            if let data = model.agentAvatar, let avatar = UIImage(data: data) {
                Image(uiImage: avatar).resizable().scaledToFit()
            } else if model.avatarFiles.isEmpty {
                MuseAvatarSyncPlaceholder()
            }
            if !model.avatarFiles.isEmpty && !model.voiceCall.phase.isActive {
                MuseAvatarPlayer(files: model.avatarFiles, name: model.avatarAnimationName, version: model.avatarVersion)
            }
        }
    }
}

/// Stands in for the server's avatar until it arrives. It takes the same footprint the avatar
/// will take, so the face never looks small while waiting, and it says plainly that a sync is
/// running, so the wait is never mistaken for a frozen app. In a tiny header there is no room
/// for words: the mark alone carries the accessibility label.
private struct MuseAvatarSyncPlaceholder: View {
    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                LinearGradient(colors: [MuseTheme.accent, MuseTheme.blue],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: side * 0.07) {
                    Image(systemName: "sparkles")
                        .font(.system(size: side >= 90 ? side * 0.24 : side * 0.3, weight: .semibold))
                        .foregroundColor(.white)
                    if side >= 90 {
                        Text(PalL10n.text("Ждём синхронизации с сервером…"))
                            .font(.system(size: max(12, side * 0.075), weight: .semibold))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.6)
                            .padding(.horizontal, side * 0.1)
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(max(0.7, side / 160))
                    } else {
                        // A tiny header square has no room for the sentence, but the wait must
                        // still be readable, so the shortest honest word stands in for it.
                        Text(PalL10n.text("Ждём…"))
                            .font(.system(size: max(10, side * 0.22), weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityLabel(PalL10n.text("Ждём синхронизации с сервером…"))
    }
}

private struct MuseSettingsButton: View {
    @ObservedObject var model: MuseAppModel
    var showsTitle = true
    var fillsWidth = false
    var prominentCircle = false

    var body: some View {
        Button { model.isSettingsOpen = true } label: {
            if showsTitle {
                Label(PalL10n.text("Настройки"), systemImage: "gearshape.fill")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundColor(MuseTheme.accent)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 44)
                    .background(MuseTheme.elevated)
                    .clipShape(Capsule())
            } else if prominentCircle {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(MuseTheme.accent)
                    .frame(width: 44, height: 44)
                    .background(MuseTheme.elevated)
                    .clipShape(Circle())
                    .accessibilityLabel(PalL10n.text("Настройки"))
            } else {
                Image(systemName: "gearshape.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel(PalL10n.text("Настройки"))
            }
        }
        .frame(maxWidth: fillsWidth ? .infinity : nil)
    }
}

/// Shrinks ordinary long names, then scrolls names that still cannot fit at the minimum scale.
private struct MuseAdaptiveName: View {
    let name: String
    let pointSize: CGFloat
    let minimumScale: CGFloat
    var centered = false
    @State private var marqueeStartedAt = Date()

    private var uiFont: UIFont { .systemFont(ofSize: pointSize, weight: .semibold) }
    private var naturalWidth: CGFloat {
        ceil((name as NSString).size(withAttributes: [.font: uiFont]).width)
    }

    var body: some View {
        GeometryReader { proxy in
            if naturalWidth * minimumScale <= proxy.size.width {
                Text(name)
                    .font(.system(size: pointSize, weight: .semibold))
                    .multilineTextAlignment(centered ? .center : .leading)
                    .lineLimit(1)
                    .minimumScaleFactor(minimumScale)
                    .allowsTightening(true)
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: centered ? .center : .leading
                    )
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let travel = max(0, naturalWidth - proxy.size.width)
                    let pause: TimeInterval = 1.25
                    let movement = max(1, TimeInterval(travel / 24))
                    let cycle = pause * 2 + movement * 2
                    let elapsed = max(0, context.date.timeIntervalSince(marqueeStartedAt))
                        .truncatingRemainder(dividingBy: cycle)
                    let offset: CGFloat = {
                        if elapsed < pause { return 0 }
                        if elapsed < pause + movement {
                            return -travel * CGFloat((elapsed - pause) / movement)
                        }
                        if elapsed < pause * 2 + movement { return -travel }
                        return -travel * CGFloat(1 - (elapsed - pause * 2 - movement) / movement)
                    }()
                    Text(name)
                        .font(.system(size: pointSize, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: offset)
                        .frame(maxHeight: .infinity, alignment: .leading)
                }
            }
        }
        .frame(height: ceil(pointSize * 1.3))
        .clipped()
        .accessibilityLabel(name)
        .onChange(of: name) { _ in marqueeStartedAt = Date() }
    }
}

/// Portrait iPad keeps identity and controls centered in their own middle column between avatar and cards.
/// Compact actions shared by every main-screen layout. Files belong to the composer's + menu.
private struct MuseCompactChatTools: View {
    @ObservedObject var model: MuseAppModel
    @ObservedObject var call: MuseVoiceCall
    var prominent = false
    var vertical = false
    @State private var isChatSwitcherOpen = false

    init(model: MuseAppModel, prominent: Bool = false, vertical: Bool = false) {
        self.model = model
        self.call = model.voiceCall
        self.prominent = prominent
        self.vertical = vertical
    }

    var body: some View {
        Group {
            if vertical {
                VStack(spacing: prominent ? 12 : 0) { tools }
            } else {
                HStack(spacing: prominent ? 12 : 0) { tools }
            }
        }
    }

    @ViewBuilder
    private var tools: some View {
            Button {
                call.isMuted.toggle()
            } label: {
                toolIcon(micToolIcon, color: micToolColor)
            }
            .accessibilityLabel(micToolLabel)

            Button(action: model.toggleHeyMuseFromMainScreen) {
                toolIcon(heyMuseIcon, color: heyMuseColor)
            }
            .accessibilityLabel(heyMuseLabel)

            Button {
                call.isSpeakerMuted.toggle()
            } label: {
                toolIcon(call.isSpeakerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                         color: call.isSpeakerMuted ? .red : MuseTheme.mint)
            }
            .accessibilityLabel(call.isSpeakerMuted ? PalL10n.text("Включить динамик") : PalL10n.text("Выключить динамик"))

            Button {
                isChatSwitcherOpen = true
            } label: {
                toolIcon(
                    model.activeChatSessionID == nil ? "bubble.left" : "bubble.left.and.bubble.right",
                    color: MuseTheme.accent,
                    dimmed: model.isSendingChat || model.isAwaitingReply
                )
                .overlay(alignment: .topTrailing) {
                    if model.activeChatSessionID == nil {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 9, height: 9)
                            .overlay(
                                Circle()
                                    .stroke(Color(UIColor.systemBackground), lineWidth: 1.5)
                            )
                            .offset(x: 2, y: -2)
                    }
                }
            }
            .disabled(model.isSendingChat || model.isAwaitingReply)
            .accessibilityLabel(model.activeChatTitle)
            .popover(isPresented: $isChatSwitcherOpen, arrowEdge: .top) {
                MuseChatSwitcherPopover(model: model, isPresented: $isChatSwitcherOpen)
            }
    }

    @ViewBuilder
    private func toolIcon(_ systemName: String, color: Color, dimmed: Bool = false) -> some View {
        if prominent {
            Image(systemName: systemName)
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(color)
                .frame(width: 44, height: 44)
                .background(MuseTheme.elevated)
                .clipShape(Circle())
                .opacity(dimmed ? 0.4 : 1)
        } else {
            Image(systemName: systemName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(color)
                .frame(width: 40, height: 44)
                .opacity(dimmed ? 0.4 : 1)
        }
    }

    private var heyMuseActiveInSession: Bool {
        model.heyMuseListening || (model.heyMuseEnabled && (model.isVoiceCallOpen || call.phase.isActive || model.isRecordingVoice))
    }

    private var micToolIcon: String {
        if prominent {
            return call.isMuted ? "mic.slash.fill" : "mic.fill"
        }
        return call.isMuted ? "mic.slash.circle.fill" : "mic.circle.fill"
    }

    private var micToolColor: Color {
        call.isMuted ? .red : MuseTheme.mint
    }

    private var micToolLabel: String {
        call.isMuted ? PalL10n.text("Включить микрофон") : PalL10n.text("Выключить микрофон")
    }

    private var heyMuseIcon: String {
        if prominent {
            return model.heyMuseEnabled ? "waveform" : "waveform.slash"
        }
        return model.heyMuseEnabled ? "waveform.circle.fill" : "waveform.circle"
    }

    private var heyMuseColor: Color {
        if heyMuseActiveInSession { return MuseTheme.mint }
        return model.heyMuseEnabled ? .orange : MuseTheme.secondary
    }

    private var heyMuseLabel: String {
        if heyMuseActiveInSession { return PalL10n.text("Hey Muse слушает") }
        return model.heyMuseEnabled
            ? PalL10n.text("Hey Muse включён, но сейчас не слушает")
            : PalL10n.text("Hey Muse выключен")
    }
}

/// What Muse puts on the screen beside the chat: its card, its picture and its caption.
private struct MuseChatSwitcherPopover: View {
    @ObservedObject var model: MuseAppModel
    @Binding var isPresented: Bool
@State private var pendingServerDelete: MuseChatSession?
    @State private var renamingSession: MuseChatSession?
    @State private var renameText = ""

    private var boundSessions: [MuseChatSession] {
        model.chatSessions.filter { model.isGadgetChat($0.id) }
    }

    private var otherSessions: [MuseChatSession] {
        model.chatSessions.filter { !model.isGadgetChat($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(PalL10n.text("Чаты"))
                    .font(.headline)
                Spacer()
                if !isPad {
                    Button(PalL10n.text("Готово")) {
                        isPresented = false
                    }
                    .font(.subheadline.weight(.medium))
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    chatRow(
                        title: PalL10n.text("Основной чат"),
                        icon: "bubble.left",
                        isActive: model.activeChatSessionID == nil,
                        isGadget: false,
                        sessionID: nil
                    ) {
                        model.selectChat(nil)
                        isPresented = false
                    }

                    ForEach(boundSessions) { session in
                        chatRow(
                            title: session.title,
                            icon: isPad ? "ipad" : "iphone",
                            isActive: model.activeChatSessionID == session.id,
                            isGadget: true,
                            sessionID: session.id
                        ) {
                            model.selectChat(session.id)
                            isPresented = false
                        }
                    }

                    ForEach(otherSessions) { session in
                        HStack(spacing: 6) {
                            chatRow(
                                title: session.title,
                                icon: "bubble.left.and.bubble.right",
                                isActive: model.activeChatSessionID == session.id,
                                isGadget: false,
                                sessionID: session.id
                            ) {
                                model.selectChat(session.id)
                                isPresented = false
                            }

                            Button {
                                renameText = session.title
                                renamingSession = session
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 14))
                                    .foregroundColor(MuseTheme.secondary)
                                    .frame(width: 34, height: 34)
                                    .background(Color.gray.opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("名前を変更")

                            Button {
                                if model.chatExistsOnServer(session.id) {
                                    pendingServerDelete = session
                                } else {
                                    model.deleteSideChat(session.id)
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 14))
                                    .foregroundColor(.red.opacity(0.85))
                                    .frame(width: 34, height: 34)
                                    .background(Color.red.opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(PalL10n.text("Удалить чат"))
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            .frame(maxHeight: isPad ? 320 : .infinity)

            Divider()

            VStack(alignment: .leading, spacing: 2) {
                actionRow(title: PalL10n.text("Подключить чат"), systemImage: "link") {
                    isPresented = false
                    model.beginConnectingChat()
                }
                actionRow(title: PalL10n.text("Обновить чаты"), systemImage: "arrow.clockwise") {
                    model.refreshChatSessions()
                }
                .disabled(model.isRefreshingChats)
                actionRow(title: PalL10n.text("Новый чат"), systemImage: "plus.bubble") {
                    isPresented = false
                    model.createSideChat()
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 12)
        }
        .frame(minWidth: isPad ? 320 : nil, maxWidth: isPad ? 360 : .infinity)
        .alert(item: $pendingServerDelete) { session in
            Alert(
                title: Text(PalL10n.text("Удалить чат на этом устройстве?")),
                message: Text(PalL10n.text("Протокол Muse не позволяет удалять чаты на сервере из гаджета. Чат скроется здесь, а полностью удалить его можно в приложении Muse.")),
                primaryButton: .destructive(Text(PalL10n.text("Удалить"))) {
                    model.deleteSideChat(session.id)
                },
                secondaryButton: .cancel(Text(PalL10n.text("Отмена")))
            )
        }
        .alert("名前を変更", isPresented: Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } }
        )) {
            TextField("名前", text: $renameText)
            Button("キャンセル", role: .cancel) { renamingSession = nil }
            Button("保存") {
                if let session = renamingSession { model.renameChat(session.id, title: renameText) }
                renamingSession = nil
            }
        }
    }

    @ViewBuilder
    private func chatRow(
        title: String,
        icon: String,
        isActive: Bool,
        isGadget: Bool,
        sessionID: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: isGadget ? .semibold : .regular))
                    .foregroundColor(isGadget ? MuseTheme.accent : (isActive ? MuseTheme.blue : MuseTheme.secondary))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(isGadget ? .subheadline.weight(.semibold) : .subheadline)
                        .foregroundColor(isGadget ? MuseTheme.accent : .primary)
                        .lineLimit(1)
                    if let subtitle = chatSubtitle(sessionID: sessionID) {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundColor(MuseTheme.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                let unread = model.unreadChatCount(sessionID: sessionID)
                if unread > 0 {
                    Text("\(unread)")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red)
                        .clipShape(Capsule())
                }

                if isGadget {
                    Text(PalL10n.text("Это устройство"))
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(MuseTheme.accent)
                        .clipShape(Capsule())
                }

                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundColor(isGadget ? MuseTheme.accent : MuseTheme.blue)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, isGadget ? 10 : 8)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isGadget ? MuseTheme.accent.opacity(0.16) : (isActive ? MuseTheme.blue.opacity(0.10) : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isGadget ? MuseTheme.accent.opacity(0.55) : Color.clear, lineWidth: 1.2)
            )
        }
        .buttonStyle(.plain)
    }

    private func chatSubtitle(sessionID: String?) -> String? {
        if let sessionID, let activity = model.otherChatActivity[sessionID], !activity.isEmpty {
            return activity
        }
        guard let item = model.lastChatItem(sessionID: sessionID) else { return nil }
        let preview = item.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let time = item.createdAt.formatted(date: .omitted, time: .shortened)
        return preview.isEmpty ? time : "\(time)  \(preview)"
    }

    private func actionRow(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 15))
                    .foregroundColor(MuseTheme.accent)
                    .frame(width: 22)
                Text(title)
                    .font(.subheadline)
                    .foregroundColor(.primary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MuseScreenItems: View {
    @ObservedObject var model: MuseAppModel
    var usesCompactCard = false
    var cardMaxWidth: CGFloat?
    var showsCard = true
    var fillsCompactCard = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if MuseAppVersion.isTestFlight {
                    MuseTestFlightCard()
                }
                if showsCard, let card = model.card {
                    MuseWidgetCard(
                        card: card,
                        compact: usesCompactCard,
                        fillsCompactSpace: fillsCompactCard
                    ) { model.card = nil }
                        .frame(
                            maxWidth: cardMaxWidth,
                            minHeight: fillsCompactCard ? 133 : nil,
                            maxHeight: fillsCompactCard ? 133 : nil,
                            alignment: .topLeading
                        )
                }
                if let image = model.drawnImage {
                    MuseDrawnImagePanel(image: image) { model.drawnImage = nil }
                }
                if !model.caption.isEmpty {
                    Text(model.caption)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// An iPad held sideways: the face at the top of a column, with room below for what Muse shows.
private struct MuseAvatarSidePanel: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        GeometryReader { proxy in
            // One size for the avatar and the call: the largest square that stays wholly above
            // an open docked keyboard, together with the name on top. The panel's height here is
            // already the keyboard-avoided one, so nothing above the keyboard gets sliced by it.
            // The app's own tools stand in a column on the left, clear of the keyboard as well.
            let toolsWidth: CGFloat = 44
            let nameRow: CGFloat = 28
            let side = max(100, min(proxy.size.width - 32 - toolsWidth - 12, proxy.size.height - 32 - nameRow))
            VStack(alignment: .leading, spacing: 6) {
                // The name lives on top, small and tight: under the square an open keyboard
                // used to slice it through the letters.
                MuseAdaptiveName(
                    name: model.agentIdentity?.name.isEmpty == false ? model.agentIdentity!.name : "Muse",
                    pointSize: 17,
                    minimumScale: 0.6,
                    centered: true
                )
                .frame(maxWidth: .infinity, minHeight: 22)
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 12) {
                        Circle()
                            .fill(model.runtimeState == .registered ? MuseTheme.mint : Color.orange)
                            .frame(width: 21, height: 21)
                            .frame(width: 44, height: 44)
                            .background(MuseTheme.elevated)
                            .clipShape(Circle())
                            .accessibilityLabel(model.chatStatus)
                        MuseCompactChatTools(model: model, prominent: true, vertical: true)
                        MuseSettingsButton(model: model, showsTitle: false, prominentCircle: true)
                    }
                    .frame(height: side, alignment: .center)
                    // A call shows in the avatar's square, over the avatar, which keeps running underneath.
                    MuseAvatarFace(model: model)
                        .overlay {
                            if model.callIsInline && (model.isVoiceCallOpen || model.voiceCall.phase.isActive) {
                                MuseVoiceCallView(model: model, call: model.voiceCall, inline: true, inSquare: true)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .frame(width: side, height: side)
                }
                // The card spans the whole left part of the window, under the tools and square.
                MuseScreenItems(model: model)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(MuseTheme.bar)
        }
    }
}

/// An iPad held upright: the face beside its name and what Muse shows, above the chat.
private struct MuseAvatarTopBand: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        // During a call the square grows to hold the call's buttons over the picture. The band
        // keeps one composition in both states: the avatar at the left, the name beside it in
        // one row with the five plain control icons, and the card under them, full width.
        let side: CGFloat = model.isVoiceCallOpen ? 300 : 168
        HStack(alignment: .top, spacing: 16) {
            MuseAvatarFace(model: model)
                .overlay {
                    if model.callIsInline && (model.isVoiceCallOpen || model.voiceCall.phase.isActive) {
                        MuseVoiceCallView(model: model, call: model.voiceCall, inline: true, inSquare: true)
                    }
                }
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 0) {
                    MuseAdaptiveName(
                        name: model.agentIdentity?.name.isEmpty == false ? model.agentIdentity!.name : "Muse",
                        pointSize: 22,
                        minimumScale: 0.5,
                        centered: false
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Circle()
                        .fill(model.runtimeState == .registered ? MuseTheme.mint : Color.orange)
                        .frame(width: 18, height: 18)
                        .frame(width: 40, height: 44)
                        .accessibilityLabel(model.chatStatus)
                    MuseCompactChatTools(model: model)
                    MuseSettingsButton(model: model, showsTitle: false)
                }
                // The card fills whatever the column has left under the name row, so the two
                // halves of the band end at the same line and no gap stays under the avatar.
                MuseScreenItems(model: model, usesCompactCard: true, fillsCompactCard: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(height: side, alignment: .top)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MuseTheme.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct MuseChatHeader: View {
    @ObservedObject var model: MuseAppModel
    var card: MuseCard?

    private var status: String { model.chatStatus }

    /// Being connected needs no words. Anything else that is going on gets a small line under the name.
    private var showsStatusLine: Bool {
        status != PalL10n.text("Подключено")
    }

    var body: some View {
        HStack(spacing: 10) {
            MuseAvatarFace(model: model)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            // The dot alone says connected, which leaves a small screen's width to the name.
            Circle()
                .fill(model.runtimeState == .registered ? MuseTheme.mint : Color.orange)
                .frame(width: 18, height: 18)
                .accessibilityLabel(model.chatStatus)
            // The status is offset rather than stacked, so the name stays put when it comes and goes.
            ZStack(alignment: .leading) {
                MuseAdaptiveName(
                    name: model.agentIdentity?.name.isEmpty == false ? model.agentIdentity!.name : "Muse",
                    pointSize: 17,
                    minimumScale: 0.55
                )
                if showsStatusLine {
                    Text(status)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(MuseTheme.secondary)
                        .lineLimit(1)
                        .offset(y: 17)
                }
            }
            .frame(maxWidth: card == nil ? .infinity : 140, alignment: .leading)
            if let card {
                MuseWidgetCard(card: card, compact: true) { model.card = nil }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.showsThinkingBubble {
                ProgressView()
                    .scaleEffect(0.8)
                    .accessibilityLabel(PalL10n.text("Думает…"))
            }
            Button(action: model.openKohakuPhone) {
                Image(systemName: "phone.circle.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundColor(MuseTheme.mint)
                    .frame(width: 40, height: 44)
            }
            .accessibilityLabel("こはく電話（irodori）を開く")
            MuseCompactChatTools(model: model)
            MuseSettingsButton(model: model, showsTitle: false)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
        .background(MuseTheme.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct MuseFullScreenReply: View {
    let item: MuseChatItem
    let close: () -> Void
    @State private var textSize: CGFloat = 24

    var body: some View {
        let cleanedText = MuseSandboxMarkup.parse(MuseWidgetMarkup.parse(item.text).text).text
        NavigationView {
            ScrollView {
                Text(MuseChatMarkdown.attributed(cleanedText.isEmpty ? item.text : cleanedText))
                    .font(.system(size: textSize, weight: .regular, design: .rounded))
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(28)
                    .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(MuseTheme.background.ignoresSafeArea())
            .navigationTitle(PalL10n.text("Ответ Muse"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarLeading) {
                    Button { textSize = max(17, textSize - 2) } label: {
                        Image(systemName: "textformat.size.smaller")
                    }
                    Button { textSize = min(44, textSize + 2) } label: {
                        Image(systemName: "textformat.size.larger")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(PalL10n.text("Закрыть"), action: close)
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct MuseDocumentsView: View {
    @ObservedObject var model: MuseAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var remoteName = ""
    @State private var importsDocument = false
    @State private var preview: MuseDocumentPreview?

    var body: some View {
        NavigationView {
            List {
                Section {
                    TextField(PalL10n.text("Имя файла, например notes.txt"), text: $remoteName)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    Button {
                        model.downloadDocument(remoteName)
                    } label: {
                        Label(PalL10n.text("Получить из Muse"), systemImage: "arrow.down.doc")
                    }
                    .disabled(model.isTransferringDocument || model.vmFilesAllowed == false
                              || remoteName.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button { importsDocument = true } label: {
                        Label(PalL10n.text("Выбрать и отправить"), systemImage: "arrow.up.doc")
                    }
                    .disabled(model.isTransferringDocument || model.vmFilesAllowed == false)
                } header: {
                    Text(PalL10n.text("Обмен с Muse"))
                } footer: {
                    Text(PalL10n.text(model.vmFilesAllowed == false
                        ? "Сервер Muse не разрешает этому гаджету обмен файлами, поэтому кнопки выключены. Документ можно отправить в чат через +, а сохранённые файлы ниже остаются доступны."
                        : "Файлы до 1 МБ хранятся только в отдельной папке Pal Again. Сервер Muse может запретить файловый маршрут для вашего токена."))
                }

                if model.isTransferringDocument || model.documentStatus != nil {
                    Section {
                        HStack(spacing: 12) {
                            if model.isTransferringDocument { ProgressView() }
                            Text(model.documentStatus ?? "")
                                .foregroundColor(MuseTheme.secondary)
                        }
                    }
                }

                Section(PalL10n.text("На этом устройстве")) {
                    if model.documentFiles.isEmpty {
                        Text(PalL10n.text("Сохранённых документов пока нет."))
                            .foregroundColor(MuseTheme.secondary)
                    }
                    ForEach(model.documentFiles, id: \.self) { url in
                        Button { preview = MuseDocumentPreview(url: url) } label: {
                            Label(url.lastPathComponent, systemImage: "doc.text")
                        }
                        .swipeActions {
                            Button(role: .destructive) { model.removeLocalDocument(url) } label: {
                                Label(PalL10n.text("Удалить"), systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle(PalL10n.text("Документы"))
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(PalL10n.text("Готово")) { dismiss() }
                }
            }
            .fileImporter(isPresented: $importsDocument, allowedContentTypes: [.data]) { result in
                if case .success(let url) = result { model.uploadDocument(url) }
            }
            .sheet(item: $preview) { item in
                MuseQuickLook(url: item.url)
            }
        }
        .navigationViewStyle(.stack)
        .onAppear(perform: model.refreshDocuments)
    }
}

struct MuseDocumentPreview: Identifiable {
    let id = UUID()
    let url: URL
}

private struct MuseQuickLook: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(url: url, dismiss: dismiss) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let preview = QLPreviewController()
        preview.dataSource = context.coordinator
        preview.navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: PalL10n.text("Готово"),
            style: .done,
            target: context.coordinator,
            action: #selector(Coordinator.close)
        )
        // Wrapping QLPreviewController in a UINavigationController restores Apple's native
        // QuickLook chrome: Share (Save to Files, Save Image, AirDrop, Print), Markup, and title.
        let nav = UINavigationController(rootViewController: preview)
        context.coordinator.preview = preview
        return nav
    }

    func updateUIViewController(_ nav: UINavigationController, context: Context) {
        context.coordinator.url = url
        context.coordinator.dismiss = dismiss
        context.coordinator.preview?.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        var dismiss: DismissAction
        weak var preview: QLPreviewController?

        init(url: URL, dismiss: DismissAction) {
            self.url = url
            self.dismiss = dismiss
        }

        @objc func close() {
            dismiss()
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

private struct MuseWidgetCard: View {
    let card: MuseCard
    /// A single-line preview for narrow layouts; tapping it reveals the complete body above the chat.
    var compact = false
    var fillsCompactSpace = false
    let dismiss: () -> Void
    @State private var isExpanded = false

    private var iconName: String {
        card.kind == .timer ? "timer" : card.kind == .progress ? "chart.bar.fill" : "rectangle.on.rectangle.angled"
    }

    private func remaining(at date: Date) -> TimeInterval? {
        guard let duration = card.durationSeconds else { return nil }
        return max(0, duration - date.timeIntervalSince(card.shownAt))
    }

    private func timerText(_ remaining: TimeInterval) -> String {
        let seconds = Int(remaining.rounded(.up))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let tail = seconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, tail)
            : String(format: "%02d:%02d", minutes, tail)
    }

    private func compactRow(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    if !card.body.isEmpty { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: iconName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(MuseTheme.accent)
                        Text(card.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if !card.body.isEmpty {
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.bold))
                                .foregroundColor(MuseTheme.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(PalL10n.text(isExpanded ? "Свернуть карточку" : "Раскрыть карточку"))
                Spacer(minLength: 4)
                if let value = remaining(at: date) {
                    Text(timerText(value))
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .foregroundColor(value == 0 ? .red : MuseTheme.accent)
                } else if let progress = card.progress {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundColor(MuseTheme.accent)
                }
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(PalL10n.text("Закрыть карточку"))
            }
            if let duration = card.durationSeconds, let value = remaining(at: date) {
                ProgressView(value: duration - value, total: duration).tint(MuseTheme.accent)
            } else if let progress = card.progress {
                ProgressView(value: progress).tint(MuseTheme.accent)
            }
            if fillsCompactSpace, !card.body.isEmpty {
                Button { isExpanded = true } label: {
                    Text(card.body)
                        .font(.footnote)
                        .foregroundColor(MuseTheme.secondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(PalL10n.text("Раскрыть карточку"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(
            maxWidth: .infinity,
            maxHeight: fillsCompactSpace ? .infinity : nil,
            alignment: .topLeading
        )
        .background(MuseTheme.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .popover(isPresented: $isExpanded, arrowEdge: .top) {
            expandedCard(at: date)
        }
    }

    private func expandedCard(at date: Date) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: iconName)
                        .font(.headline)
                        .foregroundColor(MuseTheme.accent)
                    Text(card.title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button { isExpanded = false } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .frame(width: 30, height: 30)
                            .background(MuseTheme.elevated)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(PalL10n.text("Свернуть карточку"))
                }
                if let value = remaining(at: date) {
                    Text(timerText(value))
                        .font(.system(.title2, design: .monospaced).weight(.semibold))
                        .foregroundColor(value == 0 ? .red : MuseTheme.accent)
                }
                if let duration = card.durationSeconds, let value = remaining(at: date) {
                    ProgressView(value: duration - value, total: duration).tint(MuseTheme.accent)
                } else if let progress = card.progress {
                    ProgressView(value: progress).tint(MuseTheme.accent)
                }
                if !card.body.isEmpty {
                    Text(card.body)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(18)
        }
        .frame(idealWidth: 420, maxWidth: 520, idealHeight: 320, maxHeight: 520)
        .background(MuseTheme.background)
    }

    var body: some View {
        TimelineView(.periodic(from: card.shownAt, by: card.kind == .timer ? 1 : 60)) { context in
            if compact {
                compactRow(at: context.date)
            } else {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: iconName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(MuseTheme.accent)
                    .frame(width: 32, height: 32)
                    .background(MuseTheme.accent.opacity(0.13))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(card.title)
                            .font(.headline)
                        Spacer(minLength: 8)
                        if let value = remaining(at: context.date) {
                            Text(timerText(value))
                                .font(.system(.headline, design: .monospaced).weight(.semibold))
                                .foregroundColor(value == 0 ? .red : MuseTheme.accent)
                        } else if let progress = card.progress {
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.headline.monospacedDigit())
                                .foregroundColor(MuseTheme.accent)
                        }
                    }
                    if let duration = card.durationSeconds,
                       let value = remaining(at: context.date) {
                        ProgressView(value: duration - value, total: duration)
                            .tint(MuseTheme.accent)
                    } else if let progress = card.progress {
                        ProgressView(value: progress)
                            .tint(MuseTheme.accent)
                    }
                    if !card.body.isEmpty {
                        Text(card.body)
                            .font(.subheadline)
                            .foregroundColor(MuseTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .frame(width: 30, height: 30)
                        .background(MuseTheme.elevated)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Закрыть карточку")
            }
            .museCard()
            .accessibilityElement(children: .contain)
            }
        }
    }
}

private struct VoiceCallButton: View {
    @ObservedObject var model: MuseAppModel

    var body: some View {
        Button(action: model.openVoiceCall) {
            Image(systemName: "phone.fill")
                .font(.headline)
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .background(MuseTheme.accent)
                .clipShape(Circle())
                .opacity(model.isCallReady && !model.isRecordingVoice ? 1 : 0.4)
        }
        .disabled(!model.isCallReady || model.isRecordingVoice)
        .accessibilityLabel(PalL10n.text("Поговорить с Muse голосом"))
    }
}

private struct MuseVoiceCallView: View {
    @ObservedObject var model: MuseAppModel
    @ObservedObject var call: MuseVoiceCall
    /// On an iPad the call takes the avatar's own place beside the chat, on its background.
    var inline = false
    /// In the wide band of an upright iPad, status and buttons go beside the picture.
    var beside = false
    /// On an iPad the call fills the avatar's square, with its status and buttons over the picture.
    var inSquare = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// An iPhone on its side: too little height for anything under the picture but one line.
    private var phoneSideways: Bool { !inline && verticalSizeClass == .compact }

    /// One line under the picture on a phone held sideways: Muse's latest words while it
    /// speaks, kept at their end so the line moves on as it talks, otherwise the status.
    private var runningLine: String {
        call.phase == .speaking && !call.reply.isEmpty ? call.reply : status
    }

    /// Muse's video comes upright with empty white above and below its avatar; every window
    /// keeps the middle part of the height, so the avatar is larger.
    private static let videoCrop: CGFloat = 0.6
    @Environment(\.colorScheme) private var colorScheme

    private var status: String {
        switch call.phase {
        case .idle, .connecting: return PalL10n.text("Соединяю с Muse…")
        case .listening:
            if call.isMuted { return PalL10n.text("Микрофон выключен") }
            if call.missedSentence { return PalL10n.text("Muse не расслышал, скажите ещё раз") }
            return call.isMuseReady ? PalL10n.text("Говорите, Muse слушает") : PalL10n.text("Muse готовится, сейчас поздоровается…")
        case .thinking: return PalL10n.text("Muse думает…")
        case .speaking: return PalL10n.text("Muse говорит")
        case .ended(let reason): return reason
        }
    }

    /// A call has two looks, as in Muse's own voice mode: at rest, and moving its lips while its
    /// voice is heard. The chat's listening, thinking and gesturing movements are not used here.
    private var avatarAnimation: String {
        if call.phase.isActive, call.isVoiceAudible,
           model.avatarFiles[MuseAppModel.callSpeakingAnimation] != nil {
            return MuseAppModel.callSpeakingAnimation
        }
        return MuseAvatarState.idle.rawValue
    }

    private var statusIcon: String {
        switch call.phase {
        case .speaking: return "speaker.wave.3.fill"
        case .thinking: return "ellipsis"
        case .ended: return "phone.down.fill"
        default: return call.isMuted ? "mic.slash.fill" : "waveform"
        }
    }

    var body: some View {
        // One look everywhere, as in the iPad's square: Muse's picture fills the whole window and
        // the status, Muse's latest words and the buttons lie over it. A window wider than tall,
        // such as a phone on its side, has the buttons in a column on the right.
        GeometryReader { geometry in
            let wide = geometry.size.width > geometry.size.height * 1.15
            ZStack {
                // Pinned to the window, so a picture of another shape stays centred and inside it.
                squareFace
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                if wide {
                    HStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 6) {
                            Spacer(minLength: 0)
                            statusText
                        }
                        .padding(.leading, 12)
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        VStack(spacing: 12) { controlButtons }
                            .padding(.horizontal, 12)
                            .frame(maxHeight: .infinity)
                    }
                    .foregroundColor(.white)
                } else if inSquare {
                    // In the iPad's square a docked keyboard covers the bottom: the call's
                    // buttons stand in a column on the left, clear of it, while the status
                    // keeps its place under the picture.
                    ZStack {
                        VStack(spacing: 8) {
                            Spacer(minLength: 0)
                            statusText
                        }
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity)
                        .background(
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                LinearGradient(colors: [.clear, Color.black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                                    .frame(height: min(geometry.size.height, 220))
                            }
                        )
                        HStack(spacing: 0) {
                            VStack(spacing: 12) { controlButtons }
                                .padding(.leading, 12)
                                .frame(maxHeight: .infinity)
                            Spacer(minLength: 0)
                        }
                        .foregroundColor(.white)
                    }
                } else {
                    VStack(spacing: 8) {
                        Spacer(minLength: 0)
                        if !inSquare { extras.foregroundColor(.white) }
                        statusText
                        HStack(spacing: 14) { controlButtons }
                    }
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
                    .padding(.bottom, inline ? 10 : 22)
                    .frame(maxWidth: .infinity)
                    .background(
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            LinearGradient(colors: [.clear, Color.black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                                .frame(height: min(geometry.size.height, 220))
                        }
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Group {
            if call.hasVideo && !call.isVideoHidden { model.avatarBackgroundColor } else if inline { MuseTheme.bar } else { MuseTheme.background }
        }.ignoresSafeArea())
        // Text and buttons stay readable on the white of Muse's video in dark mode too.
        .environment(\.colorScheme, call.hasVideo ? .light : colorScheme)
    }

    /// The status and Muse's latest words, white over the picture.
    private var statusText: some View {
        VStack(spacing: 4) {
            Label(status, systemImage: statusIcon)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            if !call.reply.isEmpty {
                Text(call.reply)
                    .font(.footnote)
                    .lineLimit(2)
                    .truncationMode(.head)
            }
        }
        .shadow(color: Color.black.opacity(0.4), radius: 2)
    }

    /// The whole square: Muse's video filling it, or the avatar moving with the call's voice.
    @ViewBuilder private var squareFace: some View {
        ZStack {
            if !call.hasVideo || call.isVideoHidden {
                ZStack {
                    MuseTheme.elevated
                    // Whole and centred in a window of any shape, like the avatar's moving video over it.
                    if let data = model.agentAvatar, let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFit()
                    }
                    if !model.avatarFiles.isEmpty {
                        MuseAvatarPlayer(files: model.avatarFiles, name: avatarAnimation, version: model.avatarVersion)
                    }
                }
            }
            if call.phase.isActive && call.isVideoCall {
                // Keep the display layer attached to the window from the start so the hardware
                // decoder and initial framing finish behind the scenes before fading in.
                model.avatarBackgroundColor.overlay(MuseVideoSurface(renderer: call.video, fills: false,
                                                     subject: call.videoSubject, videoSize: call.videoSize,
                                                     pictureInPicture: MusePictureInPicturePolicy.isEnabled))
                    .opacity(call.hasVideo && !call.isVideoHidden ? 1 : 0)
            }
        }
        .animation(.easeOut(duration: 0.2), value: call.hasVideo)
    }

    @ViewBuilder private var face: some View {
        if call.hasVideo && !call.isVideoHidden {
            // Muse's own video in a media call: its avatar, talking in sync with its voice.
            // No frame or corners: on the call's white background Muse's video, which comes
            // on white, blends in instead of sitting in it as a white card.
            MuseVideoSurface(renderer: call.video, fills: true)
                .aspectRatio(call.videoAspect / Self.videoCrop, contentMode: .fit)
                .clipped()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack {
                if let data = model.agentAvatar, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if model.avatarFiles.isEmpty {
                    Image(systemName: "person.wave.2.fill").resizable().scaledToFit().padding(36)
                        .foregroundColor(MuseTheme.accent)
                }
                // Muse's own avatar moves with the call, the way the SDK animates its avatar
                // locally: nothing extra comes from the server for it.
                if !model.avatarFiles.isEmpty {
                    MuseAvatarPlayer(files: model.avatarFiles, name: avatarAnimation, version: model.avatarVersion)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 280, maxHeight: 280)
            .background(MuseTheme.elevated)
            .clipShape(Circle())
            .overlay(Circle().stroke(call.phase == .speaking ? MuseTheme.accent : MuseTheme.stroke, lineWidth: 4))
        }
    }

    private var info: some View {
        VStack(spacing: 8) {
            Label(status, systemImage: statusIcon)
                .font(.headline)
                .multilineTextAlignment(.center)
            if !call.heard.isEmpty {
                Text(PalL10n.format("voice.call_heard_format", call.heard))
                    .font(.subheadline)
                    .foregroundColor(MuseTheme.secondary)
                    .lineLimit(inline ? 2 : nil)
            }
            if !call.reply.isEmpty {
                Text(call.reply)
                    .font(.body)
                    .lineLimit(inline ? 3 : nil)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, inline ? 0 : 24)
    }

    @ViewBuilder private var extras: some View {
        // Voice Isolation needs an A12 chip or later; iOS lets only the person pick it.
        if call.phase.isActive, MuseVoiceCall.canPickMicrophoneMode {
            Button(action: MuseVoiceCall.showMicrophoneModes) {
                Label(PalL10n.text("Режим микрофона"), systemImage: "waveform.badge.mic")
                    .font(.footnote)
            }
        }
        if !call.isVideoCall, model.avatarFiles[MuseAppModel.callSpeakingAnimation] == nil, !model.callAvatarRequested {
            Button(action: model.requestCallAvatar) {
                Label(PalL10n.text("Попросить Muse анимацию губ для звонков"), systemImage: "mouth")
                    .font(.footnote)
            }
            .disabled(!model.canSendToMuse)
        }
    }

    private var controls: some View {
        HStack(spacing: inline ? 12 : 16) { controlButtons }
    }

    @ViewBuilder private var controlButtons: some View {
        Group {
            if call.phase.isActive {
                roundButton(call.isMuted ? "mic.slash.fill" : "mic.fill",
                            label: call.isMuted ? "Включить микрофон" : "Выключить микрофон",
                            color: MuseTheme.elevated) { call.isMuted.toggle() }
                roundButton(call.isSpeakerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            label: call.isSpeakerMuted ? "Включить динамик" : "Выключить динамик",
                            color: MuseTheme.elevated) { call.isSpeakerMuted.toggle() }
                if !MuseVoiceCall.fullDuplex {
                    roundButton("hand.raised.fill", label: "Перебить", color: MuseTheme.elevated,
                                enabled: call.phase == .speaking) { call.interrupt() }
                }
                roundButton("phone.down.fill", label: "Завершить разговор", color: .red) { model.endCall() }
            } else if !model.isUserEndingCall {
                roundButton("phone.fill", label: "Позвонить снова", color: MuseTheme.accent) { model.startCallInOpenChat() }
                roundButton("xmark", label: "Закрыть", color: MuseTheme.elevated) { model.dismissCallUI() }
            } else {
                Color.clear.frame(height: inSquare ? 46 : (inline || phoneSideways || !isPad ? 56 : 64))
            }
        }
    }

    private func roundButton(_ icon: String, label: String, color: Color, enabled: Bool = true,
                             action: @escaping () -> Void) -> some View {
        // Over the picture a plain button is white with a dark icon, so it shows on a dark avatar,
        // on Muse's white video and in dark mode alike.
        let plain = color == MuseTheme.elevated
        let background = plain ? Color.white.opacity(0.92) : color
        let foreground: Color = plain ? .black : .white
        return Button(action: action) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(foreground)
                .frame(width: inSquare ? 46 : (inline || phoneSideways || !isPad ? 56 : 64),
                       height: inSquare ? 46 : (inline || phoneSideways || !isPad ? 56 : 64))
                .background(background)
                .clipShape(Circle())
                .shadow(color: Color.black.opacity(0.35), radius: 3, y: 1)
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityLabel(PalL10n.text(label))
    }
}

private struct MuseVideoSurface: UIViewRepresentable {
    let renderer: MuseVideoRenderer
    /// Fill the window and crop what does not fit, instead of fitting the whole picture.
    var fills = false
    /// The avatar's box in the picture: when known with the picture's size, the avatar itself is
    /// framed to the window, whatever the shape of the avatar or of the window.
    var subject: CGRect? = nil
    var videoSize: CGSize? = nil
    var pictureInPicture = false

    func makeCoordinator() -> MuseVideoPiPCoordinator {
        // The coordinator outlives this view's identity: a SwiftUI rebuild during the
        // background transition must not deallocate the PiP controller, or the floating
        // window dies a second after starting. The call's renderer owns it instead.
        if let existing = renderer.pipCoordinator as? MuseVideoPiPCoordinator { return existing }
        let coordinator = MuseVideoPiPCoordinator(renderer: renderer)
        renderer.pipCoordinator = coordinator
        return coordinator
    }

    func makeUIView(context: Context) -> MuseVideoLayerView {
        let view = context.coordinator.sourceView
        // The space beside the picture shows whatever is behind it, not black bars.
        view.backgroundColor = .clear
        view.clipsToBounds = true
        // While the layer lives in the Picture in Picture window, a SwiftUI rebuild must not
        // yank it back into a fresh inline view: the floating window would go black.
        if !renderer.pictureInPictureActive { view.renderer = renderer }
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: MuseVideoLayerView, context: Context) {
        guard renderer.pipCoordinator === context.coordinator else { return }
        if view.renderer !== renderer, !renderer.pictureInPictureActive { view.renderer = renderer }
        view.videoSize = videoSize
        view.subject = subject
        context.coordinator.update(enabled: pictureInPicture, videoSize: videoSize, subject: subject)
        if subject == nil || videoSize == nil {
            renderer.layer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
        }
    }

    static func dismantleUIView(_ view: MuseVideoLayerView, coordinator: MuseVideoPiPCoordinator) {
        // PiP lifecycle belongs to the call's renderer, not to this view's identity: stopping
        // here killed the floating window whenever SwiftUI rebuilt the surface in background.
    }
}

private extension Notification.Name {
    static let museStartPictureInPicture = Notification.Name("MuseStartPictureInPicture")
}

enum MuseCallMicrophonePolicy {
    static func isMuted(microphoneEnabled: Bool) -> Bool { !microphoneEnabled }
    static func isMicrophoneEnabled(isMuted: Bool) -> Bool { !isMuted }
}

enum MusePictureInPicturePolicy {
    // Owner decision 2026-12-17: PiP on iPhone 6s is frozen — small screen, Modern stays fullscreen.
    static func isModelFrozen(_ machine: String) -> Bool { machine == "iPhone8,1" }

    static var isEnabled: Bool {
        isEnabled(machine: MuseHapticRoute.machineIdentifier,
                  systemSupported: AVPictureInPictureController.isPictureInPictureSupported())
    }

    static func isEnabled(machine: String, systemSupported: Bool) -> Bool {
        !isModelFrozen(machine) && systemSupported
    }

    static func isEnabled(osMajorVersion: Int, systemSupported: Bool) -> Bool {
        osMajorVersion >= 15 && systemSupported
    }
}

private final class MuseVideoPiPContentController: AVPictureInPictureVideoCallViewController {
    let videoView = MuseVideoLayerView()
    weak var sourceView: MuseVideoLayerView?
    weak var renderer: MuseVideoRenderer?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        NotificationCenter.default.addObserver(
            self, selector: #selector(applyAvatarBackground(_:)),
            name: .museAvatarBackgroundChanged, object: nil
        )
        videoView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(videoView)
        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            videoView.topAnchor.constraint(equalTo: view.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    @objc private func applyAvatarBackground(_ note: Notification) {
        view.backgroundColor = note.object as? UIColor ?? .white
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        videoView.renderer = renderer
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        sourceView?.renderer = renderer
    }
}

final class MuseVideoPiPCoordinator: NSObject, AVPictureInPictureControllerDelegate, MuseCallPiP {
    let sourceView = MuseVideoLayerView()
    private let renderer: MuseVideoRenderer
    private let contentController = MuseVideoPiPContentController()
    private(set) var controller: AVPictureInPictureController?
    private var enabled = false
    private var pictureInPictureStartInProgress = false
    private var startObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    init(renderer: MuseVideoRenderer) {
        self.renderer = renderer
        super.init()
        startObserver = NotificationCenter.default.addObserver(
            forName: .museStartPictureInPicture, object: renderer, queue: .main
        ) { [weak self] _ in
            guard let self, self.enabled, self.controller?.isPictureInPicturePossible == true else { return }
            self.controller?.startPictureInPicture()
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.controller?.isPictureInPictureActive == true else { return }
            self.controller?.stopPictureInPicture()
        }
    }

    deinit {
        if let startObserver { NotificationCenter.default.removeObserver(startObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    private func installController() {
        guard controller == nil, MusePictureInPicturePolicy.isEnabled else { return }
        contentController.sourceView = sourceView
        contentController.renderer = renderer
        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: contentController
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        self.controller = controller
    }

    func update(enabled: Bool, videoSize: CGSize?, subject: CGRect?) {
        guard renderer.pipCoordinator === self else { return }
        self.enabled = enabled
        if enabled { installController() } else { detachController() }
        sourceView.videoSize = videoSize
        sourceView.subject = subject
        contentController.videoView.videoSize = videoSize
        contentController.videoView.subject = subject
        if let videoSize, videoSize.width > 0 {
            // Muse's stream is portrait, but the face that matters is the avatar's square, and
            // the system builds the window's aspect from this size: declare a square, as Muse's
            // own app does, and let the subject framing fill it.
            contentController.preferredContentSize = CGSize(width: videoSize.width, height: videoSize.width)
        }
    }

    private func detachController() {
        guard let old = controller else { return }
        controller = nil
        old.canStartPictureInPictureAutomaticallyFromInline = false
        old.delegate = nil
        if old.isPictureInPictureActive || pictureInPictureStartInProgress {
            old.stopPictureInPicture()
        }
        // A full-screen source can still auto-start even with the inline flag off.
        old.contentSource = nil
        pictureInPictureStartInProgress = false
        renderer.pictureInPictureActive = false
        contentController.videoView.renderer = nil
        sourceView.renderer = renderer
    }

    func invalidate() {
        enabled = false
        detachController()
        contentController.sourceView = nil
        contentController.renderer = nil
        sourceView.renderer = nil
    }

    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard pictureInPictureController === controller, enabled else { return }
        pictureInPictureStartInProgress = true
        renderer.pictureInPictureActive = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard pictureInPictureController === controller else { return }
        pictureInPictureStartInProgress = false
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        guard pictureInPictureController === controller else { return }
        pictureInPictureStartInProgress = false
        renderer.pictureInPictureActive = false
        sourceView.renderer = renderer
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(pictureInPictureController === controller && enabled)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        guard pictureInPictureController === controller else { return }
        pictureInPictureStartInProgress = false
        renderer.pictureInPictureActive = false
        sourceView.renderer = renderer
    }

}

private struct VoiceRecordButton: View {
    @ObservedObject var model: MuseAppModel
    @State private var isHeld = false

    private var face: some View {
        Image(systemName: model.isRecordingVoice && model.voiceRecordMode == .tap ? "stop.fill" : "mic.fill")
            .font(.headline)
            .frame(width: 44, height: 44)
            .background(model.isRecordingVoice ? Color.red : MuseTheme.elevated)
            .clipShape(Circle())
            .opacity(model.canRecordVoiceNote || model.isRecordingVoice ? 1 : 0.4)
    }

    var body: some View {
        switch model.voiceRecordMode {
        case .tap:
            Button(action: model.toggleVoiceRecording) { face }
                .disabled(!model.canRecordVoiceNote && !model.isRecordingVoice)
                .accessibilityLabel(model.isRecordingVoice ? "Остановить и отправить" : "Записать голосовую заметку")
        case .hold:
            face
                .contentShape(Circle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !isHeld else { return }
                            isHeld = true
                            model.beginHeldVoiceRecording()
                        }
                        .onEnded { _ in
                            isHeld = false
                            model.endHeldVoiceRecording()
                        }
                )
                .onDisappear {
                    isHeld = false
                    model.endHeldVoiceRecording()
                }
                .accessibilityLabel("Удерживайте, чтобы записать голосовую заметку")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { model.toggleVoiceRecording() }
        }
    }
}

private enum MusePublicLinks {
    static let appStore = URL(string: "https://apps.apple.com/us/app/pal-again/id6830354776")!
}

/// In TestFlight builds the note about the official release lives among Muse's cards, dressed
/// as one of them, instead of a banner stretched over the chat.
private struct MuseTestFlightCard: View {
    @State private var hidden = false

    var body: some View {
        if !hidden {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "app.badge.checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(MuseTheme.accent)
                    Text(PalL10n.text("Бета-версия TestFlight"))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        withAnimation { hidden = true }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(PalL10n.text("Закрыть карточку"))
                }
                HStack(alignment: .top, spacing: 8) {
                    Text(PalL10n.text("После завершения тестирования перейдите на официальный релиз в App Store."))
                        .font(.footnote)
                        .foregroundColor(MuseTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Link(PalL10n.text("App Store"), destination: MusePublicLinks.appStore)
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(MuseTheme.blue.opacity(0.14))
                        .foregroundColor(MuseTheme.blue)
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(MuseTheme.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

private struct ThinkingBubble: View {
    let text: String?
    var since: Date? = nil

    var body: some View {
        HStack {
            HStack(spacing: 10) {
                ThinkingDots()
                VStack(alignment: .leading, spacing: 2) {
                    Text(text?.isEmpty == false ? text! : PalL10n.text("Думает…"))
                        .font(.subheadline)
                        .foregroundColor(MuseTheme.secondary)
                        .lineLimit(2)
                    if let since {
                        TimelineView(.periodic(from: since, by: 1)) { context in
                            Text("\(max(0, Int(context.date.timeIntervalSince(since))))s")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(MuseTheme.secondary.opacity(0.8))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(MuseTheme.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            Spacer(minLength: 45)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ThinkingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.08)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    let wave = sin((t * 3.4) - (Double(index) * 0.85))
                    let scale = 0.72 + 0.28 * ((wave + 1) / 2)
                    let opacity = 0.35 + 0.65 * ((wave + 1) / 2)
                    Circle()
                        .fill(MuseTheme.secondary)
                        .frame(width: 7, height: 7)
                        .scaleEffect(scale)
                        .opacity(opacity)
                }
            }
        }
    }
}

private struct ChatBubble: View {
    let text: String
    let isMuse: Bool
    var image: UIImage?
    var model: MuseAppModel? = nil

    private var sandbox: MuseSandboxMarkup {
        let widgetStripped = isMuse
            ? MuseWidgetMarkup.parse(text.trimmingCharacters(in: .whitespacesAndNewlines)).text
            : text
        return isMuse ? MuseSandboxMarkup.parse(widgetStripped) : MuseSandboxMarkup(text: widgetStripped, attachments: [])
    }

    var body: some View {
        let parsed = sandbox
        Group {
            if !parsed.text.isEmpty || image != nil || !parsed.attachments.isEmpty {
                HStack {
                    if !isMuse { Spacer(minLength: 45) }
                    VStack(alignment: .leading, spacing: 10) {
                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 260, maxHeight: 300)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        if !parsed.text.isEmpty {
                            Group {
                                if isMuse {
                                    Text(MuseChatMarkdown.attributed(parsed.text))
                                } else {
                                    Text(parsed.text)
                                }
                            }
                            .font(.body)
                            .textSelection(.enabled)
                        }
                        if let model, !parsed.attachments.isEmpty {
                            ForEach(parsed.attachments) { attachment in
                                MuseChatAttachmentView(attachment: attachment, model: model, store: model.chatAttachments)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(isMuse ? MuseTheme.elevated : MuseTheme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    if isMuse { Spacer(minLength: 45) }
                }
            }
        }
    }
}

private struct MuseChatAttachmentView: View {
    let attachment: MuseSandboxAttachment
    let model: MuseAppModel
    @ObservedObject var store: MuseChatAttachmentStore

    var body: some View {
        let state = store.states[attachment.vmPath]
        Group {
            if attachment.isImage {
                switch state {
                case .ready(let url, let loadedImage):
                    if let loadedImage {
                        Button {
                            store.activePreview = MuseDocumentPreview(url: url)
                        } label: {
                            Image(uiImage: loadedImage)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 280, maxHeight: 320)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    } else {
                        fileButton(state: state)
                    }
                case .loading:
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.85)
                        Text(attachment.displayName)
                            .font(.caption)
                            .foregroundColor(MuseTheme.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                default:
                    fileButton(state: state)
                }
            } else {
                fileButton(state: state)
            }
        }
        .onAppear {
            if attachment.isImage, store.states[attachment.vmPath] == nil {
                model.loadChatAttachment(attachment, openWhenReady: false)
            }
        }
    }

    @ViewBuilder
    private func fileButton(state: MuseChatAttachmentStore.EntryState?) -> some View {
        Button {
            model.loadChatAttachment(attachment, openWhenReady: true)
        } label: {
            HStack(spacing: 10) {
                if case .loading = state {
                    ProgressView().scaleEffect(0.85).frame(width: 22, height: 22)
                } else {
                    Image(systemName: iconName(for: state))
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(iconColor(for: state))
                        .frame(width: 22, height: 22)
                }
                Text(attachment.displayName)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text(actionLabel(for: state))
                    .font(.caption.weight(.bold))
                    .foregroundColor(MuseTheme.accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(MuseTheme.background.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func iconName(for state: MuseChatAttachmentStore.EntryState?) -> String {
        if case .failed = state { return "exclamationmark.arrow.triangle.2.circlepath" }
        return attachment.isImage ? "photo" : "doc.fill"
    }

    private func iconColor(for state: MuseChatAttachmentStore.EntryState?) -> Color {
        if case .failed = state { return .orange }
        return MuseTheme.accent
    }

    private func actionLabel(for state: MuseChatAttachmentStore.EntryState?) -> String {
        switch state {
        case .ready: return "↗"
        case .loading: return "…"
        case .failed: return PalL10n.text("Повторить")
        case nil: return PalL10n.text("Получить из Muse")
        }
    }
}

/// The studio's mark, the same in every Cognitive Labs app: the mark is twice the type size.
private struct CognitiveLabsLockup: View {
    private let size: CGFloat = 15

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: "COGNITIVE").kerning(0.5)
            Image("cognitiveMark")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size * 2, height: size * 2)
            Text(verbatim: "LABS").kerning(0.5)
        }
        .font(.custom("HelveticaNeue-Medium", size: size))
        .foregroundColor(.primary)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: "Cognitive Labs"))
    }
}

private struct MuseSettingsView: View {
    @ObservedObject var model: MuseAppModel
    @ObservedObject var diagnostics: MuseDiagnostics
    @ObservedObject var irodoriVoice = KohakuIrodoriVoice.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showForgetConfirmation = false
    @State private var showResetConfirmation = false
    @State private var showClearHistoryConfirmation = false
    @State private var showClearVoiceOutboxConfirmation = false
    @State private var showAbout = false
    @State private var showHelp = false
    @State private var showReport = false
    @State private var showShortcuts = false
    @State private var showLocalDevices = false

    private var reportText: String {
        MuseProblemReport.text(
            appVersion: MuseAppVersion.display,
            system: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            model: MuseHapticRoute.machineIdentifier,
            connection: model.runtimeState.shortTitle,
            log: model.diagnostics
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                CognitiveLabsLockup()
                    .frame(maxWidth: .infinity)
                StepIntro(
                    eyebrow: "Устройство",
                    title: "Настройки",
                    text: "Всё важное собрано здесь. Технические подробности спрятаны внизу."
                )

                VStack(alignment: .leading, spacing: 10) {
                    SettingsSectionLabel(title: PalL10n.text("settings.interface.section"))
                    Picker(PalL10n.text("settings.interface.title"), selection: $model.minimalMode) {
                        Text(PalL10n.text("settings.interface.classic")).tag(false)
                        Text(PalL10n.text("settings.interface.modern")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.voiceCall.phase.isActive)
                    Text(PalL10n.text("settings.interface.hint"))
                        .font(.caption)
                        .foregroundColor(MuseTheme.secondary)
                    HStack(spacing: 12) {
                        Text(PalL10n.text("settings.appearance.title"))
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 12)
                        Menu {
                            Picker(PalL10n.text("settings.appearance.title"), selection: $model.appearanceMode) {
                                ForEach(MuseAppearanceMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(model.appearanceMode.title)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2.weight(.bold))
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(MuseTheme.accent)
                        }
                    }
                    Text(PalL10n.text("settings.appearance.hint"))
                        .font(.caption)
                        .foregroundColor(MuseTheme.secondary)
                }
                .museCard()

                VStack(spacing: 15) {
                    SettingsLine(
                        icon: model.hasStoredPairing ? "checkmark.seal.fill" : "exclamationmark.circle.fill",
                        title: "Пара Muse",
                        value: model.hasStoredPairing ? PalL10n.text("Сохранена на устройстве") : PalL10n.text("Не создана"),
                        tint: model.hasStoredPairing ? MuseTheme.mint : .orange
                    )
                    SettingsLine(
                        icon: "network",
                        title: "Muse VM",
                        value: model.runtimeState.shortTitle,
                        tint: model.runtimeState == .registered ? MuseTheme.mint : .yellow
                    )
                    SettingsLine(icon: "iphone", title: "Имя устройства", value: model.deviceName, tint: MuseTheme.blue)
                    SettingsLine(
                        icon: "wifi",
                        title: "Сеть",
                        value: model.networkName.isEmpty ? PalL10n.text("Не определена") : model.networkName,
                        tint: model.networkName.isEmpty ? .orange : MuseTheme.blue
                    )
                    if let account = model.pairedAccount {
                        SettingsLine(icon: "person.crop.circle", title: "Аккаунт", value: account, tint: MuseTheme.accent)
                    }
                }
                .museCard()

                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionLabel(title: "MUSE НА ЭТОМ УСТРОЙСТВЕ")
                        .padding(.bottom, 2)
                    CapabilitySettingsRow(
                        icon: "message.fill",
                        title: "Чат и ответы",
                        detail: model.runtimeState == .registered ? PalL10n.text("Подключены и готовы") : model.runtimeState.shortTitle,
                        tint: model.runtimeState == .registered ? MuseTheme.mint : .orange
                    )
                    Divider().overlay(MuseTheme.stroke)
                    Button(action: model.requestAvatar) {
                        CapabilitySettingsRow(
                            icon: "person.crop.circle.fill",
                            title: "Имя и аватар Muse",
                            detail: avatarDetail,
                            tint: model.agentAvatar == nil ? MuseTheme.blue : MuseTheme.mint
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canSendToMuse)
                    if model.agentAvatar != nil {
                        Button("Убрать аватар", action: model.clearAvatar)
                            .font(.subheadline)
                            .padding(.bottom, 8)
                    }
                    Divider().overlay(MuseTheme.stroke)
                    CapabilitySettingsRow(
                        icon: "battery.75",
                        title: "Это устройство",
                        detail: model.batterySummary,
                        tint: MuseTheme.mint
                    )
                    Divider().overlay(MuseTheme.stroke)
                    CapabilitySettingsRow(
                        icon: "speaker.wave.2.fill",
                        title: "Экран и звук",
                        detail: PalL10n.text("Подписи, речь, яркость и вибрация"),
                        tint: MuseTheme.blue
                    )
                    Divider().overlay(MuseTheme.stroke)
                    CapabilitySettingsRow(
                        icon: "camera.metering.center.weighted",
                        title: "Камера и датчики",
                        detail: sensorAccessSummary,
                        tint: sensorAccessCount == 3 ? MuseTheme.mint : .orange
                    )
                    Divider().overlay(MuseTheme.stroke)
                    DisclosureGroup(isExpanded: $showShortcuts) {
                        VStack(alignment: .leading, spacing: 8) {
                            if model.approvedShortcuts.isEmpty {
                                Text(PalL10n.text("Постоянных разрешений пока нет."))
                                    .font(.caption)
                                    .foregroundColor(MuseTheme.secondary)
                            }
                            ForEach(model.approvedShortcuts, id: \.self) { name in
                                GrantRow(icon: "square.stack.3d.up.fill", title: name) {
                                    model.revokeShortcut(name)
                                }
                            }
                        }
                        .padding(.leading, 38)
                        .padding(.bottom, 10)
                    } label: {
                        CapabilitySettingsRow(
                            icon: "square.stack.3d.up.fill",
                            title: "Быстрые команды",
                            detail: model.approvedShortcuts.isEmpty
                                ? PalL10n.text("Спросят подтверждение перед запуском")
                                : PalL10n.format("settings.approved_count_format", model.approvedShortcuts.count),
                            tint: MuseTheme.blue
                        )
                    }
                    .tint(MuseTheme.accent)
                    Divider().overlay(MuseTheme.stroke)
                    DisclosureGroup(isExpanded: $showLocalDevices) {
                        VStack(alignment: .leading, spacing: 8) {
                            if model.approvedDevices.isEmpty {
                                Text(PalL10n.text("Постоянных разрешений пока нет."))
                                    .font(.caption)
                                    .foregroundColor(MuseTheme.secondary)
                            }
                            ForEach(model.approvedDevices) { device in
                                GrantRow(icon: "network", title: device.id) { model.revokeDevice(device) }
                            }
                        }
                        .padding(.leading, 38)
                        .padding(.bottom, 10)
                    } label: {
                        CapabilitySettingsRow(
                            icon: "network",
                            title: "Устройства в локальной сети",
                            detail: localNetworkSummary,
                            tint: (model.permissionStates[.localNetwork] ?? .notDetermined) == .granted ? MuseTheme.mint : .orange
                        )
                    }
                    .tint(MuseTheme.accent)
                }
                .museCard()

                VStack(alignment: .leading, spacing: 13) {
                    SettingsSectionLabel(title: "РАЗРЕШЕНИЯ")
                    ForEach(AppPermission.allCases, id: \.self) { permission in
                        PermissionRow(
                            permission: permission,
                            state: model.permissionStates[permission] ?? .notDetermined,
                            action: { model.request(permission) }
                        )
                        if permission != AppPermission.allCases.last {
                            Divider().overlay(MuseTheme.stroke)
                        }
                    }
                    Text(PalL10n.text("Если вы разрешили доступ уже после первого запуска, полностью закройте Pal Again и откройте его снова. Иначе iOS может не применить новое разрешение к приложению."))
                        .font(.footnote)
                        .foregroundColor(MuseTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if MuseHomeKit.enabled {
                        Divider().overlay(MuseTheme.stroke)
                        HomeKitPermissionRow(service: model.environment.homeKit) { model.openSystemSettings() }
                    }
                    if MuseHealthKit.enabled {
                        Divider().overlay(MuseTheme.stroke)
                        HealthKitPermissionRow(service: model.environment.healthKit) { model.openSystemSettings() }
                    }
                    Button("Открыть системные настройки") {
                        model.openSystemSettings()
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.top, 4)
                }
                .museCard()

                VStack(alignment: .leading, spacing: 14) {
                    SettingsSectionLabel(title: "ПОВЕДЕНИЕ И СИНХРОНИЗАЦИЯ")
                    if horizontalSizeClass == .regular {
                        HStack(alignment: .top, spacing: 20) {
                            SettingsSliderRow(
                                title: "Яркость экрана",
                                detail: "Muse тоже может её менять, здесь видно текущее значение",
                                value: Binding(get: { model.screenBrightness }, set: model.setScreenBrightness),
                                range: 0...1
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                            SettingsSliderRow(
                                title: "Громкость речи",
                                detail: "Для того, что Muse произносит вслух. Кнопки громкости устройства тоже действуют",
                                value: Binding(get: { model.speechVolume }, set: model.setSpeechVolume),
                                range: 0...100
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        SettingsSliderRow(
                            title: "Яркость экрана",
                            detail: "Muse тоже может её менять, здесь видно текущее значение",
                            value: Binding(get: { model.screenBrightness }, set: model.setScreenBrightness),
                            range: 0...1
                        )
                        Divider().overlay(MuseTheme.stroke)
                        SettingsSliderRow(
                            title: "Громкость речи",
                            detail: "Для того, что Muse произносит вслух. Кнопки громкости устройства тоже действуют",
                            value: Binding(get: { model.speechVolume }, set: model.setSpeechVolume),
                            range: 0...100
                        )
                    }
                    Divider().overlay(MuseTheme.stroke)
                    SettingsToggleRow(
                        title: "Сообщать Muse об окончании таймера",
                        detail: PalL10n.text("Когда таймер на карточке заканчивается, гаджет подаёт звуковой сигнал и отправляет Muse сообщение в чат, чтобы ассистент отреагировал"),
                        isOn: $model.notifyMuseOnTimerEnd
                    )
                    Divider().overlay(MuseTheme.stroke)
                    SettingsToggleRow(
                        title: "История чата по Wi-Fi",
                        detail: model.peerSyncStatus,
                        isOn: $model.isPeerSyncEnabled
                    )
                    Divider().overlay(MuseTheme.stroke)
                    SettingsToggleRow(
                        title: "История чата в iCloud",
                        detail: model.cloudSyncStatus,
                        isOn: $model.isCloudSyncEnabled
                    )
                    Divider().overlay(MuseTheme.stroke)
                    SettingsToggleRow(
                        title: "Не гасить экран",
                        detail: PalL10n.text("Камера, микрофон и датчики отвечают Muse, только пока приложение на экране."),
                        isOn: $model.keepScreenAwake
                    )
                }
                .museCard()

                VStack(alignment: .leading, spacing: 14) {
                    SettingsSectionLabel(title: "ГОЛОСОВЫЕ ЗАМЕТКИ")
                    SettingsChoiceRow(
                        title: "Запись голоса",
                        detail: PalL10n.text(model.voiceRecordMode == .hold
                            ? "Удерживайте кнопку микрофона и говорите. Отпустите, чтобы отправить."
                            : "Нажмите на микрофон, чтобы начать запись. Нажмите ещё раз, чтобы отправить."),
                        selection: $model.voiceRecordMode,
                        isDisabled: model.isRecordingVoice
                    )
                    Divider().overlay(MuseTheme.stroke)
                    SettingsToggleRow(
                        title: "Короткие ответы на голос",
                        detail: PalL10n.text("Muse отвечает на голосовые заметки коротко и простыми фразами, как на гаджетах с микрофоном. Выключите, чтобы получать полные ответы, как раньше"),
                        isOn: $model.shortVoiceReplies
                    )
                    Divider().overlay(MuseTheme.stroke)
                    SettingsToggleRow(
                        title: "Подтверждать отправку",
                        detail: PalL10n.text("Записанная заметка уйдёт только после кнопки «Отправить». Её можно и удалить"),
                        isOn: $model.confirmsVoiceNotes
                    )
                    Divider().overlay(MuseTheme.stroke)
                    SettingsToggleRow(
                        title: "Очередь голосовых заметок офлайн (бета)",
                        detail: model.voiceOutboxStatus + ". " + PalL10n.text("Сохраняет записи в зашифрованном виде на устройстве и отправляет при восстановлении соединения. Неопределённые отправки автоматически не повторяются."),
                        isOn: $model.offlineVoiceQueueEnabled
                    )
                    if model.voiceOutboxPendingCount + model.voiceOutboxSendingCount + model.voiceOutboxUncertainCount > 0 {
                        SettingsSubgroup {
                            Button("Удалить сохранённые голосовые заметки", role: .destructive) {
                                showClearVoiceOutboxConfirmation = true
                            }
                            .font(.subheadline.weight(.semibold))
                        }
                    }
                }
                .museCard()

                VStack(alignment: .leading, spacing: 14) {
                    SettingsSectionLabel(title: "こはくの声（irodori）")
                    SettingsToggleRow(
                        title: "チャット画面で返信を読み上げる",
                        detail: "デフォルトはオフ。こはく電話では常に声が出ます。オンにするとチャット画面でも自宅のirodoriサーバーで読み上げます。",
                        isOn: $model.irodoriVoiceEnabled
                    )
                    Group {
                        Divider().overlay(MuseTheme.stroke)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("irodoriサーバーのURL")
                                .font(.subheadline.weight(.semibold))
                            TextField(KohakuIrodoriVoice.defaultEndpoint, text: $model.irodoriEndpoint)
                                .font(.subheadline.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .keyboardType(.URL)
                            Text("例: \(KohakuIrodoriVoice.defaultEndpoint)（自宅LAN / WireGuard経由）")
                                .font(.caption)
                                .foregroundColor(MuseTheme.secondary)
                            Button {
                                irodoriVoice.speakTest()
                            } label: {
                                HStack(spacing: 6) {
                                    if irodoriVoice.isTestRunning {
                                        ProgressView()
                                    }
                                    Text(irodoriVoice.isTestRunning
                                        ? "テスト再生中…" : "テスト再生")
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .disabled(irodoriVoice.isTestRunning)
                            Button {
                                model.openKohakuPhone()
                            } label: {
                                Label("こはく電話を開く（irodori）", systemImage: "phone.circle.fill")
                            }
                            .font(.subheadline.weight(.semibold))
                            if !irodoriVoice.lastStatus.isEmpty {
                                Text(irodoriVoice.lastStatus)
                                    .font(.caption)
                                    .foregroundColor(MuseTheme.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .museCard()

                VStack(alignment: .leading, spacing: 14) {
                    SettingsSectionLabel(title: "ЖИВЫЕ ЗВОНКИ")
                    SettingsToggleRow(
                        title: "Живые голосовые звонки с Muse (бета)",
                        detail: PalL10n.text("Аудиозвонок с Muse без видео. Независимо от видеозвонков: если выключить, видеозвонки с аватаром продолжат работать, если включены ниже"),
                        isOn: $model.liveVoiceCalls
                    )
                    Divider().overlay(MuseTheme.stroke)
                    SettingsToggleRow(
                        title: "Видеозвонки с аватаром Muse (бета)",
                        detail: PalL10n.text("Видеозвонок через медиасервер Meta (~1 Мбит/с): Muse показывает своё лицо и говорит губами в такт. Работает независимо от голосовых звонков"),
                        isOn: $model.videoCallsWithAvatar
                    )
                    if model.anyLiveCallEnabled {
                        SettingsSubgroup {
                            SettingsToggleRow(
                                title: "Автоматический запуск по фразе Hey Muse",
                                detail: model.heyMuseStatus + ". " + PalL10n.text("Слушает только на главном экране. Индикатор под аватаром показывает реальную активность и выключает режим; аудио до обнаружения фразы не отправляется."),
                                isOn: $model.heyMuseEnabled
                            )
                            Divider().overlay(MuseTheme.stroke)
                            SettingsToggleRow(
                                title: "Muse здоровается первым",
                                detail: PalL10n.text("В начале разговора Muse сам здоровается, и слышно, что связь установлена. Работает и с видео, и без него"),
                                isOn: $model.museGreetsFirst
                            )
                            Divider().overlay(MuseTheme.stroke)
                            SettingsToggleRow(
                                title: "Полный дуплекс — перебивать голосом (бета)",
                                detail: PalL10n.text("Микрофон остаётся открытым, пока Muse говорит: можно перебивать голосом без кнопки. Лучше всего работает в наушниках; на динамике включает системное эхоподавление"),
                                isOn: $model.fullDuplexCalls
                            )
                            Divider().overlay(MuseTheme.stroke)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(PalL10n.text("Тайм-аут тишины в звонке"))
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Picker(PalL10n.text("Тайм-аут тишины в звонке"), selection: $model.callIdleTimeout) {
                                        ForEach(MuseCallIdleTimeout.allCases) { option in
                                            Text(option.localizedTitle).tag(option)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .tint(MuseTheme.accent)
                                }
                                Text(PalL10n.text("Через сколько времени тишины звонок завершится автоматически"))
                                    .font(.caption)
                                    .foregroundColor(MuseTheme.secondary)
                            }
                        }
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: model.anyLiveCallEnabled)
                .museCard()

                Button { showHelp = true } label: {
                    SettingsNavigationRow(
                        icon: "questionmark.circle.fill",
                        title: "Помощь и руководство",
                        detail: "Подключение, чаты, сообщения, голос и разрешения"
                    )
                }
                .buttonStyle(.plain)
                .museCard()

                Button { showAbout = true } label: {
                    SettingsNavigationRow(
                        icon: "info.circle.fill",
                        title: "О приложении",
                        detail: "Репозиторий, тестирование, участие, конфиденциальность и лицензии"
                    )
                }
                .buttonStyle(.plain)
                .museCard()

                DisclosureGroup("Диагностика") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.diagnostics.isEmpty ? PalL10n.text("Новых событий нет") : model.diagnostics.joined(separator: "\n"))
                            .font(.caption2.monospaced())
                            .foregroundColor(MuseTheme.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.top, 12)
                }
                .museCard()

                VStack(alignment: .leading, spacing: 12) {
                    SettingsSectionLabel(title: "ИСПОЛЬЗОВАНИЕ И СБОИ")
                    SettingsToggleRow(
                        title: "Отправлять статистику тестирования",
                        detail: PalL10n.text("Анонимные этапы работы, используемые функции, результаты и ошибки, модель устройства, версия iOS и приложения, а также отчёты MetricKit. Без текста чата, токенов, файлов, фото и аудио."),
                        isOn: Binding(
                            get: { diagnostics.sharingEnabled },
                            set: diagnostics.setSharingEnabled
                        )
                    )
                    if diagnostics.pendingReportCount > 0 {
                        Text(PalL10n.format("diagnostics.pending_format", diagnostics.pendingReportCount))
                            .font(.caption)
                            .foregroundColor(MuseTheme.secondary)
                    }
                    if let status = diagnostics.lastUploadStatus {
                        Text(PalL10n.format(
                            "diagnostics.last_status_format",
                            status == "sent" ? PalL10n.text("Отправлено")
                                : (status == "offline" ? PalL10n.text("Нет сети") : status)
                        ))
                            .font(.caption)
                            .foregroundColor(MuseTheme.secondary)
                    }
                    Button("Отправить статистику сейчас") { diagnostics.sendCurrentSnapshot() }
                        .buttonStyle(MuseSecondaryButtonStyle())
                        .disabled(!diagnostics.sharingEnabled)
                }
                .museCard()

                VStack(alignment: .leading, spacing: 6) {
                    Button("Отправить отчёт") { showReport = true }
                        .buttonStyle(MuseSecondaryButtonStyle())
                    Text(PalL10n.format("report.email_hint_format", MuseProblemReport.address))
                        .font(.caption)
                        .foregroundColor(MuseTheme.secondary)
                }
                .sheet(isPresented: $showReport) { MuseReportSheet(body_: reportText) }

                Button("Очистить историю чата", role: .destructive) { showClearHistoryConfirmation = true }
                    .buttonStyle(MuseSecondaryButtonStyle(destructive: true))
                    .disabled(model.chatItems.isEmpty)

                Button("Повторить пошаговую настройку") { model.restartGuide() }
                    .buttonStyle(MuseSecondaryButtonStyle())

                Button("Заменить SDK Token") { model.beginTokenReplacement() }
                    .buttonStyle(MuseSecondaryButtonStyle())

                Button("Удалить пару с Muse", role: .destructive) { showForgetConfirmation = true }
                    .buttonStyle(MuseSecondaryButtonStyle(destructive: true))
                    .disabled(!model.hasStoredPairing)

                Button("Сбросить приложение", role: .destructive) { showResetConfirmation = true }
                    .buttonStyle(MuseSecondaryButtonStyle(destructive: true))
            }
            .padding(20)
        }
        .background(MuseTheme.background.ignoresSafeArea())
        .navigationBarHidden(true)
        .onAppear { model.refreshPermissions() }
        .sheet(isPresented: $showAbout) {
            PalAboutView()
        }
        .sheet(isPresented: $showHelp) {
            PalHelpView()
        }
        // An alert rather than a confirmation dialog: on iPad the dialog becomes a popover
        // anchored to this whole screen and may never appear.
        .alert(
            "Очистить историю чата?",
            isPresented: $showClearHistoryConfirmation
        ) {
            Button("Очистить", role: .destructive) { model.clearChatHistory() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(PalL10n.key(model.isCloudSyncEnabled || model.isPeerSyncEnabled
                 ? "Сообщения удалятся с этого устройства и с других ваших гаджетов, с которыми включена синхронизация. Переписка в самом Muse останется."
                 : "Сообщения и фото удалятся с этого устройства. Переписка в самом Muse останется."))
        }
        .alert(
            "Удалить очередь голосовых заметок?",
            isPresented: $showClearVoiceOutboxConfirmation
        ) {
            Button("Удалить", role: .destructive) { model.clearVoiceOutbox() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Удалятся ожидающие заметки и записи с неопределённым результатом отправки.")
        }
        // An alert rather than a confirmation dialog: on iPad the dialog becomes a popover
        // anchored to this whole screen and may never appear.
        .alert(
            "Удалить сохранённую пару?",
            isPresented: $showForgetConfirmation
        ) {
            Button("Удалить пару", role: .destructive) { model.forgetPairing() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("После этого удалите это устройство и в приложении Muse: Settings → Devices. Иначе создать пару заново не получится. SDK Token останется в Связке ключей.")
        }
        .alert(
            "Сбросить приложение?",
            isPresented: $showResetConfirmation
        ) {
            Button("Сбросить", role: .destructive) { model.resetApp() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("С этого устройства удалятся SDK Token, пара с Muse, чат, аватар, файлы, выданные Muse доступы и все настройки. Приложение откроется как после первой установки. Разрешения iOS приложение снять не может: их меняют в Настройках iOS. После сброса удалите это устройство и в приложении Muse: Settings → Devices.")
        }
    }

    private var sensorAccessCount: Int {
        [AppPermission.camera, .location, .motion].filter {
            (model.permissionStates[$0] ?? .notDetermined) == .granted
        }.count
    }

    private var avatarDetail: String {
        if model.avatarsPreparing > 0 { return PalL10n.format("avatar.preparing_format", model.avatarsPreparing) }
        if model.avatarRequested { return PalL10n.text("Запрос отправлен, ответ придёт в чат") }
        return PalL10n.text(model.agentAvatar == nil ? "Нажмите, и Muse поставит имя и аватар" : "Нажмите, чтобы обновить")
    }

    private var sensorAccessSummary: String {
        PalL10n.format("settings.sensor_access_format", sensorAccessCount)
    }

    private var localNetworkSummary: String {
        guard (model.permissionStates[.localNetwork] ?? .notDetermined) == .granted else {
            return PalL10n.text("Нет доступа к локальной сети")
        }
        return model.approvedDevices.isEmpty
            ? PalL10n.text("Доступ есть, новые устройства потребуют подтверждения")
            : PalL10n.format("settings.approved_count_format", model.approvedDevices.count)
    }
}

private struct PalHelpView: View {
    @Environment(\.dismiss) private var dismiss
    private let supportURL = URL(string: "mailto:support@exrector.com")!

    private let topics: [(icon: String, title: String, text: String)] = [
        (
            "link.badge.plus",
            "Подключение к Muse",
            "При первом запуске сохраните свой SDK Token, выдайте запрошенные разрешения и добавьте найденный гаджет в приложении Muse. После этого Pal Again подключается автоматически."
        ),
        (
            "rectangle.on.rectangle.angled",
            "help.interface_modes.title",
            "help.interface_modes.body"
        ),
        (
            "bubble.left.and.bubble.right.fill",
            "Основной и дополнительные чаты",
            "«Новый чат» создаёт отдельный чат после первого сообщения. «Подключить чат» принимает ссылку или ID уже существующего чата Muse. «Обновить чаты» перечитывает доступную гаджету историю. Названия подключённых чатов хранятся на этом устройстве, потому что Muse не передаёт гаджету их аккаунтные названия."
        ),
        (
            "plus.circle.fill",
            "Сообщения, фото и вложения",
            "Пишите в нижнем поле. Через плюс можно сделать или выбрать фотографию и отправить документ. Фотографии, снимки с камеры и документы (PDF, файлы, медиа), которые присылает Muse, отображаются прямо в чате с предпросмотром и сохранением."
        ),
        (
            "house.fill",
            "Apple Home и системные разрешения",
            "Каждое разрешение проверяется у iOS. Локальная сеть считается доступной только после реальной Bonjour-проверки. Apple Home подключается отдельно в Настройках и требует iOS 16.2 / iPadOS 16.2 или новее (Apple прекратила поддержку старой архитектуры HomeKit на iOS 15 и старых моделях вроде iPhone 6s)."
        ),
        (
            "mic.fill",
            "Голосовые заметки",
            "В настройках можно выбрать запись нажатием или удержанием. Если включено подтверждение, после записи на месте микрофона появляется круглая кнопка отправки."
        ),
        (
            "waveform.circle.fill",
            "Автоматический запуск по фразе Hey Muse",
            "Слушает только на главном экране. Индикатор под аватаром показывает реальную активность и выключает режим; во время звонка эта же кнопка синхронно включает и выключает микрофон звонка."
        ),
        (
            "video.fill",
            "Живые голосовые и видеозвонки с Muse",
            "Голосовые звонки и видеозвонки с аватаром Muse включаются в Настройках независимо друг от друга. Звонок работает через CallKit и real-time аудио 48 кГц, поэтому не обрывается при запуске Быстрых команд Siri. В режиме «Полный дуплекс» Muse можно перебивать голосом. На iPhone экран звонка можно смахнуть свайпом вниз, чтобы посмотреть чат, и вернуться по зелёной плашке сверху."
        ),
        (
            "arrow.counterclockwise",
            "Сброс и новая пара",
            "«Удалить пару с Muse» убирает только пару, «Сбросить приложение» возвращает гаджет к первому запуску. После любого из них удалите это устройство в приложении Muse (Settings → Devices), иначе создать пару заново не получится. Случайно открытую пошаговую настройку закрывает кнопка «Вернуться»."
        ),
        (
            "hand.raised.fill",
            "Разрешения и команды",
            "Камера, микрофон, геопозиция, Bluetooth и локальная сеть используются только для соответствующих функций. Быстрые команды Siri и новые устройства локальной сети требуют вашего подтверждения (на iPhone запрос появляется прямо поверх экрана звонка)."
        ),
        (
            "wrench.and.screwdriver.fill",
            "Если что-то не работает",
            "Сначала проверьте зелёный статус подключения. Затем откройте системные настройки разрешений или нажмите «Обновить чаты». Технический отчёт можно подготовить внизу настроек (сообщения и токены в него не входят), а для быстрой связи напишите на support@exrector.com."
        )
    ]

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    StepIntro(
                        eyebrow: "PAL AGAIN",
                        title: "Помощь и руководство",
                        text: "Короткие ответы о функциях, которые не обязаны быть очевидными с первого запуска."
                    )
                    ForEach(Array(topics.enumerated()), id: \.offset) { _, topic in
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: topic.icon)
                                .font(.title3)
                                .foregroundColor(MuseTheme.accent)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(PalL10n.key(topic.title)).font(.headline)
                                Text(PalL10n.key(topic.text))
                                    .font(.subheadline)
                                    .foregroundColor(MuseTheme.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .museCard()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        SettingsSectionLabel(title: "ПОДДЕРЖКА")
                        Text(PalL10n.text("Нашли ошибку или нужна помощь с настройкой? Напишите разработчику напрямую:"))
                            .font(.subheadline)
                            .foregroundColor(MuseTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        AboutExternalRow(icon: "envelope.fill", title: "support@exrector.com", url: supportURL)
                    }
                    .museCard()
                }
                .padding(20)
            }
            .background(MuseTheme.background.ignoresSafeArea())
            .navigationTitle(PalL10n.text("Помощь"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(PalL10n.text("Готово")) { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct SettingsChoiceRow: View {
    let title: String
    let detail: String
    @Binding var selection: MuseVoiceRecordMode
    let isDisabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text(PalL10n.key(title))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 12)
                Menu {
                    Picker("Запись голоса", selection: $selection) {
                        ForEach(MuseVoiceRecordMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(selection.title)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.bold))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(MuseTheme.accent)
                }
                .disabled(isDisabled)
            }
            Text(detail)
                .font(.caption)
                .foregroundColor(MuseTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SettingsNavigationRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(MuseTheme.accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(PalL10n.key(title))
                    .font(.subheadline.weight(.semibold))
                Text(PalL10n.key(detail))
                    .font(.caption)
                    .foregroundColor(MuseTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundColor(MuseTheme.secondary)
        }
        .contentShape(Rectangle())
    }
}

private struct PalAboutView: View {
    @Environment(\.dismiss) private var dismiss

    private let repositoryURL = URL(string: "https://github.com/exrector/muse-gadget-ios")!
    private let userGuideURL = URL(string: "https://github.com/exrector/muse-gadget-ios/blob/main/Docs/USER-GUIDE.md")!
    private let macReleasesURL = URL(string: "https://github.com/exrector/muse-gadget-ios/releases/latest")!
    private let testingURL = URL(string: "https://github.com/exrector/muse-gadget-ios/blob/main/Docs/TESTING.md")!
    private let contributingURL = URL(string: "https://github.com/exrector/muse-gadget-ios/blob/main/CONTRIBUTING.md")!
    private let privacyURL = URL(string: "https://github.com/exrector/muse-gadget-ios/blob/main/PRIVACY.md")!
    private let supportURL = URL(string: "mailto:support@exrector.com")!

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(spacing: 10) {
                        PalAppIconMark(size: 70)
                        Text("Pal Again")
                            .font(.title2.bold())
                        Text("Make Old Devices Smart Again.")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(MuseTheme.secondary)
                        Text(appVersion)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(MuseTheme.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .museCard()

                    VStack(alignment: .leading, spacing: 12) {
                        SettingsSectionLabel(title: "ПРОЕКТ")
                        AboutExternalRow(icon: "book.fill", title: "about.user_guide", url: userGuideURL)
                        Divider().overlay(MuseTheme.stroke)
                        AboutExternalRow(icon: "desktopcomputer", title: "about.macos_edition", url: macReleasesURL)
                        Divider().overlay(MuseTheme.stroke)
                        AboutExternalRow(icon: "chevron.left.forwardslash.chevron.right", title: "Исходный код", url: repositoryURL)
                        Divider().overlay(MuseTheme.stroke)
                        AboutExternalRow(icon: "testtube.2", title: "Присоединиться к тестированию", url: testingURL)
                        Divider().overlay(MuseTheme.stroke)
                        AboutExternalRow(icon: "person.2.fill", title: "Помочь проекту", url: contributingURL)
                        Divider().overlay(MuseTheme.stroke)
                        AboutExternalRow(icon: "envelope.fill", title: "Поддержка: support@exrector.com", url: supportURL)
                    }
                    .museCard()

                    VStack(alignment: .leading, spacing: 10) {
                        SettingsSectionLabel(title: "КОНФИДЕНЦИАЛЬНОСТЬ")
                        Text("SDK Token и данные пары хранятся в системной Связке ключей. Сообщения, фото, голос и запрошенные данные устройства передаются Muse только для выбранных вами функций. В Pal Again нет рекламы и межсервисного отслеживания; анонимная статистика тестирования и отчёты о сбоях отправляются только с вашего согласия.")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                        AboutExternalRow(icon: "hand.raised.fill", title: "Политика конфиденциальности", url: privacyURL)
                    }
                    .museCard()

                    VStack(alignment: .leading, spacing: 12) {
                        SettingsSectionLabel(title: "ЛИЦЕНЗИИ И ПРАВОВЫЕ СВЕДЕНИЯ")
                        Text("Pal Again — независимый проект сообщества с открытым исходным кодом. Muse и связанные товарные знаки принадлежат их правообладателям.")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Каждый пользователь вводит собственный SDK Token. Pal Again не содержит общего токена и не продаёт доступ к Muse.")
                            .font(.caption)
                            .foregroundColor(MuseTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Pal Again стоит $1. Эта сумма оплачивает готовую сборку, подпись и доставку через App Store и помогает поддерживать независимую разработку, тестирование на старых устройствах и Apple Developer Program стоимостью около $100 в год. Доступ к Muse не продаётся: каждый пользователь использует собственный SDK Token.")
                            .font(.caption)
                            .foregroundColor(MuseTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Divider().overlay(MuseTheme.stroke)
                        NavigationLink {
                            BundledLegalDocumentView(title: "Apache License 2.0", resourceName: "LICENSE")
                        } label: {
                            AboutNavigationRow(title: "Apache License 2.0")
                        }
                        Divider().overlay(MuseTheme.stroke)
                        NavigationLink {
                            BundledLegalDocumentView(title: "NOTICE", resourceName: "NOTICE")
                        } label: {
                            AboutNavigationRow(title: "NOTICE")
                        }
                    }
                    .museCard()
                }
                .padding(20)
            }
            .background(MuseTheme.background.ignoresSafeArea())
            .navigationTitle("О приложении")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return PalL10n.format(MuseAppVersion.isTestFlight ? "about.version_beta_format" : "about.version_format", version, build)
    }
}

private struct AboutExternalRow: View {
    let icon: String
    let title: String
    let url: URL

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundColor(MuseTheme.accent)
                    .frame(width: 26)
                Text(PalL10n.key(title))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.bold))
                    .foregroundColor(MuseTheme.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct AboutNavigationRow: View {
    let title: String

    var body: some View {
        HStack {
            Text(PalL10n.key(title))
                .font(.subheadline.weight(.semibold))
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundColor(MuseTheme.secondary)
        }
        .contentShape(Rectangle())
    }
}

private struct BundledLegalDocumentView: View {
    let title: String
    let resourceName: String

    var body: some View {
        ScrollView {
            Text(documentText)
                .font(.caption.monospaced())
                .foregroundColor(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
        }
        .background(MuseTheme.background.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var documentText: String {
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: nil),
              let text = try? String(contentsOf: url) else {
            return PalL10n.text("Документ не найден в сборке.")
        }
        return text
    }
}

private struct CapabilitySettingsRow: View {
    let icon: String
    let title: String
    let detail: String
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(tint)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(PalL10n.key(title)).font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundColor(MuseTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 11)
    }
}

private struct GrantRow: View {
    let icon: String
    let title: String
    let revoke: () -> Void

    var body: some View {
        HStack {
            Image(systemName: icon).frame(width: 24).foregroundColor(MuseTheme.blue)
            Text(title).font(.subheadline).lineLimit(2)
            Spacer()
            Button("Убрать", role: .destructive, action: revoke)
                .font(.caption.weight(.semibold))
        }
    }
}

private struct SettingsSliderRow: View {
    let title: String
    let detail: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(PalL10n.key(title)).font(.subheadline.weight(.semibold))
            Slider(value: $value, in: range)
                .tint(MuseTheme.accent)
                .accessibilityLabel(PalL10n.text(title))
            Text(PalL10n.key(detail))
                .font(.caption)
                .foregroundColor(MuseTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SettingsSubgroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(MuseTheme.accent.opacity(0.35))
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 4)
        .padding(.top, 2)
    }
}

private struct SettingsToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $isOn) {
                Text(PalL10n.key(title)).font(.subheadline.weight(.semibold))
            }
            .tint(MuseTheme.accent)
            Text(detail)
                .font(.caption)
                .foregroundColor(MuseTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SettingsLine: View {
    let icon: String
    let title: String
    let value: String
    let tint: Color
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        HStack(alignment: sizeCategory.isAccessibilityCategory ? .top : .firstTextBaseline, spacing: 12) {
            Image(systemName: icon).foregroundColor(tint).frame(width: 24)
            if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 3) {
                    Text(PalL10n.key(title)).font(.subheadline)
                    Text(value)
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(PalL10n.key(title))
                    .font(.subheadline)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private extension AppPermission {
    var localizedTitle: String {
        switch self {
        case .bluetooth: return "Bluetooth"
        case .localNetwork: return PalL10n.text("Локальная сеть")
        case .notifications: return PalL10n.text("Уведомления")
        case .camera: return PalL10n.text("Камера")
        case .microphone: return PalL10n.text("Микрофон")
        case .location: return PalL10n.text("Геопозиция")
        case .motion: return PalL10n.text("Датчики движения")
        case .calendar: return PalL10n.text("Календарь")
        case .reminders: return PalL10n.text("Напоминания")
        }
    }

    var explanation: String {
        switch self {
        case .bluetooth: return PalL10n.text("Найти устройство во время создания пары")
        case .localNetwork: return PalL10n.text("Нужна для связи с устройствами и сервисами Muse в домашней сети. Без неё не работают локальные команды, поиск устройств и синхронизация по Wi‑Fi. Имя текущей Wi‑Fi сети определяется отдельно через геопозицию.")
        case .notifications: return PalL10n.text("Нужны для звуковых сигналов таймера, когда экран погашен или приложение свёрнуто")
        case .camera: return PalL10n.text("Отправлять фото и снимать для Muse, пока приложение открыто")
        case .microphone: return PalL10n.text("Записывать заметки и голос для Muse, пока приложение открыто")
        case .location: return PalL10n.text("Определить имя текущей Wi‑Fi сети и выполнять команды геопозиции. От разрешения локальной сети это не зависит.")
        case .motion: return PalL10n.text("Использовать акселерометр и движение")
        case .calendar: return PalL10n.text("Читать и создавать события календаря по команде Muse")
        case .reminders: return PalL10n.text("Читать и создавать напоминания по команде Muse")
        }
    }

    var icon: String {
        switch self {
        case .bluetooth: return "bolt.horizontal.circle.fill"
        case .localNetwork: return "network"
        case .notifications: return "bell.badge.fill"
        case .camera: return "camera.fill"
        case .microphone: return "mic.fill"
        case .location: return "location.fill"
        case .motion: return "gyroscope"
        case .calendar: return "calendar"
        case .reminders: return "checklist"
        }
    }
}

private extension PermissionState {
    var shortTitle: String {
        switch self {
        case .notDetermined: return PalL10n.text("Не запрошено")
        case .granted: return PalL10n.text("Разрешено")
        case .denied: return PalL10n.text("Запрещено")
        case .restricted: return PalL10n.text("Ограничено")
        case .unavailable: return PalL10n.text("Недоступно")
        }
    }

    var buttonTitle: String {
        switch self {
        case .notDetermined: return PalL10n.text("Разрешить")
        case .granted: return PalL10n.text("Готово")
        case .denied: return PalL10n.text("Настройки")
        case .restricted: return PalL10n.text("Недоступно")
        case .unavailable: return PalL10n.text("Повторить")
        }
    }
}

private extension PairingCoordinator.State {
    var isBusy: Bool {
        switch self {
        case .bluetooth, .advertising, .connected, .encrypted, .provisioning: return true
        default: return false
        }
    }

    var friendlyTitle: String {
        switch self {
        case .idle: return PalL10n.text("Готово к созданию пары")
        case .needsSDKToken: return PalL10n.text("Сначала добавьте SDK Token")
        case .bluetooth: return PalL10n.text("Включаем Bluetooth…")
        case .advertising: return PalL10n.text("Устройство видно в Muse")
        case .connected: return PalL10n.text("Muse подключается…")
        case .encrypted: return PalL10n.text("Защищаем соединение…")
        case .provisioning: return PalL10n.text("Сохраняем пару…")
        case .paired: return PalL10n.text("Пара создана")
        case .failed(let message): return PalL10n.format("pairing.failed_format", message)
        }
    }
}

private extension MuseRuntimeState {
    var shortTitle: String { PalL10n.text(shortTitleKey) }

    var shortTitleKey: String {
        switch self {
        case .idle: return "Ожидание"
        case .fetchingVM: return "Поиск VM"
        case .connecting: return "Соединение"
        case .handshaking: return "Шифрование"
        case .registering: return "Регистрация"
        case .registered: return "Подключена"
        case .failed: return "Повторяем"
        }
    }

    var title: String {
        switch self {
        case .registered: return PalL10n.text("Канал Muse VM подключён")
        case .failed: return PalL10n.text("Канал временно недоступен")
        case .idle: return PalL10n.text("Ожидаем данные пары")
        default: return PalL10n.text("Подключаем Muse VM…")
        }
    }

    var detail: String {
        switch self {
        case .registered:
            return PalL10n.text("Noise XX и link.register подтверждены сервером Muse.")
        case .failed(let message):
            return PalL10n.format("runtime.failed_detail_format", message)
        case .idle:
            return PalL10n.text("После создания пары приложение подключится автоматически.")
        case .fetchingVM:
            return PalL10n.text("Получаем виртуальную машину аккаунта.")
        case .connecting:
            return PalL10n.text("Открываем защищённый WebSocket.")
        case .handshaking:
            return PalL10n.text("Выполняем Noise XX с AES-GCM.")
        case .registering:
            return PalL10n.text("Отправляем link.register и ждём подтверждения.")
        }
    }
}

// MARK: - Modern Full-Screen Interface (iPhone & iPad)

/// The overlay is capped at 40 rows. Measure them together so a streaming
/// bubble taller than the viewport always has a real bottom to scroll to.
struct MuseOverlayTranscript: View {
    let items: [MuseChatItem]
    private static let bottom = "overlay-transcript-bottom"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if items.isEmpty {
                        Text("Напишите сообщение Muse…")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.65))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(items) { item in
                            let isUser = (item.author == .user)
                            let clean = MuseSandboxMarkup.parse(MuseWidgetMarkup.parse(item.text).text).text
                            HStack {
                                if isUser { Spacer(minLength: 28) }
                                VStack(alignment: .leading, spacing: 4) {
                                    if let photo = item.image {
                                        Image(uiImage: photo).resizable().scaledToFit()
                                            .frame(maxWidth: 160, maxHeight: 120)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                    if !clean.isEmpty { Text(clean) }
                                }
                                    .font(.subheadline)
                                    .foregroundColor(.white)
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(isUser ? MuseTheme.accent.opacity(0.85) : Color.black.opacity(0.42))
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                if !isUser { Spacer(minLength: 28) }
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
            }
            .onAppear { proxy.scrollTo(Self.bottom, anchor: .bottom) }
            .onChange(of: items.last?.id) { _ in
                proxy.scrollTo(Self.bottom, anchor: .bottom)
            }
            // Call transcripts grow in place without changing the message ID.
            .onChange(of: items.last?.text) { _ in
                proxy.scrollTo(Self.bottom, anchor: .bottom)
            }
        }
    }
}

enum MusePhoneChatLayout {
    static func size(in viewport: CGSize) -> CGSize {
        // Keep room for the title and the two-row attachment review in landscape.
        let height = min(320, max(248, viewport.height * 0.52))
        return CGSize(width: max(0, viewport.width - 20),
                      height: min(height, max(0, viewport.height - 12)))
    }
}

struct MuseChatPlacement {
    let viewport: CGSize
    var size: CGSize {
        CGSize(width: min(350, max(0, viewport.width - 32)),
               height: min(420, max(0, viewport.height - 32)))
    }

    func position(from origin: CGSize, translation: CGSize = .zero) -> CGSize {
        func bounded(_ value: CGFloat, _ delta: CGFloat, _ space: CGFloat) -> CGFloat {
            let limit = max(0, space / 2 - 16)
            let start = min(limit, max(-limit, value))
            return min(limit, max(-limit, start + delta))
        }
        return CGSize(width: bounded(origin.width, translation.width, viewport.width - size.width),
                      height: bounded(origin.height, translation.height, viewport.height - size.height))
    }
}

// Only the card moves. Neither the avatar stage nor the transcript needs to be
// rebuilt for each finger movement. The header travels underneath the finger.
private struct MuseOverlayCard<Header: View, Content: View>: View {
    let placement: MuseChatPlacement?
    @Binding var offset: CGSize
    let header: Header
    let content: Content
    @GestureState private var livePosition: CGSize?

    var body: some View {
        let position = livePosition ?? placement?.position(from: offset) ?? .zero
        VStack(spacing: 0) {
            header
                .contentShape(Rectangle())
                .gesture(placement.map { layout in
                    DragGesture(minimumDistance: 3, coordinateSpace: .global)
                        .updating($livePosition) { value, point, transaction in
                            transaction.disablesAnimations = true
                            point = layout.position(from: offset, translation: value.translation)
                        }
                        .onEnded { value in
                            offset = layout.position(from: offset, translation: value.translation)
                        }
                })
            content
        }
        .frame(width: placement?.size.width, height: placement?.size.height)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.8)
        )
        .offset(position)
    }
}

enum MuseComposerAttachment {
    case document(URL)
    case photo(UIImage)
}

struct MuseAttachmentReview {
    var selection: MuseComposerAttachment?

    mutating func confirm(canSend: Bool, draft: inout String,
                          document: (URL) -> Void, photo: (UIImage, String) -> Void) {
        guard canSend, let attachment = selection else { return }
        selection = nil
        switch attachment {
        case .document(let url):
            document(url)
        case .photo(let image):
            let caption = draft
            draft = ""
            photo(image, caption)
        }
    }
}

private struct MuseAttachmentComposer<Controls: View>: View {
    private enum Picker: String, Identifiable {
        case camera, library
        var id: String { rawValue }
    }

    @ObservedObject var model: MuseAppModel
    @Binding var draft: String
    let overlay: Bool
    let showsMenu: Bool
    @ViewBuilder let controls: () -> Controls
    @State private var picker: Picker?
    @State private var importsDocument = false
    @State private var review = MuseAttachmentReview()

    var body: some View {
        Group {
            if let pending = review.selection {
                confirmation(pending)
            } else {
                HStack(spacing: overlay ? 6 : 10) {
                    if showsMenu {
                        attachmentMenu
                    }
                    controls()
                }
            }
        }
        .fullScreenCover(item: $picker) { source in
            switch source {
            case .camera: MuseCameraPicker(onFinish: finishPicking).ignoresSafeArea()
            case .library: MusePhotoPicker(onFinish: finishPicking).ignoresSafeArea()
            }
        }
        .fileImporter(isPresented: $importsDocument, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): review.selection = .document(url)
            case .failure: model.alertMessage = PalL10n.text("Документ недоступен или больше 2 МБ.")
            }
        }
    }

    private var attachmentMenu: some View {
        Menu {
            Button {
                if model.canUseCamera { picker = .camera }
                else { model.explainCameraUnavailable() }
            } label: { Label("Сделать фото", systemImage: "camera") }
            Button { picker = .library } label: {
                Label("Выбрать из галереи", systemImage: "photo")
            }
            Button { importsDocument = true } label: {
                Label(PalL10n.text("Выбрать документ"), systemImage: "doc")
            }
        } label: {
            Image(systemName: "plus")
                .font(.headline)
                .frame(width: overlay ? 44 : 40, height: 44)
                .foregroundColor(overlay ? .white : MuseTheme.accent)
        }
        .disabled(!model.canSendToMuse)
        .accessibilityLabel(PalL10n.text("chat.add_attachment"))
    }

    private func finishPicking(_ image: UIImage?) {
        picker = nil
        review.selection = image.map(MuseComposerAttachment.photo)
    }

    private func confirmation(_ attachment: MuseComposerAttachment) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 10) {
                switch attachment {
                case .document(let url):
                    Image(systemName: "doc.fill")
                    Text(verbatim: url.lastPathComponent).lineLimit(2).truncationMode(.middle)
                case .photo(let image):
                    Image(uiImage: image).resizable().scaledToFit().frame(width: 54, height: 48)
                    Text(draft.isEmpty ? PalL10n.text("chat.send_photo") : draft).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 6)
            HStack {
                Button(PalL10n.text("Отмена")) { review.selection = nil }
                    .frame(minHeight: 44)
                Spacer()
                Button(action: confirm) {
                    Label(PalL10n.text("Отправить"), systemImage: "arrow.up.circle.fill")
                        .font(.subheadline.bold())
                        .frame(minHeight: 44)
                }
                .disabled(!model.canSendToMuse)
                .foregroundColor(model.canSendToMuse ? (overlay ? MuseTheme.mint : MuseTheme.accent) : .secondary)
            }
        }
        .font(.subheadline)
        .foregroundColor(overlay ? .white : .primary)
        .padding(.horizontal, overlay ? 10 : 0)
    }

    private func confirm() {
        review.confirm(canSend: model.canSendToMuse, draft: &draft,
                       document: model.sendDocument, photo: model.sendPhoto)
    }
}

private struct MuseOverlayComposer: View {
    @ObservedObject var model: MuseAppModel
    @Binding var draft: String

    private var canSendText: Bool {
        model.canSendToMuse && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        MuseAttachmentComposer(model: model, draft: $draft, overlay: true, showsMenu: true) {
            TextField("Сообщение…", text: $draft)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.36))
                .clipShape(Capsule())
                .submitLabel(.send)
                .onSubmit { sendText() }

            Button(action: sendText) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundColor(canSendText ? MuseTheme.mint : Color.white.opacity(0.35))
                    .frame(width: 44, height: 44)
            }
            .disabled(!canSendText)
            .accessibilityLabel(PalL10n.text("Отправить"))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.24))
    }

    private func sendText() {
        guard canSendText else { return }
        model.sendChat(draft)
        draft = ""
    }
}

private struct MuseMinimalStageView: View {
    @ObservedObject var model: MuseAppModel
    @ObservedObject var call: MuseVoiceCall

    @State private var showHUD = true
    @State private var isChatOverlayOpen = false
    @State private var chatDraft = ""
    @State private var floatingChatOffset: CGSize = .zero

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private var isOnline: Bool { model.runtimeState == .registered }

    private var statusRingColor: Color {
        isOnline ? Color(red: 0.18, green: 0.84, blue: 0.44) : Color.yellow
    }

    private var avatarAnimation: String {
        if call.phase.isActive, call.isVoiceAudible,
           model.avatarFiles[MuseAppModel.callSpeakingAnimation] != nil {
            return MuseAppModel.callSpeakingAnimation
        }
        return model.avatarAnimationName
    }

    private var liveStatusKey: LocalizedStringKey {
        switch call.phase {
        case .connecting:
            return "Соединяю с Muse…"
        case .listening:
            if call.isMuted { return "Микрофон выключен" }
            if call.missedSentence { return "Не расслышал, повторите" }
            return call.isMuseReady ? "Говорите, Muse слушает" : "Muse готовится…"
        case .thinking:
            return "Muse думает…"
        case .speaking:
            return "Muse говорит"
        case .idle, .ended:
            break
        }
        if model.showsThinkingBubble {
            return "Muse думает…"
        }
        if !isOnline {
            return PalL10n.key(model.runtimeState.shortTitleKey)
        }
        if model.heyMuseEnabled && model.heyMuseListening {
            return "Слушает «Hey Muse»"
        }
        return "Онлайн"
    }

    private var isBusyStatus: Bool {
        if call.phase == .connecting || call.phase == .thinking { return true }
        if model.showsThinkingBubble { return true }
        if !isOnline && model.runtimeState != .idle { return true }
        return false
    }

    private var statusSymbol: String? {
        if call.phase.isActive {
            switch call.phase {
            case .speaking: return "speaker.wave.2.fill"
            case .listening: return call.isMuted ? "mic.slash.fill" : "waveform"
            default: return nil
            }
        }
        if isOnline && model.heyMuseEnabled && model.heyMuseListening {
            return "waveform"
        }
        return nil
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width > geo.size.height * 1.15
            ZStack {
                model.avatarBackgroundColor.ignoresSafeArea()

                // Полноэкранная сцена: единый контейнер для idle-аватара и видеозвонка без сдвигов
                stageMedia(size: geo.size)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if isChatOverlayOpen && !isPad {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isChatOverlayOpen = false
                            }
                        } else {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                showHUD.toggle()
                            }
                        }
                    }

                if showHUD {
                    hudOverlay(geo: geo, isWide: isWide)
                        .transition(.opacity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        // Only the stage extends behind the keyboard. The chat uses the available safe area.
        .overlay {
            if isChatOverlayOpen {
                GeometryReader { available in
                    minimalChatOverlay(geo: available)
                        .frame(width: available.size.width, height: available.size.height)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .sheet(isPresented: $model.isSettingsOpen) {
            MuseSettingsCover(model: model)
        }
    }

    @ViewBuilder
    private func stageMedia(size: CGSize) -> some View {
        ZStack {
            model.avatarBackgroundColor

            // В покое (не в звонке): вписываем аватар целиком по экрану без обрезки сверху и снизу
            if !call.hasVideo {
                ZStack {
                    if let data = model.agentAvatar, let image = UIImage(data: data) {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: size.width, maxHeight: size.height)
                    }
                    if !model.avatarFiles.isEmpty {
                        MuseAvatarPlayer(
                            files: model.avatarFiles,
                            name: avatarAnimation,
                            version: model.avatarVersion
                        )
                        .frame(width: size.width, height: size.height)
                    } else if model.agentAvatar == nil {
                        Image(systemName: "person.wave.2.fill")
                            .resizable()
                            .scaledToFit()
                            .frame(width: min(size.width, size.height) * 0.36)
                            .foregroundColor(MuseTheme.accent.opacity(0.65))
                    }
                }
                .frame(width: size.width, height: size.height)
            }

            if call.phase.isActive && call.isVideoCall {
                MuseVideoSurface(
                    renderer: call.video,
                    fills: false,
                    subject: nil,
                    videoSize: nil,
                    pictureInPicture: MusePictureInPicturePolicy.isEnabled
                )
                .frame(width: size.width, height: size.height)
                .opacity(call.hasVideo ? 1 : 0)
            }
        }
        .animation(.easeOut(duration: 0.2), value: call.hasVideo)
    }

    @ViewBuilder
    private func hudOverlay(geo: GeometryProxy, isWide: Bool) -> some View {
        let bottomPad = max(16, geo.safeAreaInsets.bottom + 12)
        let rightPad = max(14, geo.safeAreaInsets.trailing + 10)

        ZStack {
            // Живой статус состояния поверх аватара + пилюля управления.
            // Статус сети — тонкая цветная рамка самой пилюли: верхнего меню нет,
            // чтобы ничего не заползало на системную строку.
            if isWide {
                // В ландшафте: статус внизу по центру, кнопки вертикальной пилюлей справа
                VStack {
                    Spacer()
                    statusPill
                        .padding(.bottom, bottomPad)
                }
                HStack {
                    Spacer()
                    VStack(spacing: 10) {
                        minimalControlButtons
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 8)
                    .background(.ultraThinMaterial)
                    .background(Color.black.opacity(0.32))
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(statusRingColor, lineWidth: 2)
                    )
                    .animation(.easeInOut(duration: 0.35), value: isOnline)
                    .padding(.trailing, rightPad)
                }
            } else {
                // В портрете: статус аккуратно над нижней пилюлей управления
                VStack(spacing: 10) {
                    Spacer()
                    statusPill
                    HStack(spacing: 10) {
                        minimalControlButtons
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial)
                    .background(Color.black.opacity(0.32))
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(statusRingColor, lineWidth: 2)
                    )
                    .animation(.easeInOut(duration: 0.35), value: isOnline)
                }
                .padding(.bottom, bottomPad)
            }
        }
    }

    private var statusPill: some View {
        HStack(spacing: 7) {
            if isBusyStatus {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .scaleEffect(0.72)
            } else if let symbol = statusSymbol {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(call.phase == .speaking ? MuseTheme.mint : .white.opacity(0.9))
            }
            Text(liveStatusKey)
                .font(.footnote.weight(.medium))
                .minimumScaleFactor(0.8)
                .foregroundColor(.white.opacity(0.95))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.34))
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
        )
    }

    @ViewBuilder
    private var minimalControlButtons: some View {
        // 1. Позвонить / Завершить
        Button {
            if call.phase.isActive {
                model.endCall()
            } else {
                model.openVoiceCall()
            }
        } label: {
            Image(systemName: call.phase.isActive ? "phone.down.fill" : "phone.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 46, height: 46)
                .background(call.phase.isActive ? Color.red.opacity(0.92) : MuseTheme.mint)
                .clipShape(Circle())
        }
        .disabled(!call.phase.isActive && !model.isCallReady)
        .opacity((!call.phase.isActive && !model.isCallReady) ? 0.45 : 1.0)

        // 2. Микрофон (Mute / Unmute)
        Button {
            call.isMuted.toggle()
        } label: {
            Image(systemName: call.isMuted ? "mic.slash.fill" : "mic.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white.opacity(0.95))
                .frame(width: 46, height: 46)
                .background(call.isMuted ? Color.red.opacity(0.85) : Color.white.opacity(0.16))
                .clipShape(Circle())
        }

        // 3. Hey Muse (голосовая активация)
        Button {
            model.heyMuseEnabled.toggle()
        } label: {
            Image(systemName: "waveform")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white.opacity(0.95))
                .frame(width: 46, height: 46)
                .background(model.heyMuseEnabled ? MuseTheme.mint.opacity(0.85) : Color.white.opacity(0.16))
                .clipShape(Circle())
        }
        .accessibilityLabel("Hey Muse")

        // 4. Динамик (всегда видим, как на macOS; вне звонка задаёт состояние следующего звонка)
        Button {
            call.isSpeakerMuted.toggle()
        } label: {
            Image(systemName: call.isSpeakerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white.opacity(0.95))
                .frame(width: 46, height: 46)
                .background(call.isSpeakerMuted ? Color.orange.opacity(0.85) : Color.white.opacity(0.16))
                .clipShape(Circle())
        }
        .accessibilityLabel(call.isSpeakerMuted ? PalL10n.text("Включить динамик") : PalL10n.text("Выключить динамик"))

        // 5. Плавающий / компактный оверлей чата поверх аватара
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                isChatOverlayOpen.toggle()
            }
        } label: {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white.opacity(0.95))
                .frame(width: 46, height: 46)
                .background(isChatOverlayOpen ? MuseTheme.accent.opacity(0.90) : Color.white.opacity(0.16))
                .clipShape(Circle())
        }
        .accessibilityLabel("Чат")

        // 6. Настройки (перенесены из верхнего меню, которое убрано)
        Button {
            model.isSettingsOpen = true
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white.opacity(0.95))
                .frame(width: 46, height: 46)
                .background(Color.white.opacity(0.16))
                .clipShape(Circle())
        }
        .accessibilityLabel(PalL10n.text("Настройки"))
    }

    @ViewBuilder
    private func minimalChatOverlay(geo: GeometryProxy) -> some View {
        let items = model.visibleChatItems.lazy.reversed().filter {
            $0.image != nil || !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.prefix(40).reversed()

        let header = HStack(spacing: 8) {
            Circle()
                .fill(isOnline ? MuseTheme.mint : Color.orange)
                .frame(width: 8, height: 8)
            Text(model.agentIdentity?.name.isEmpty == false ? model.agentIdentity!.name : "Muse")
                .lineLimit(1)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isChatOverlayOpen = false
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.16))
                    .clipShape(Circle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.28))
        let card = MuseOverlayCard(
            placement: isPad ? MuseChatPlacement(viewport: geo.size) : nil,
            offset: $floatingChatOffset,
            header: header,
            content: VStack(spacing: 0) {
                MuseOverlayTranscript(items: Array(items))
                MuseOverlayComposer(model: model, draft: $chatDraft)
                    .id(model.activeChatSessionID)
            }
        )

        if isPad {
            card
        } else {
            let size = MusePhoneChatLayout.size(in: geo.size)
            card
                .frame(width: size.width, height: size.height)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }
}

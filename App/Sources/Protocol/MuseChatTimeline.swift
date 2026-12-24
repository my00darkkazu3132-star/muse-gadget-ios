import Foundation

enum MuseChatUpdate: Equatable {
    /// A user message emitted live by the server in this chat (e.g. voice/video call speech or another device).
    case userMessage(messageID: String, text: String)
    case reply(messageID: String, text: String, done: Bool)
    /// A reply to a request the gadget stopped waiting for. It never ends the current turn.
    case lateReply(messageID: String, text: String, done: Bool)
    /// Muse sent media or a form, which a gadget cannot fetch; `text` is what can be shown instead.
    case presentation(id: String, text: String, late: Bool)
    /// A finished message of Muse's in this chat that answers no request of this gadget.
    case otherMessage
    case replyQuestion(MuseReplyQuestion)
    case activity(String?)
    case finished
}

/// Follows Muse's shared main chat for the requests this gadget sent.
///
/// Native port of the message rules in the SDK's `linux/src/musegadget/muse_turn.py`: events wait
/// for the request's acknowledgement, replies are keyed by message ID so a final
/// `message.assistant` replaces its deltas, and messages answering other clients are dropped.
final class MuseChatTimeline {
    private struct Reply {
        var text = ""
        var done = false
        var late = false
    }

    /// The one request the gadget let go of while Muse was still on it, as the SDK's ESP32 firmware
    /// remembers it (b4bee64): its reply is kept when it comes, and it is forgotten once that reply
    /// is done or 30 minutes after it was let go.
    private struct LateRequest {
        var ids: Set<String>
        let since: Date
        var busy = true
        var lastStatus: Date
        var notedIdle = false
    }

    static let lateIdleExpiry: TimeInterval = 10
    static let lateMaxAge: TimeInterval = 30 * 60

    private static let maxTextBytes = 64 * 1024
    private static let maxPendingEvents = 64
    private static let maxTrackedMessages = 256
    private static let terminalStatuses: Set<String> = ["completed", "failed", "errored", "cancelled", "canceled"]
    private static let inactiveTaskStatuses: Set<String> = ["pending_init", "idle", "none"]

    private var userIDs: Set<String> = []
    private var acknowledgedUserIDs: Set<String> = []
    private var seenUserMessages: [String: String] = [:]
    private var seenUserMessageOrder: [String] = []
    private var activeSessionID: String?
    private var sessionID: String?
    private var replies: [String: Reply] = [:]
    private var replyOrder: [String] = []
    private var ignored: Set<String> = []
    private var ignoredOrder: [String] = []
    private var pending: [[String: Any]] = []
    private var holding = false
    private var late: LateRequest?
    private var presented: Set<String> = []
    private var presentedOrder: [String] = []
    private var replyQuestions: [String: MuseReplyQuestion] = [:]
    private var replyQuestionOrder: [String] = []
    /// Messages of the current turn, which a late reply may answer instead of the request itself.
    private var turnMessages: Set<String> = []
    private var lateEventNotes = 0
    /// The chat the current or late request belongs to.
    var currentSessionID: String? { activeSessionID ?? sessionID }

    /// Binds the timeline to the currently open chat session so live server-pushed turns
    /// (video/voice calls, proactive greetings, or other devices in the same chat) stream
    /// directly without waiting for a local `/chat/stream` request.
    func setActiveSession(_ id: String?) {
        activeSessionID = id
        sessionID = id
    }
    /// Content-free notes for the diagnostics log: why a late request was forgotten or a row skipped.
    var onNote: ((String) -> Void)?
    /// Activity of a chat other than the open one: session ID and text (nil when idle). (kohaku)
    var onOtherSessionActivity: ((String, String?) -> Void)?
    /// True while Muse's latest status for the current request says it is working on it.
    private(set) var isMuseWorking = false
    var now: () -> Date = Date.init

    /// True when a request was acknowledged and its reply has not finished.
    var hasBoundRequest: Bool { !userIDs.isEmpty }

    /// Holds events until `acknowledge` binds the next user message.
    func expectRequest() {
        holding = true
        isMuseWorking = false
    }

    func abandonRequest() {
        holding = false
        pending.removeAll()
    }

    /// Stops presenting the current turn locally. Muse has no documented semantic cancel route for
    /// ordinary chat, so the request is let go of and its reply, if it comes, arrives as late.
    func stopCurrentReply() {
        detachCurrentRequest()
    }

    /// Lets go of the current request without losing its reply. Returns false when there was none.
    @discardableResult
    func detachCurrentRequest() -> Bool {
        holding = false
        pending.removeAll()
        isMuseWorking = false
        guard !userIDs.isEmpty else { return false }
        // As the ESP32's pending_arm: the request and every message its turn already showed.
        let ids = userIDs.union(turnMessages)
        late = LateRequest(ids: ids, since: now(), lastStatus: now())
        lateEventNotes = 0
        for id in turnMessages { replies[id]?.late = true }
        userIDs.removeAll()
        turnMessages.removeAll()
        return true
    }

    /// The reply came another way, such as from the chat's history.
    func forgetLateRequest(reason: String) {
        guard late != nil else { return }
        late = nil
        onNote?("late_forgotten:" + reason)
    }

    var isWaitingForLateReply: Bool {
        expireLateRequest()
        return late != nil
    }

    private func expireLateRequest() {
        guard let request = late else { return }
        let time = now()
        if time.timeIntervalSince(request.since) > Self.lateMaxAge {
            late = nil; onNote?("late_forgotten:age"); return
        }
        // The ESP32 also forgets 10 s after Muse stops saying it is working. Measured on the iPad
        // (2026-11-12), Muse said it was idle and answered a long task two minutes later, so the
        // gadget keeps waiting: only an answer naming this request can match it.
        if !request.busy, time.timeIntervalSince(request.lastStatus) > Self.lateIdleExpiry,
           !request.notedIdle {
            late?.notedIdle = true
            onNote?("late_idle")
        }
    }

    func acknowledge(_ response: [String: Any]) -> [MuseChatUpdate] {
        let result = response["result"] as? [String: Any] ?? response
        if let activeSessionID,
           let returnedSession = result["session_id"] as? String,
           !returnedSession.isEmpty,
           returnedSession != activeSessionID {
            onNote?("ack_session_mismatch")
            holding = false
            pending.removeAll()
            return []
        }
        userIDs.removeAll()
        turnMessages.removeAll()
        for key in ["message_id", "reply_to_message_id"] {
            if let value = result[key] as? String, !value.isEmpty {
                userIDs.insert(value)
                acknowledgedUserIDs.insert(value)
            }
        }
        if let session = result["session_id"] as? String, !session.isEmpty { sessionID = session }
        holding = false
        let held = pending
        pending.removeAll()
        return held.flatMap(feed)
    }

    func feed(_ event: [String: Any]) -> [MuseChatUpdate] {
        guard event["type"] as? String == "event",
              let payload = event["payload"] as? [String: Any] else { return [] }
        let eventSession = (payload["session_id"] as? String) ?? (event["session_id"] as? String)
        // While a late request is remembered, every event is noted without content, to see what Muse
        // sends for a long task: its kind, whom it answers and which chat it is in.
        if late != nil, lateEventNotes < 60, let name = event["event"] as? String, name != "delta.text_append" {
            lateEventNotes += 1
            let parent = Self.parent(of: payload) ?? Self.parent(of: payload["data"] as? [String: Any] ?? [:])
            let whom = parent == nil ? "none" : (isLate(parent) ? "late" : (userIDs.contains(parent!) ? "cur" : "other"))
            let chat = eventSession == nil ? "none" : (eventSession == sessionID ? "same" : "other")
            onNote?("ev:\(name.prefix(40)):p=\(whom):s=\(chat)")
        }
        let targetSession = activeSessionID ?? sessionID
        if let eventSession, !eventSession.isEmpty, let targetSession, eventSession != targetSession {
            // Still surface what Muse is doing in that other chat (kohaku).
            if let name = event["event"] as? String, name == "agent.status" || name == "task.status" {
                let detail = MuseReplyText.clean(
                    (payload["activity_text"] as? String) ?? (payload["status_text"] as? String) ?? ""
                )
                let busy = Self.isBusy(name: name, payload: payload)
                onOtherSessionActivity?(eventSession, busy ? (detail.isEmpty ? "…" : detail) : nil)
            }
            return []
        }
        if holding {
            if pending.count < Self.maxPendingEvents { pending.append(event) }
            return []
        }
        expireLateRequest()
        guard let name = event["event"] as? String else { return [] }
        if name == "widget.state_updated" {
            return widgetStateUpdated(payload)
        }
        if name == "message.user" {
            return userMessage(event: event, payload: payload, eventSession: eventSession)
        }
        let inActiveSession = activeSessionID != nil && eventSession == activeSessionID
        let finishedMessage = (name == "message.assistant" && payload["display_text_ready"] as? Bool != false)
            && payload["role"] as? String != "user"
        // Nothing to bind to: the message came from elsewhere, so the app reads the chat's history.
        guard !userIDs.isEmpty || late != nil || inActiveSession else { return finishedMessage ? [.otherMessage] : [] }
        switch name {
        case "agent.status", "task.status":
            return status(name: name, payload: payload, inActiveSession: inActiveSession)
        case "delta.message_start", "delta.text_append", "delta.message_done", "message.assistant":
            return message(name: name, event: event, payload: payload, inActiveSession: inActiveSession)
        case "delta.presentation":
            return presentation(event: event, payload: payload, inActiveSession: inActiveSession)
        default:
            if name != "sessions.updated" && name != "hatch.voice.realtime_event" {
                onNote?("unknown_event:\(name.prefix(40))")
            }
            return []
        }
    }

    private func userMessage(event: [String: Any], payload: [String: Any], eventSession: String?) -> [MuseChatUpdate] {
        guard let messageID = Self.nonEmpty(payload["message_id"])
                ?? Self.nonEmpty(event["message_id"])
                ?? Self.nonEmpty(payload["id"]) else { return [] }
        let rawText = Self.nonEmpty(payload["display_text"])
            ?? Self.nonEmpty(payload["text"])
            ?? Self.nonEmpty(payload["content"])
        guard let rawText else { return [] }
        let clean = MuseReplyText.clean(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        let text = Self.safeTruncateUTF8(clean, maxBytes: Self.maxTextBytes)
        if sessionID == nil, let eventSession, !eventSession.isEmpty {
            sessionID = eventSession
        }
        userIDs.insert(messageID)
        // Echo of a text message this gadget just sent via `/chat/stream` is already in the chat.
        if acknowledgedUserIDs.contains(messageID) { return [] }
        if seenUserMessages[messageID] == text { return [] }
        if seenUserMessages[messageID] == nil {
            seenUserMessageOrder.append(messageID)
            while seenUserMessageOrder.count > Self.maxTrackedMessages {
                seenUserMessages.removeValue(forKey: seenUserMessageOrder.removeFirst())
            }
        }
        seenUserMessages[messageID] = text
        return [.userMessage(messageID: messageID, text: text)]
    }

    private func isLate(_ id: String?) -> Bool {
        guard let id, let late else { return false }
        return late.ids.contains(id) || replies[id]?.late == true
    }

    /// `delta.presentation` is not documented. As seen by other gadgets (muse-gadget-sdk#186) it
    /// describes audio, video or images by a path the gadget may not read, or carries a form as
    /// HTML, with `fallback_text`. Only that text and the kind of media are shown.
    private func presentation(event: [String: Any], payload: [String: Any], inActiveSession: Bool) -> [MuseChatUpdate] {
        let data = payload["data"] as? [String: Any] ?? [:]
        let parent = Self.parent(of: payload) ?? Self.parent(of: data)
        let messageID = MuseReplyText.id(Self.nonEmpty(payload["message_id"]) ?? Self.nonEmpty(event["message_id"]))
        let late = isLate(parent) || isLate(messageID)
        let current: Bool
        if inActiveSession {
            current = true
        } else if let parent {
            current = userIDs.contains(parent) || (replies[parent].map { !$0.late } ?? false)
        } else if let messageID, let reply = replies[messageID] {
            current = !reply.late
        } else {
            current = !userIDs.isEmpty
        }
        guard late || current else { return [] }
        let kinds = [("audio", "audio"), ("videos", "video"), ("video", "video"), ("images", "image"),
                     ("image", "image"), ("html", "form")]
            .filter { data[$0.0] != nil || payload[$0.0] != nil }.map(\.1)
        let kind = kinds.first ?? "attachment"
        let fallback = MuseReplyText.clean(
            (data["fallback_text"] as? String) ?? (payload["fallback_text"] as? String) ?? ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (Self.nonEmpty(payload["id"]) ?? messageID ?? parent ?? "") + "#" + kind
        let text = Self.safeTruncateUTF8(fallback, maxBytes: 4096)
        let imageLinks = Self.extractImageMarkdown(from: data) + Self.extractImageMarkdown(from: payload)
        var uniqueLinks: [String] = []
        var seenLinks = Set<String>()
        for link in imageLinks where seenLinks.insert(Self.canonicalResourceKey(link)).inserted { uniqueLinks.append(link) }
        // Ignore empty internal HTML presentations (such as call start/end cards) that have no
        // fallback text and no media/file links.
        if kind == "form", uniqueLinks.isEmpty, text.isEmpty { return [] }
        guard presented.insert(key).inserted else { return [] }
        presentedOrder.append(key)
        while presentedOrder.count > Self.maxTrackedMessages {
            presented.remove(presentedOrder.removeFirst())
        }
        var bodyParts: [String] = []
        if uniqueLinks.isEmpty {
            bodyParts.append(Self.mediaMarker(kind))
        } else {
            bodyParts.append(contentsOf: uniqueLinks)
        }
        // Do not append fallback_text when it only repeats a workspace/sandbox link already in uniqueLinks.
        let textRepeatsLink = !uniqueLinks.isEmpty && uniqueLinks.contains { link in
            let key = Self.canonicalResourceKey(link)
            let pathSuffix = key.hasPrefix("sandbox:/") ? String(key.dropFirst("sandbox:/".count)) : key
            return text.lowercased().contains(pathSuffix)
        }
        if !text.isEmpty, !textRepeatsLink { bodyParts.append(text) }
        return [.presentation(id: key, text: bodyParts.joined(separator: "\n"), late: late)]
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tiff", "tif", "avif", "svg"
    ]

    /// Pulls `/workspace/...` or `sandbox:/workspace/...` paths (images, PDFs, documents, audio,
    /// video, etc.) out of presentation/history payloads so `MuseSandboxMarkup` renders images
    /// inline and non-image files as downloadable attachment cards.
    static func extractImageMarkdown(from object: [String: Any]) -> [String] {
        var links: [String] = []
        func collect(_ value: Any?, labelHint: String? = nil) {
            if let str = value as? String {
                if let md = markdownLinkIfWorkspaceResource(str, labelHint: labelHint) { links.append(md) }
            } else if let dict = value as? [String: Any] {
                let label = (dict["label"] as? String) ?? (dict["name"] as? String) ?? (dict["title"] as? String) ?? labelHint
                for key in ["path", "file_path", "vm_path", "document_path", "image_path", "video_path", "audio_path", "url", "uri", "src", "sandbox_url", "image_url"] {
                    collect(dict[key], labelHint: label)
                }
            } else if let array = value as? [Any] {
                for item in array { collect(item, labelHint: labelHint) }
            }
        }
        for key in ["images", "image", "image_path", "documents", "document", "document_path",
                    "files", "file", "file_path", "videos", "video", "video_path",
                    "audio", "audio_path", "attachments", "media", "resources"] {
            collect(object[key])
        }
        var unique: [String] = []
        var seen = Set<String>()
        for link in links where seen.insert(canonicalResourceKey(link)).inserted {
            unique.append(link)
        }
        return unique
    }

    /// Normalizes a markdown resource link or raw URL to a canonical deduplication key so
    /// `sandbox:/workspace/foo.jpg`, `sandbox://workspace/foo.jpg`, and different labels for the
    /// same file never produce duplicate inline images or attachment cards.
    static func canonicalResourceKey(_ linkOrURL: String) -> String {
        var target = linkOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = target.range(of: "]("), target.hasSuffix(")") {
            target = String(target[open.upperBound..<target.index(before: target.endIndex)])
        }
        let lower = target.lowercased()
        if lower.hasPrefix("sandbox://") {
            let rest = String(target.dropFirst("sandbox://".count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return "sandbox:/" + rest.lowercased()
        }
        if lower.hasPrefix("sandbox:/") {
            let rest = String(target.dropFirst("sandbox:/".count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return "sandbox:/" + rest.lowercased()
        }
        if lower.hasPrefix("/workspace/") || lower.hasPrefix("workspace/") {
            let rest = target.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return "sandbox:/" + rest.lowercased()
        }
        return lower
    }

    static func markdownLinkIfWorkspaceResource(_ raw: String, labelHint: String? = nil) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let resolvedURL: String
        if lower.hasPrefix("sandbox:") {
            resolvedURL = trimmed
        } else if lower.hasPrefix("/workspace/") || lower.hasPrefix("workspace/") {
            let normalized = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
            resolvedURL = "sandbox:\(normalized)"
        } else if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            resolvedURL = trimmed
        } else {
            return nil
        }
        let cleanPath = resolvedURL.components(separatedBy: CharacterSet(charactersIn: "?#")).first ?? resolvedURL
        let fileName = (cleanPath as NSString).lastPathComponent
        let ext = (fileName as NSString).pathExtension.lowercased()
        let label = (labelHint?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? (fileName.isEmpty ? "file" : fileName)
        if imageExtensions.contains(ext) {
            return "![\(label)](\(resolvedURL))"
        }
        return "[\(label)](\(resolvedURL))"
    }

    /// The first line of a presentation's chat bubble; the app localizes it.
    static func mediaMarker(_ kind: String) -> String {
        switch kind {
        case "audio": return "presentation.audio"
        case "video": return "presentation.video"
        case "image": return "presentation.image"
        case "form": return "presentation.form"
        default: return "presentation.attachment"
        }
    }

    private func status(name: String, payload: [String: Any], inActiveSession: Bool) -> [MuseChatUpdate] {
        let parent = Self.parent(of: payload)
        // As the ESP32's pending_event: with no turn of its own, a status that names the late
        // request or names no request at all says whether Muse is still working on it.
        if late != nil, isLate(parent) || (parent == nil && userIDs.isEmpty) {
            late?.busy = Self.isBusy(name: name, payload: payload)
            late?.lastStatus = now()
            return []
        }
        guard !userIDs.isEmpty || inActiveSession else { return [] }
        let linked = parent.map { userIDs.contains($0) || replies[$0] != nil } ?? false
        if parent != nil, !linked { return [] }
        if name == "task.status" {
            let status = (payload["status"] as? String) ?? ""
            let detail = MuseReplyText.clean((payload["activity_text"] as? String) ?? (payload["status_text"] as? String) ?? "")
            let isTerminal = (payload["is_terminal"] as? Bool == true)
                || (payload["done"] as? Bool == true)
                || Self.terminalStatuses.contains(status)
            if isTerminal {
                isMuseWorking = false
                return [.finished]
            }
            if status.isEmpty || Self.inactiveTaskStatuses.contains(status) {
                isMuseWorking = false
                return [.activity(nil)]
            }
            isMuseWorking = true
            return [.activity(detail)]
        }
        if name == "agent.status", linked || (inActiveSession && parent == nil) {
            let code = (payload["activity_code"] as? String) ?? ""
            let detail = MuseReplyText.clean(payload["activity_text"] as? String ?? "")
            let isIdle = code.isEmpty || code == "online" || code == "idle"
            isMuseWorking = !isIdle
            return [.activity(isIdle ? nil : detail)]
        }
        return []
    }

    private static func isBusy(name: String, payload: [String: Any]) -> Bool {
        if name == "task.status" {
            guard let status = payload["status"] as? String, !status.isEmpty else { return false }
            return !terminalStatuses.contains(status) && !inactiveTaskStatuses.contains(status)
        }
        let code = (payload["activity_code"] as? String) ?? ""
        return !(code.isEmpty || code == "online" || code == "idle")
    }

    private func message(name: String, event: [String: Any], payload: [String: Any], inActiveSession: Bool) -> [MuseChatUpdate] {
        guard let rawID = Self.nonEmpty(payload["message_id"])
                ?? Self.nonEmpty(event["message_id"])
                ?? Self.nonEmpty(payload["id"]),
              let messageID = MuseReplyText.id(rawID),
              payload["role"] as? String != "user" else { return [] }
        let parent = Self.parent(of: payload)
        if parent == messageID, replies[messageID] == nil, !inActiveSession { return [] }
        if replies[messageID]?.late == true || (replies[messageID] == nil && isLate(parent)) {
            return lateMessage(name: name, messageID: messageID, payload: payload)
        }
        guard !userIDs.isEmpty || inActiveSession else {
            if late != nil, name == "message.assistant" {
                onNote?(parent == nil ? "late_skip:no_parent" : "late_skip:other_parent")
                return [.otherMessage]
            }
            return []
        }
        var reply = replies[messageID]
        if !inActiveSession, let parent, parent != messageID, !userIDs.contains(parent), replies[parent] == nil {
            if reply == nil { ignore(messageID) }
            return name == "message.assistant" ? [.otherMessage] : []
        }
        if reply == nil {
            if ignored.contains(messageID) { return name == "message.assistant" ? [.otherMessage] : [] }
            track(messageID)
            reply = Reply()
        }
        turnMessages.insert(messageID)
        guard var current = reply else { return [] }

        current = Self.updated(current, name: name, messageID: messageID, payload: payload)
        replies[messageID] = current
        var updates: [MuseChatUpdate] = [.reply(messageID: messageID, text: current.text, done: current.done)]
        if current.done, let sessionID, !sessionID.isEmpty,
           let widgets = payload["widgets"] as? [[String: Any]],
           let widget = widgets.first(where: { $0["kind"] as? String == "option" }),
           var question = try? MuseReplyQuestion(chatID: sessionID, messageID: rawID,
                                                 widget: widget, fallbackTitle: current.text) {
            let key = questionKey(sessionID, messageID, question.widgetID)
            if let previous = replyQuestions[key] { question.preserveState(from: previous) }
            retain(question, for: key)
            updates.append(.replyQuestion(question))
        }
        return updates
    }

    private func widgetStateUpdated(_ payload: [String: Any]) -> [MuseChatUpdate] {
        let hostMessageID = MuseReplyText.id(Self.nonEmpty(payload["host_message_id"]) ?? Self.nonEmpty(payload["message_id"]))
        let widgetID = Self.nonEmpty(payload["widget_id"])
        guard let sessionID, !sessionID.isEmpty, let hostMessageID, let widgetID,
              let state = payload["state"] as? [String: Any] else { return [] }
        let key = questionKey(sessionID, hostMessageID, widgetID)
        guard var question = replyQuestions[key] else { return [] }
        question.updateState(state)
        retain(question, for: key)
        return [.replyQuestion(question)]
    }

    private func retain(_ question: MuseReplyQuestion, for key: String) {
        if replyQuestions[key] == nil { replyQuestionOrder.append(key) }
        replyQuestions[key] = question
        while replyQuestionOrder.count > Self.maxTrackedMessages {
            replyQuestions.removeValue(forKey: replyQuestionOrder.removeFirst())
        }
    }

    private func questionKey(_ chatID: String, _ messageID: String, _ widgetID: String) -> String {
        [chatID, messageID, widgetID].joined(separator: "\u{1F}")
    }

    private static func updated(_ reply: Reply, name: String, messageID: String, payload: [String: Any]) -> Reply {
        var current = reply
        (current.text, current.done) = MuseReplyText.update(
            text: reply.text, done: reply.done, name: name, key: messageID, payload: payload
        )
        if current.text.utf8.count > Self.maxTextBytes {
            current.text = Self.safeTruncateUTF8(current.text, maxBytes: Self.maxTextBytes)
        }
        return current
    }

    /// Truncates a string to at most `maxBytes` UTF-8 bytes without splitting a multi-byte
    /// scalar (Cyrillic, emoji, etc.) in the middle.
    private static func safeTruncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var end = text.startIndex
        for idx in text.indices {
            let next = text.index(after: idx)
            let charBytes = text[idx..<next].utf8.count
            if bytes + charBytes > maxBytes { break }
            bytes += charBytes
            end = next
        }
        return String(text[..<end])
    }

    private func lateMessage(name: String, messageID: String, payload: [String: Any]) -> [MuseChatUpdate] {
        var current = replies[messageID] ?? Reply(late: true)
        if replies[messageID] == nil { track(messageID) }
        current.late = true
        current = Self.updated(current, name: name, messageID: messageID, payload: payload)
        replies[messageID] = current
        late?.ids.insert(messageID)
        if current.done { late = nil; onNote?("late_reply_done") }
        guard current.done || !current.text.isEmpty else { return [] }
        return [.lateReply(messageID: messageID, text: current.text, done: current.done)]
    }

    private func track(_ messageID: String) {
        replyOrder.append(messageID)
        if replyOrder.count > Self.maxTrackedMessages {
            replies.removeValue(forKey: replyOrder.removeFirst())
        }
    }

    private func ignore(_ messageID: String) {
        guard ignored.insert(messageID).inserted else { return }
        ignoredOrder.append(messageID)
        if ignoredOrder.count > Self.maxTrackedMessages {
            ignored.remove(ignoredOrder.removeFirst())
        }
    }

    private static func parent(of payload: [String: Any]) -> String? {
        MuseReplyText.id(nonEmpty(payload["reply_to_message_id"]) ?? nonEmpty(payload["parent_message_id"]))
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty else { return nil }
        return value
    }

}

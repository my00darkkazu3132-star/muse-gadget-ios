import Foundation
#if canImport(AppIntents)
import AppIntents
#endif
#if canImport(ActivityKit)
import ActivityKit
#endif
import os
import UIKit

extension DeviceIdentity {
    var displayName: String {
        displayName(deviceName: UIDevice.current.name, model: UIDevice.current.model)
    }
}

/// iOS suspends an app moments after it leaves the screen. This asks for the extra time iOS allows,
/// about 30 seconds, so a quick look at another app does not drop the connection.
final class MuseBackgroundGrace {
    private var task = UIBackgroundTaskIdentifier.invalid
    private var observers: [NSObjectProtocol] = []
    private let logger = Logger(subsystem: "com.exrector.MuseGadgetLegacy", category: "background")

    init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.begin() },
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.end() }
        ]
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func begin() {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "MuseConnection") { [weak self] in
            self?.logger.info("Background time ran out")
            self?.end()
        }
        logger.info("Left the screen")
    }

    private func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

struct PairingLifecycleCoordinator {
    let stopRuntime: () -> Void
    let clearOutbox: () throws -> Void
    let removeCredentials: () throws -> Void

    func forget() throws {
        stopRuntime()
        try clearOutbox()
        try removeCredentials()
    }
}

final class AppEnvironment {
    let pairingLifecycle: PairingLifecycleCoordinator
    var onPairingRemoved: (() -> Void)?
    var onPairingRemovalFailure: (() -> Void)?
    let diagnostics: MuseDiagnostics
    let identity: DeviceIdentity
    let credentialStore: CredentialStore
    let voiceOutbox: MuseVoiceOutboxStore
    let permissions: PermissionCenter
    let nativeServices: NativeCommandServices
    let grants: MuseGrantStore
    let approvals: MuseApprovalCenter
    let shortcuts: MuseShortcutsBridge
    var isCallActive: (() -> Bool)?
    let vmImages: MuseVMImageService
    let commands: IOSCommandRegistry
    let homeKit: MuseHomeKit
    let healthKit: MuseHealthKit
    let pairing: PairingCoordinator
    let runtime: MuseRuntime
    let chatStore = MuseChatStore()
    let documents = MuseDocumentStore()
    let chatCloud = MuseChatCloudSync()
    let chatPeers: MuseChatPeerSync
    private let backgroundGrace = MuseBackgroundGrace()
    private var activeObserver: NSObjectProtocol?

    init() {
        let diagnostics = MuseDiagnostics()
        let credentialStore = CredentialStore()
        FreshInstallReset.runIfNeeded { credentialStore.clearAll() }
        // Before identity load: a staged Linux pairing replaces identity + credentials together.
        StagedPairingImport.runIfPresent(credentialStore: credentialStore)
        let identity = DeviceIdentityStore(
            defaults: .standard,
            backupFileURL: DeviceIdentityStore.defaultBackupURL(),
            loadKeychainData: { credentialStore.loadDeviceIdentityData() },
            saveKeychainData: { try credentialStore.saveDeviceIdentityData($0) }
        ).loadOrCreate()
        let voiceOutbox = MuseVoiceOutboxStore(pairingID: identity.nodeID, credentialStore: credentialStore)
        let permissions = PermissionCenter()
        let nativeServices = NativeCommandServices(permissions: permissions)
        let grants = MuseGrantStore()
        let approvals = MuseApprovalCenter()
        let shortcuts = MuseShortcutsBridge(grants: grants, approvals: approvals)
        let lan = MuseLANServices(permissions: permissions, grants: grants, approvals: approvals)
        let vmImages = MuseVMImageService()
        let commands = IOSCommandRegistry.defaultRegistry(
            nativeServices: nativeServices,
            shortcuts: shortcuts,
            grants: grants,
            lan: lan,
            images: vmImages
        )
        let homeKit = MuseHomeKit(approvals: approvals)
        homeKit.register(in: commands)
        let healthKit = MuseHealthKit()
        healthKit.register(in: commands)
        let pairing = PairingCoordinator(identity: identity, credentials: credentialStore)
        let runtime = MuseRuntime(identity: identity, commands: commands, credentialStore: credentialStore)
        vmImages.readVMFile = { [weak runtime] path, maxBytes, completion in
            guard let runtime else {
                completion(.failure(MuseRuntimeError.notConnected))
                return
            }
            runtime.readVMFile(path: path, maxBytes: maxBytes, completion: completion)
        }
        vmImages.requestGadgetAPI = { [weak runtime] request in
            guard let runtime else { throw MuseRuntimeError.notConnected }
            return try await runtime.request(request)
        }

        self.diagnostics = diagnostics
        self.identity = identity
        chatPeers = MuseChatPeerSync(serviceName: identity.nodeID)
        self.credentialStore = credentialStore
        self.voiceOutbox = voiceOutbox
        self.permissions = permissions
        self.nativeServices = nativeServices
        self.grants = grants
        self.approvals = approvals
        self.shortcuts = shortcuts
        self.vmImages = vmImages
        self.commands = commands
        self.homeKit = homeKit
        self.healthKit = healthKit
        self.pairing = pairing
        self.runtime = runtime
        pairingLifecycle = PairingLifecycleCoordinator(
            stopRuntime: runtime.stop, clearOutbox: voiceOutbox.clear, removeCredentials: pairing.forgetPairing
        )

        importStagedSDKTokenIfPresent()
        vmImages.buildAvatarVideos()
        runtime.onRegistered = { vmImages.syncFromVM() }
        nativeServices.connectivityEvents = { [weak runtime] in runtime?.connectivity.recent() ?? [] }
        runtime.connectivity.onEvent = { [weak diagnostics] code in
            DispatchQueue.main.async { diagnostics?.record("link", detail: code) }
        }
        vmImages.askMuseForAvatar = {
            // Into the gadget's own chat, which this first message creates in Muse.
            runtime.sendChat(
                PalL10n.format("avatar.request_format", identity.displayName),
                sessionID: runtime.openChatSessionID
            ) { _ in }
        }
        // A build stopped by the app leaving the screen goes on from where it was.
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard self?.isCallActive?() != true else { return }
            vmImages.buildAvatarVideos()
            vmImages.syncFromVM()
        }

        pairing.onCredentialsStored = { credentials in runtime.start(credentials: credentials) }
        runtime.onUnpaired = { [weak self] in self?.forgetPairing() }
        if let credentials = credentialStore.loadDeviceCredentials() {
            runtime.start(credentials: credentials)
        }
    }

    func forgetPairing() {
        do {
            try pairingLifecycle.forget()
            onPairingRemoved?()
        } catch {
            diagnostics.record("voice_outbox", detail: "pairing_removal_failed")
            onPairingRemovalFailure?()
        }
    }

    /// Stops everything this environment runs before a full reset, so a new one can take its place.
    func shutdown() {
        runtime.onUnpaired = nil
        runtime.onRegistered = nil
        runtime.connectivity.onEvent = nil
        runtime.stopPathMonitor()
        pairing.onCredentialsStored = nil
        pairing.onNewPairing = nil
        vmImages.readVMFile = nil
        vmImages.askMuseForAvatar = nil
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        activeObserver = nil
        homeKit.disconnect()
        healthKit.disconnect()
        runtime.stop()
        pairing.stop()
        chatPeers.stop()
        diagnostics.stop()
        // Drops a delayed save that would otherwise write the chat back after the reset.
        chatStore.clear()
    }

    /// Removes everything the app has stored on this device: the SDK token and the pairing in the
    /// Keychain, every setting, the device identity, the chat, the avatar and the files.
    /// iOS permissions are not the app's to remove, and other gadgets keep their chat history.
    static func eraseStoredData() {
        CredentialStore().clearAll()
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        MuseWidgetContent().save()
        let fileManager = FileManager.default
        if let avatar = MuseWidgetContent.avatarURL { try? fileManager.removeItem(at: avatar) }
        var folders = [fileManager.temporaryDirectory]
        for directory in [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory, .cachesDirectory] {
            folders += fileManager.urls(for: directory, in: .userDomainMask)
        }
        for folder in folders {
            let items = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            items.forEach { try? fileManager.removeItem(at: $0) }
        }
    }

    private func importStagedSDKTokenIfPresent() {
        let fileManager = FileManager.default
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = documents.appendingPathComponent("muse-sdk-import.musetoken", isDirectory: false)
        guard let rawToken = try? String(contentsOf: file, encoding: .utf8) else { return }
        do {
            try pairing.saveSDKToken(rawToken)
            try fileManager.removeItem(at: file)
        } catch {
            // Keep the staging file so a transient Keychain failure can be retried.
        }
    }
}

/// Bridges Siri / Apple Shortcuts App Intents (iOS 16+) to the active app model without
/// breaking the iOS 15 deployment baseline.
final class MuseSystemCommandBridge {
    static let shared = MuseSystemCommandBridge()

    var onStartCall: (() -> Void)?
    var onEndCall: (() -> Void)?
    var onToggleMute: (() -> Bool?)?
    var onNewSideChat: (() -> Void)?
}

enum MuseLiveActivitySupport {
    static var isSupportedOnSystem: Bool {
        #if canImport(ActivityKit)
        if #available(iOS 16.2, *) {
            return ActivityAuthorizationInfo().areActivitiesEnabled
        }
        #endif
        return false
    }

    static func isAvailable(osMajorVersion: Int, systemEnabled: Bool) -> Bool {
        osMajorVersion >= 16 && systemEnabled
    }
}

#if canImport(AppIntents)
@available(iOS 16.0, *)
struct MuseStartCallIntent: AppIntent {
    static var title: LocalizedStringResource = "Start Call with Muse"
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        MuseSystemCommandBridge.shared.onStartCall?()
        return .result()
    }
}

@available(iOS 16.0, *)
struct MuseEndCallIntent: AppIntent {
    static var title: LocalizedStringResource = "End Muse Call"
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        MuseSystemCommandBridge.shared.onEndCall?()
        return .result()
    }
}

@available(iOS 16.0, *)
struct MuseToggleMuteIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle Muse Call Microphone"
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = MuseSystemCommandBridge.shared.onToggleMute?()
        return .result()
    }
}

@available(iOS 16.0, *)
struct MuseNewSideChatIntent: AppIntent {
    static var title: LocalizedStringResource = "New Muse Side Chat"
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        MuseSystemCommandBridge.shared.onNewSideChat?()
        return .result()
    }
}

@available(iOS 16.0, *)
struct MuseAppShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: MuseStartCallIntent(),
            phrases: ["Call Muse in \(.applicationName)", "Talk to Muse in \(.applicationName)"],
            shortTitle: "Call Muse",
            systemImageName: "phone.fill"
        )
        AppShortcut(
            intent: MuseEndCallIntent(),
            phrases: ["End Muse call in \(.applicationName)"],
            shortTitle: "End Call",
            systemImageName: "phone.down.fill"
        )
        AppShortcut(
            intent: MuseToggleMuteIntent(),
            phrases: ["Mute Muse call in \(.applicationName)"],
            shortTitle: "Toggle Mute",
            systemImageName: "mic.slash.fill"
        )
        AppShortcut(
            intent: MuseNewSideChatIntent(),
            phrases: ["New Muse chat in \(.applicationName)"],
            shortTitle: "New Chat",
            systemImageName: "plus.bubble.fill"
        )
    }
}
#endif


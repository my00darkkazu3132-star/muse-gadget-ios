import Foundation
import Security
import CryptoKit

struct DeviceCredentials: Codable, Equatable {
    let accessToken: String
    let refreshToken: String
    let username: String
    let apiURL: String
    let apiURLV2: String
    let noiseHost: String
    let savedAt: Date
    // Stored in the same Keychain item as the exact pair it describes. Replacing the
    // credentials atomically removes the journal, including on a new provisioning.
    var rotationStartedAt: Date?

    func canRotate(at now: Date) -> Bool {
        guard let rotationStartedAt else { return true }
        let elapsed = now.timeIntervalSince(rotationStartedAt)
        return elapsed >= 300 || elapsed < -300
    }

    /// The VM the Muse app was connected to during setup (provision_v2's preferred_vm_id).
    /// Pairings saved before the field existed decode as empty and fall back to the default VM.
    let preferredVMID: String

    init(
        accessToken: String, refreshToken: String, username: String, apiURL: String,
        apiURLV2: String, noiseHost: String, savedAt: Date, preferredVMID: String = ""
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.username = username
        self.apiURL = apiURL
        self.apiURLV2 = apiURLV2
        self.noiseHost = noiseHost
        self.savedAt = savedAt
        self.preferredVMID = preferredVMID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try c.decode(String.self, forKey: .accessToken)
        refreshToken = try c.decode(String.self, forKey: .refreshToken)
        username = try c.decode(String.self, forKey: .username)
        apiURL = try c.decode(String.self, forKey: .apiURL)
        apiURLV2 = try c.decode(String.self, forKey: .apiURLV2)
        noiseHost = try c.decode(String.self, forKey: .noiseHost)
        rotationStartedAt = try c.decodeIfPresent(Date.self, forKey: .rotationStartedAt)
        savedAt = try c.decode(Date.self, forKey: .savedAt)
        preferredVMID = try c.decodeIfPresent(String.self, forKey: .preferredVMID) ?? ""
    }

    /// Replaces only the server-rotated token pair. Pairing metadata must survive rotation because
    /// it identifies the VM and endpoints selected during provisioning.
    func rotatingTokens(
        accessToken: String,
        refreshToken: String,
        savedAt: Date = Date()
    ) -> DeviceCredentials {
        DeviceCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            username: username,
            apiURL: apiURL,
            apiURLV2: apiURLV2,
            noiseHost: noiseHost,
            savedAt: savedAt,
            preferredVMID: preferredVMID
        )
    }
}

enum CredentialStoreError: Error {
    case encoding
    case keychain(OSStatus)
}

final class CredentialStore {
    private let service: String

    init(service: String = "com.exrector.MuseGadgetLegacy") {
        self.service = service
    }

    private let sdkTokenAccount = "sdk-token"
    private let deviceCredentialsAccount = "device-credentials"
    private let voiceOutboxKeyAccount = "voice-outbox-key"
    private let deviceIdentityAccount = "device-identity"

    func saveDeviceIdentityData(_ data: Data) throws {
        try save(data, account: deviceIdentityAccount)
    }

    func loadDeviceIdentityData() -> Data? {
        load(account: deviceIdentityAccount)
    }

    func saveSDKToken(_ token: String) throws {
        try save(Data(token.utf8), account: sdkTokenAccount)
    }

    func loadSDKToken() -> String? {
        load(account: sdkTokenAccount).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static let pairingLock = NSLock()

    func saveDeviceCredentials(_ credentials: DeviceCredentials) throws {
        Self.pairingLock.lock()
        defer { Self.pairingLock.unlock() }
        try writeCredentials(credentials)
    }

    /// Serialize the compare and write with provisioning and forget, across store instances.
    func replaceCredentials(_ expected: DeviceCredentials, with replacement: DeviceCredentials) throws -> Bool {
        Self.pairingLock.lock()
        defer { Self.pairingLock.unlock() }
        guard loadDeviceCredentials() == expected else { return false }
        try writeCredentials(replacement)
        return true
    }

    private func writeCredentials(_ credentials: DeviceCredentials) throws {
        guard let data = try? JSONEncoder().encode(credentials) else {
            throw CredentialStoreError.encoding
        }
        try save(data, account: deviceCredentialsAccount)
    }

    func loadDeviceCredentials() -> DeviceCredentials? {
        guard let data = load(account: deviceCredentialsAccount) else { return nil }
        return try? JSONDecoder().decode(DeviceCredentials.self, from: data)
    }

    func loadOrCreateVoiceOutboxKey() throws -> Data {
        if let key = load(account: voiceOutboxKeyAccount) {
            guard key.count == 32 else { throw CredentialStoreError.encoding }
            return key
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CredentialStoreError.encoding
        }
        let key = Data(bytes)
        try save(key, account: voiceOutboxKeyAccount)
        return key
    }

    func clearPairing() throws {
        Self.pairingLock.lock()
        defer { Self.pairingLock.unlock() }
        let status = SecItemDelete(baseQuery(account: deviceCredentialsAccount) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    /// Removes the SDK token and the pairing. Used when the app has been installed again.
    func clearAll() {
        Self.pairingLock.lock()
        defer { Self.pairingLock.unlock() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func save(_ data: Data, account: String) throws {
        let query = baseQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound { throw CredentialStoreError.keychain(updateStatus) }

        var insert = query
        attributes.forEach { insert[$0.key] = $0.value }
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw CredentialStoreError.keychain(addStatus) }
    }

    private func load(account: String) -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

#if os(iOS)
enum MuseVoiceOutboxStoreError: Error {
    case unavailable
    case invalidArchive
    case wrongOwner
}

/// Stores voice recordings only as authenticated ciphertext, with the key held in ThisDeviceOnly
/// Keychain storage. A send left in flight by process termination is recovered as uncertain.
final class MuseVoiceOutboxStore {
    private static let maxArchiveBytes = 12 * 1024 * 1024
    private let pairingID: String
    private let lock = NSLock()
    private var archiveURL: URL?
    private var encryptionKey: SymmetricKey?
    private var outbox: MuseVoiceOutbox?
    private var initializationError: Error?

    init(pairingID: String, credentialStore: CredentialStore, fileURL: URL? = nil, keyData: Data? = nil) {
        self.pairingID = pairingID
        do {
            let url: URL
            if let fileURL {
                url = fileURL
            } else {
                guard let supportDirectory = FileManager.default.urls(
                    for: .applicationSupportDirectory, in: .userDomainMask
                ).first else {
                    throw MuseVoiceOutboxStoreError.unavailable
                }
                url = supportDirectory
                    .appendingPathComponent("MuseVoiceOutbox", isDirectory: true)
                    .appendingPathComponent("outbox.bin", isDirectory: false)
            }
            archiveURL = url
            let rawKey: Data
            if let keyData {
                rawKey = keyData
            } else {
                rawKey = try credentialStore.loadOrCreateVoiceOutboxKey()
            }
            guard rawKey.count == 32 else { throw MuseVoiceOutboxStoreError.unavailable }
            let key = SymmetricKey(data: rawKey)
            encryptionKey = key

            if FileManager.default.fileExists(atPath: url.path) {
                let ciphertext = try Data(contentsOf: url, options: .mappedIfSafe)
                guard ciphertext.count <= Self.maxArchiveBytes,
                      let sealedBox = try? AES.GCM.SealedBox(combined: ciphertext),
                      let plaintext = try? AES.GCM.open(sealedBox, using: key),
                      var restored = try? JSONDecoder().decode(MuseVoiceOutbox.self, from: plaintext) else {
                    throw MuseVoiceOutboxStoreError.invalidArchive
                }
                guard restored.pairingID == pairingID else { throw MuseVoiceOutboxStoreError.wrongOwner }
                let recovered = restored.recoverInterruptedSends()
                outbox = restored
                if recovered { try persist(restored) }
            } else {
                outbox = MuseVoiceOutbox(pairingID: pairingID)
            }
        } catch {
            initializationError = error
        }
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return outbox != nil
    }

    func snapshot() throws -> MuseVoiceOutbox {
        lock.lock()
        defer { lock.unlock() }
        guard let outbox else { throw initializationError ?? MuseVoiceOutboxStoreError.unavailable }
        return outbox
    }

    @discardableResult
    func enqueue(chatID: String, wav: Data, durationSeconds: Int) throws -> UUID {
        try update { try $0.enqueue(chatID: chatID, wav: wav, durationSeconds: durationSeconds) }
    }

    func begin(id: UUID) throws -> MuseVoiceOutbox.Entry {
        try update { try $0.begin(id: id, pairingID: pairingID) }
    }

    func finish(id: UUID, acknowledged: Bool) throws {
        try update { $0.finish(id: id, acknowledged: acknowledged) }
    }

    func remove(id: UUID) throws {
        try update { try $0.remove(id: id) }
    }

    func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        guard let archiveURL, encryptionKey != nil else {
            throw initializationError ?? MuseVoiceOutboxStoreError.unavailable
        }
        if FileManager.default.fileExists(atPath: archiveURL.path) {
            try FileManager.default.removeItem(at: archiveURL)
        }
        outbox = MuseVoiceOutbox(pairingID: pairingID)
        initializationError = nil
    }

    private func update<T>(_ body: (inout MuseVoiceOutbox) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard var updated = outbox else {
            throw initializationError ?? MuseVoiceOutboxStoreError.unavailable
        }
        let result = try body(&updated)
        try persist(updated)
        outbox = updated
        return result
    }

    private func persist(_ outbox: MuseVoiceOutbox) throws {
        guard let archiveURL, let encryptionKey else {
            throw MuseVoiceOutboxStoreError.unavailable
        }
        let plaintext = try JSONEncoder().encode(outbox)
        let sealedBox = try AES.GCM.seal(plaintext, using: encryptionKey)
        guard let ciphertext = sealedBox.combined, ciphertext.count <= Self.maxArchiveBytes else {
            throw MuseVoiceOutboxStoreError.unavailable
        }
        let directory = archiveURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        try ciphertext.write(to: archiveURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUnlessOpen],
            ofItemAtPath: archiveURL.path
        )
    }
}
#endif



/// One-shot import of a pairing created by the Linux Gadget SDK.
///
/// The user stages `Documents/muse-pairing-import.json` through Files/file sharing:
/// `{ "identity": { "mac": "..." }, "pairing": { ...pairing.json... },
///    "sdk_token": "..." }`.
/// This runs before the device identity is loaded, so the imported identity and
/// credentials become the app's pairing atomically enough for a retry: the staged
/// file is removed only after every Keychain/defaults write has been verified, and
/// a malformed file is left in place untouched. Secret values are never logged.
enum StagedPairingImport {
    static let fileName = "muse-pairing-import.json"
    private static let identityDefaultsKey = "MuseGadgetLegacy.deviceIdentity.v1"
    private static let sdkTokenPattern = try! NSRegularExpression(
        pattern: #"^mgst_[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$"#
    )

    private struct ImportFile: Decodable {
        struct Identity: Decodable { let mac: String }
        struct Pairing: Decodable {
            let accessToken: String
            let refreshToken: String
            let username: String
            let apiURL: String
            let apiURLV2: String
            let noiseHost: String
            let accessTokenSavedAt: Double?
            let nodeID: String
            let preferredVMID: String?

            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case refreshToken = "refresh_token"
                case username
                case apiURL = "api_url"
                case apiURLV2 = "api_url_v2"
                case noiseHost = "noise_host"
                case accessTokenSavedAt = "access_token_saved_at"
                case nodeID = "node_id"
                case preferredVMID = "preferred_vm_id"
            }
        }
        let identity: Identity
        let pairing: Pairing
        let sdkToken: String?

        enum CodingKeys: String, CodingKey {
            case identity, pairing
            case sdkToken = "sdk_token"
        }
    }

    struct Parsed {
        let identity: DeviceIdentity
        let credentials: DeviceCredentials
        let sdkToken: String?
    }

    static func parse(_ data: Data) -> Parsed? {
        guard let file = try? JSONDecoder().decode(ImportFile.self, from: data) else { return nil }
        let mac = file.identity.mac.lowercased()
        guard mac.range(
            of: #"^[0-9a-f]{2}(:[0-9a-f]{2}){5}$"#,
            options: .regularExpression
        ) != nil else { return nil }
        let suffix = String(mac.replacingOccurrences(of: ":", with: "").suffix(6))
        let pairing = file.pairing
        guard pairing.nodeID == "gadget-\(suffix)",
              !pairing.accessToken.isEmpty,
              !pairing.refreshToken.isEmpty,
              !pairing.noiseHost.isEmpty,
              pairing.apiURL.isEmpty || pairing.apiURL.hasPrefix("https://"),
              pairing.apiURLV2.isEmpty || pairing.apiURLV2.hasPrefix("https://")
        else { return nil }

        var sdkToken: String?
        if let rawToken = file.sdkToken {
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let range = NSRange(token.startIndex..<token.endIndex, in: token)
            guard sdkTokenPattern.firstMatch(in: token, range: range)?.range == range else {
                return nil
            }
            sdkToken = token
        }

        let preferredVMID = pairing.preferredVMID.flatMap { value -> String? in
            guard !value.isEmpty, value.count <= 64,
                  value.allSatisfy({ ("!"..."~").contains($0) }) else { return nil }
            return value
        } ?? ""
        let savedAt = pairing.accessTokenSavedAt.flatMap { stamp -> Date? in
            guard stamp > 0, stamp.isFinite else { return nil }
            return Date(timeIntervalSince1970: stamp)
        } ?? Date()

        return Parsed(
            identity: DeviceIdentity(mac: mac, nodeID: pairing.nodeID),
            credentials: DeviceCredentials(
                accessToken: pairing.accessToken,
                refreshToken: pairing.refreshToken,
                username: pairing.username,
                apiURL: pairing.apiURL,
                apiURLV2: pairing.apiURLV2,
                noiseHost: pairing.noiseHost,
                savedAt: savedAt,
                preferredVMID: preferredVMID
            ),
            sdkToken: sdkToken
        )
    }

    @discardableResult
    static func runIfPresent(
        credentialStore: CredentialStore,
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let documents = fileManager.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first else { return false }
        let file = documents.appendingPathComponent(fileName, isDirectory: false)
        guard let data = try? Data(contentsOf: file),
              let parsed = parse(data),
              let identityData = try? JSONEncoder().encode(parsed.identity)
        else { return false }

        do {
            if let sdkToken = parsed.sdkToken {
                try credentialStore.saveSDKToken(sdkToken)
                guard credentialStore.loadSDKToken() == sdkToken else { return false }
            }
            try credentialStore.saveDeviceCredentials(parsed.credentials)
            guard credentialStore.loadDeviceCredentials() == parsed.credentials else { return false }
            try credentialStore.saveDeviceIdentityData(identityData)
            guard credentialStore.loadDeviceIdentityData() == identityData else { return false }
            defaults.set(identityData, forKey: identityDefaultsKey)
            if let backupURL = DeviceIdentityStore.defaultBackupURL() {
                try? fileManager.createDirectory(
                    at: backupURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? identityData.write(
                    to: backupURL,
                    options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                )
            }
        } catch {
            // Keep the staged file so the import can be retried on the next launch.
            return false
        }

        // The staged file holds live credentials. Remove it before returning so a
        // later launch can never re-import stale tokens over rotated ones.
        do {
            try fileManager.removeItem(at: file)
        } catch {
            try? Data().write(to: file, options: .atomic)
            try? fileManager.removeItem(at: file)
        }
        return true
    }
}

/// iOS keeps Keychain items after the app is deleted, while UserDefaults and files go with it.
/// Without this, a reinstalled app would find the old SDK token and pairing, skip the first
/// setup steps and mix the old pairing with a new device identity.
enum FreshInstallReset {
    static let markerKey = "MuseGadgetLegacy.installMarker.v1"
    /// Written by every version since the first build, so its presence means an update.
    static let identityKey = "MuseGadgetLegacy.deviceIdentity.v1"

    /// Returns true when the Keychain was cleared. Must run before the device identity is created.
    @discardableResult
    static func runIfNeeded(defaults: UserDefaults = .standard, clearKeychain: () -> Void) -> Bool {
        guard !defaults.bool(forKey: markerKey) else { return false }
        defaults.set(true, forKey: markerKey)
        // An update from a version without the marker keeps everything it had.
        guard defaults.object(forKey: identityKey) == nil else { return false }
        clearKeychain()
        return true
    }
}

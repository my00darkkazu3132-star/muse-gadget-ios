import XCTest
@testable import MuseGadgetLegacy

final class CredentialRotationTests: XCTestCase {
    func testForgetStopsRuntimeAndClearsOutboxBeforeCredentials() throws {
        var events: [String] = []
        let lifecycle = PairingLifecycleCoordinator(
            stopRuntime: { events.append("stop") },
            clearOutbox: { events.append("outbox") },
            removeCredentials: { events.append("credentials") }
        )
        try lifecycle.forget()
        XCTAssertEqual(events, ["stop", "outbox", "credentials"])
    }

    func testOutboxFailurePreservesCredentialsForRetry() {
        var removed = false
        let lifecycle = PairingLifecycleCoordinator(
            stopRuntime: {},
            clearOutbox: { throw NSError(domain: "Test", code: 1) },
            removeCredentials: { removed = true }
        )
        XCTAssertThrowsError(try lifecycle.forget())
        XCTAssertFalse(removed)
    }

    func testTokenRotationPreservesProvisioningMetadata() {
        let originalSavedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let rotatedSavedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let current = DeviceCredentials(
            accessToken: "old-access",
            refreshToken: "old-refresh",
            username: "paired-user",
            apiURL: "https://legacy.example.test",
            apiURLV2: "https://api.example.test",
            noiseHost: "noise.example.test",
            savedAt: originalSavedAt,
            preferredVMID: "vm-selected-during-pairing"
        )

        let rotated = current.rotatingTokens(
            accessToken: "new-access",
            refreshToken: "new-refresh",
            savedAt: rotatedSavedAt
        )

        XCTAssertEqual(rotated.accessToken, "new-access")
        XCTAssertEqual(rotated.refreshToken, "new-refresh")
        XCTAssertEqual(rotated.savedAt, rotatedSavedAt)
        XCTAssertEqual(rotated.username, current.username)
        XCTAssertEqual(rotated.apiURL, current.apiURL)
        XCTAssertEqual(rotated.apiURLV2, current.apiURLV2)
        XCTAssertEqual(rotated.noiseHost, current.noiseHost)
        XCTAssertEqual(rotated.preferredVMID, current.preferredVMID)
    }

    func testInterruptedRotationSurvivesReloadAndNewPairClearsMarker() throws {
        let now = Date()
        var pair = DeviceCredentials(accessToken: "a", refreshToken: "r", username: "test",
                                     apiURL: "", apiURLV2: "", noiseHost: "", savedAt: now)
        let legacy = try JSONEncoder().encode(pair)
        XCTAssertNil(try JSONDecoder().decode(DeviceCredentials.self, from: legacy).rotationStartedAt)
        pair.rotationStartedAt = now
        let loaded = try JSONDecoder().decode(DeviceCredentials.self, from: JSONEncoder().encode(pair))
        XCTAssertEqual(pair, loaded)
        XCTAssertFalse(loaded.canRotate(at: now.addingTimeInterval(299)))
        XCTAssertTrue(loaded.canRotate(at: now.addingTimeInterval(300)))
        XCTAssertNil(loaded.rotatingTokens(accessToken: "b", refreshToken: "s").rotationStartedAt)
    }

    func testAmbiguousRefreshIncludesTruncatedSuccessAndLostResponse() {
        for status in [200, 204, 500, 502, 504] {
            XCTAssertTrue(MuseRuntime.mayHaveRotated(MuseAPIError.server(status)))
        }
        XCTAssertTrue(MuseRuntime.mayHaveRotated(URLError(.networkConnectionLost)))
        XCTAssertFalse(MuseRuntime.mayHaveRotated(MuseAPIError.server(503)))
        XCTAssertFalse(MuseRuntime.mayHaveRotated(MuseAPIError.unauthorized))
    }

    func testLateRotationCannotReplaceNewPairingOrUndoForget() throws {
        let store = CredentialStore(service: "test.rotation." + UUID().uuidString)
        defer { try? store.clearPairing() }
        let old = DeviceCredentials(accessToken: "a", refreshToken: "r", username: "test",
                                    apiURL: "", apiURLV2: "", noiseHost: "", savedAt: Date())
        try store.saveDeviceCredentials(old)
        var marked = old
        marked.rotationStartedAt = Date()
        XCTAssertTrue(try store.replaceCredentials(old, with: marked))
        XCTAssertFalse(try store.replaceCredentials(old, with: marked))
        let rotated = old.rotatingTokens(accessToken: "b", refreshToken: "s")
        let new = old.rotatingTokens(accessToken: "c", refreshToken: "t")
        try store.saveDeviceCredentials(new)
        XCTAssertFalse(try store.replaceCredentials(marked, with: rotated))
        XCTAssertTrue(store.loadDeviceCredentials() == new)
        try store.clearPairing()
        XCTAssertFalse(try store.replaceCredentials(marked, with: rotated))
        XCTAssertNil(store.loadDeviceCredentials())
    }

    func testStagedPairingImportParsesLinuxState() throws {
        let json = """
        {
          "identity": {"mac": "02:11:22:33:44:55"},
          "pairing": {
            "access_token": "access", "refresh_token": "refresh",
            "username": "paired-user", "api_url": "https://legacy.example.test",
            "api_url_v2": "https://api.example.test", "noise_host": "noise.example.test",
            "access_token_saved_at": 1700000000, "node_id": "gadget-334455",
            "preferred_vm_id": "vm-selected-during-pairing"
          }
        }
        """
        let parsed = try XCTUnwrap(StagedPairingImport.parse(Data(json.utf8)))
        XCTAssertEqual(parsed.identity.mac, "02:11:22:33:44:55")
        XCTAssertEqual(parsed.identity.nodeID, "gadget-334455")
        XCTAssertEqual(parsed.credentials.accessToken, "access")
        XCTAssertEqual(parsed.credentials.refreshToken, "refresh")
        XCTAssertEqual(parsed.credentials.apiURLV2, "https://api.example.test")
        XCTAssertEqual(parsed.credentials.savedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(parsed.credentials.preferredVMID, "vm-selected-during-pairing")
        XCTAssertNil(parsed.sdkToken)
    }

    func testStagedPairingImportRejectsMismatchedNodeID() {
        let json = """
        {"identity":{"mac":"02:11:22:33:44:55"},
         "pairing":{"access_token":"a","refresh_token":"r","username":"u",
                    "api_url":"","api_url_v2":"","noise_host":"noise.example.test",
                    "node_id":"gadget-999999"}}
        """
        XCTAssertNil(StagedPairingImport.parse(Data(json.utf8)))
    }
}
// Re-trigger IPA build (macos-15 runner retry, 2026-12-18).

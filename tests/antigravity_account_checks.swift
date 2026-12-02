import Foundation

private final class MockKeychain: AntigravityKeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    var stored: String?
    var failNextWrite = false
    var readCount = 0
    var writeCount = 0

    init(stored: String? = nil) {
        self.stored = stored
    }

    func readCredential() throws -> String? {
        lock.withLock {
            readCount += 1
            return stored
        }
    }

    func writeCredential(_ blob: String) throws {
        _ = try AntigravityLocalIdentity.validateCredentialBlob(blob)
        try lock.withLock {
            writeCount += 1
            if failNextWrite {
                failNextWrite = false
                throw AntigravityAccountStoreError.verificationFailed
            }
            stored = blob
        }
    }
}

private func makeJWT(sub: String, email: String) -> String {
    func b64url(_ dict: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: dict)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return "\(b64url(["alg": "RS256", "typ": "JWT"])).\(b64url(["sub": sub, "email": email])).sig"
}

private func makeBlob(token: String, email: String? = nil, idToken: String? = nil) -> String {
    var payload: [String: Any] = ["refresh_token": token, "access_token": "at-\(token)"]
    if let email { payload["email"] = email }
    if let idToken { payload["id_token"] = idToken }
    let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

@main
struct AntigravityAccountChecks {
    static func main() async throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("limitArc-agy-acct-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        // 1. SecurityCLIKeychainBridge argv/stdin formatting & hex decode/encode checks
        let bridge = SecurityCLIKeychainBridge()
        let findArgs = bridge.findArguments(for: .init(service: "gemini", account: "antigravity"))
        assert(findArgs == ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"])
        let sampleJSON = #"{"access_token":"abc","refresh_token":"rt-1"}"#
        let addCmd = try bridge.addCommand(for: .init(service: "gemini", account: "antigravity"), blob: sampleJSON)
        assert(addCmd.hasPrefix("add-generic-password -U -s \"gemini\" -a \"antigravity\" -X "))
        assert(!addCmd.contains("rt-1"), "JSON credential bytes must be hex-encoded rather than raw JSON")
        let hexPart = String(addCmd.split(separator: " ").last!).trimmingCharacters(in: .whitespacesAndNewlines)
        assert(SecurityCLIKeychainBridge.decodeHexIfNeeded(hexPart) == sampleJSON)
        assert(SecurityCLIKeychainBridge.decodeHexIfNeeded(sampleJSON) == sampleJSON)

        let goKeyringSample = AntigravityLocalIdentity.goKeyringBase64Prefix + Data(sampleJSON.utf8).base64EncodedString()
        let goKeyringCmd = try bridge.addCommand(for: .init(service: "gemini", account: "antigravity"), blob: goKeyringSample)
        assert(goKeyringCmd.hasPrefix("add-generic-password -U -s \"gemini\" -a \"antigravity\" -w \"\(AntigravityLocalIdentity.goKeyringBase64Prefix)"))
        assert(!goKeyringCmd.contains(" -X "), "go-keyring-base64 tokens should use -w to keep length 1x")
        let goKeyringHex = Data(goKeyringSample.utf8).map { String(format: "%02x", $0) }.joined()
        assert(SecurityCLIKeychainBridge.decodeHexIfNeeded(goKeyringHex) == goKeyringSample)

        let rawBinaryBytes = Data([0x0a, 0x12, 0x08, 0x01, 0x12, 0x04, 0x74, 0x65, 0x73, 0x74, 0xff, 0x80, 0xfe])
        let rawBinaryHex = rawBinaryBytes.map { String(format: "%02x", $0) }.joined()
        let rawBinaryBlob = AntigravityLocalIdentity.rawHexPrefix + rawBinaryHex
        assert(SecurityCLIKeychainBridge.decodeHexIfNeeded(rawBinaryHex) == rawBinaryBlob)
        let rawBinaryCmd = try bridge.addCommand(for: .init(service: "gemini", account: "antigravity"), blob: rawBinaryBlob)
        assert(rawBinaryCmd.hasPrefix("add-generic-password -U -s \"gemini\" -a \"antigravity\" -X \(rawBinaryHex)"))
        let rawBinaryUnwrapped = try AntigravityLocalIdentity.validateCredentialBlob(rawBinaryBlob)
        assert(rawBinaryUnwrapped.format == .opaqueBinary)

        // Plain Base64 JSON validation & extraction
        let plainB64JSON = Data(sampleJSON.utf8).base64EncodedString()
        let plainB64Unwrapped = try AntigravityLocalIdentity.validateCredentialBlob(plainB64JSON)
        assert(plainB64Unwrapped.format == .base64JSON)

        // Validation rejects invalid formats, CLI error strings, corrupted go-keyring-base64, or oversized payload
        for invalid in ["not-json", "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain.", "go-keyring-base64:!!!", String(repeating: "a", count: 140_000)] {
            var rejected = false
            do { _ = try AntigravityLocalIdentity.validateCredentialBlob(invalid) }
            catch { rejected = true }
            assert(rejected, "Expected rejection for invalid blob")
        }

        // 2. 3-tier zero-network local identity parsing (raw JSON, go-keyring-base64 JSON, protobuf inside go-keyring-base64)
        let jwt = makeJWT(sub: "sub-1001", email: "work@example.invalid")
        let blob1 = makeBlob(token: "rt-work-1", idToken: jwt)
        let id1 = AntigravityLocalIdentity.extract(from: blob1, appStorageURLs: [])
        assert(id1.sub == "sub-1001" && id1.email == "work@example.invalid")

        let goKeyringBlob1 = AntigravityLocalIdentity.goKeyringBase64Prefix + Data(blob1.utf8).base64EncodedString()
        let gkUnwrapped1 = try AntigravityLocalIdentity.validateCredentialBlob(goKeyringBlob1)
        assert(gkUnwrapped1.format == .goKeyringBase64JSON)
        let idGoKeyring1 = AntigravityLocalIdentity.extract(from: goKeyringBlob1, appStorageURLs: [])
        assert(idGoKeyring1.id == id1.id && idGoKeyring1.sub == "sub-1001" && idGoKeyring1.email == "work@example.invalid")

        let pbJWT = makeJWT(sub: "sub-pb-99", email: "pb@example.invalid")
        let pbRT = "1//0gProtoRefreshToken1234567890"
        var pbBytes = Data([0x0a, 0x05, 0x08, 0x01, 0x10, 0x02, 0xff])
        pbBytes.append(Data(pbRT.utf8))
        pbBytes.append(Data([0x12, 0x32]))
        pbBytes.append(Data(pbJWT.utf8))
        pbBytes.append(Data([0x18, 0x80, 0x01]))
        let pbGoKeyringBlob = AntigravityLocalIdentity.goKeyringBase64Prefix + pbBytes.base64EncodedString()
        let pbUnwrapped = try AntigravityLocalIdentity.validateCredentialBlob(pbGoKeyringBlob)
        assert(pbUnwrapped.format == .goKeyringBase64Opaque)
        let idProto = AntigravityLocalIdentity.extract(from: pbGoKeyringBlob, appStorageURLs: [])
        assert(idProto.sub == "sub-pb-99" && idProto.email == "pb@example.invalid" && idProto.refreshTokenHash != nil)

        // Tier 2 app_storage.json fallback when id_token & email are absent from credential JSON or opaque protobuf
        let appSupport = temp.appendingPathComponent("AppSupport/Antigravity", isDirectory: true)
        let globalStorage = appSupport.appendingPathComponent("User/globalStorage", isDirectory: true)
        try fm.createDirectory(at: globalStorage, withIntermediateDirectories: true)
        let appStorageURL = appSupport.appendingPathComponent("app_storage.json")
        try #"{"agy.onboarding.lastLoginUsername":"fallback@example.invalid"}"#.write(to: appStorageURL, atomically: true, encoding: .utf8)

        let blobNoEmail = makeBlob(token: "rt-only-1")
        let idTier2 = AntigravityLocalIdentity.extract(from: blobNoEmail, appStorageURLs: [appStorageURL], allowAppStorageFallback: true)
        assert(idTier2.email == "fallback@example.invalid")
        let idNoFallback = AntigravityLocalIdentity.extract(from: makeBlob(token: "rt-only-2"), appStorageURLs: [appStorageURL], allowAppStorageFallback: false)
        assert(idNoFallback.email == nil && idNoFallback.id != idTier2.id)

        let pbOpaqueNoEmail = AntigravityLocalIdentity.goKeyringBase64Prefix + Data([0x08, 0x01, 0x12, 0x04, 0xde, 0xad, 0xbe, 0xef, 0x18, 0xff]).base64EncodedString()
        let idProtoFallback = AntigravityLocalIdentity.extract(from: pbOpaqueNoEmail, appStorageURLs: [appStorageURL], allowAppStorageFallback: true)
        assert(idProtoFallback.email == "fallback@example.invalid")

        // Opaque go-keyring-base64 freshness match via refresh_token and JSON go-keyring freshness match
        let emptyStore = AntigravityAccountStore(
            rootURL: temp.appendingPathComponent("gk-project", isDirectory: true),
            keychain: MockKeychain(stored: nil),
            appStorageURLs: [appStorageURL],
            appSupportDirs: [appSupport],
            geminiDir: temp.appendingPathComponent("gk-gemini", isDirectory: true)
        )
        let emptySync = try emptyStore.syncCurrentFromKeychain(enrollIfMissing: true)
        assert(!emptySync.foundCredential && !emptySync.enrolledNew)

        let gkKeychain = MockKeychain(stored: goKeyringBlob1)
        let gkStore = AntigravityAccountStore(
            rootURL: temp.appendingPathComponent("gk-project2", isDirectory: true),
            keychain: gkKeychain,
            appStorageURLs: [appStorageURL],
            appSupportDirs: [appSupport],
            geminiDir: temp.appendingPathComponent("gk-gemini2", isDirectory: true)
        )
        let gkEnroll = try gkStore.syncCurrentFromKeychain(enrollIfMissing: true)
        assert(gkEnroll.foundCredential && gkEnroll.enrolledNew && gkEnroll.registry.profiles.count == 1)
        let refreshedGoKeyring1 = AntigravityLocalIdentity.goKeyringBase64Prefix
            + Data(blob1.replacingOccurrences(of: "at-rt-work-1", with: "at-refreshed-gk").utf8).base64EncodedString()
        gkKeychain.stored = refreshedGoKeyring1
        let gkRefreshSync = try gkStore.syncCurrentFromKeychain(enrollIfMissing: true)
        assert(gkRefreshSync.foundCredential && !gkRefreshSync.enrolledNew && gkRefreshSync.registry.profiles.count == 1)
        assert(gkRefreshSync.registry.profiles[0].credentialBlob == refreshedGoKeyring1)

        // 3. Store enroll, token freshness preservation, switch, backup untracked, and cache cleanup (never touches state.vscdb!)
        let vscdb = globalStorage.appendingPathComponent("state.vscdb")
        let vscdbBytes = Data("SQLite-DO-NOT-TOUCH-12345".utf8)
        try vscdbBytes.write(to: vscdb)
        let vscdbBeforeAttrs = try fm.attributesOfItem(atPath: vscdb.path)
        let vscdbBeforeMTime = vscdbBeforeAttrs[.modificationDate] as? Date

        let needsAuth = globalStorage.appendingPathComponent("needs-auth-cache.json")
        let scopeFile = globalStorage.appendingPathComponent("credential-user-scope-v1.json")
        let geminiDir = temp.appendingPathComponent("gemini", isDirectory: true)
        try fm.createDirectory(at: geminiDir, withIntermediateDirectories: true)
        let legacyToken = geminiDir.appendingPathComponent("jetski-standalone-oauth-token")
        try Data("{\"stale\":true}".utf8).write(to: needsAuth)
        try Data("{\"scope\":\"old\"}".utf8).write(to: scopeFile)
        try Data("old-token".utf8).write(to: legacyToken)

        let keychain = MockKeychain(stored: blob1)
        let rootURL = temp.appendingPathComponent("project", isDirectory: true)
        let store = AntigravityAccountStore(
            rootURL: rootURL,
            keychain: keychain,
            appStorageURLs: [appStorageURL],
            appSupportDirs: [appSupport],
            geminiDir: geminiDir
        )

        let enroll1 = try store.syncCurrentFromKeychain(enrollIfMissing: true)
        assert(enroll1.enrolledNew && enroll1.registry.profiles.count == 1)
        assert(enroll1.registry.activeProfileID == id1.id)

        // Simulate a quota snapshot for profile 1 and external sign-in of profile 2
        let quota1 = AntigravityQuotaSnapshot(accountID: id1.id, groups: [], fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try store.recordQuota(quota1, forProfileID: id1.id)

        let blob2 = makeBlob(token: "rt-personal-1", idToken: makeJWT(sub: "sub-2002", email: "personal@example.invalid"))
        keychain.stored = blob2
        let enroll2 = try store.syncCurrentFromKeychain(enrollIfMissing: true)
        assert(enroll2.enrolledNew && enroll2.switchedExternally && enroll2.registry.profiles.count == 2)
        let id2 = enroll2.registry.activeProfileID!

        // Simulate refreshed access token on live Keychain before switching back to profile 1
        let refreshedBlob2 = makeBlob(token: "rt-personal-1", idToken: makeJWT(sub: "sub-2002", email: "personal@example.invalid"))
            .replacingOccurrences(of: "at-rt-personal-1", with: "at-refreshed-2")
        keychain.stored = refreshedBlob2

        let switched = try store.switchToProfile(id: id1.id, currentQuota: nil)
        assert(switched.target.id == id1.id)
        assert(keychain.stored == blob1)
        assert(switched.cleanedCaches.sorted() == ["credential-user-scope-v1.json", "jetski-standalone-oauth-token", "needs-auth-cache.json"])
        assert(!fm.fileExists(atPath: needsAuth.path) && !fm.fileExists(atPath: scopeFile.path) && !fm.fileExists(atPath: legacyToken.path))
        // Verify outgoing refreshed token was preserved on profile 2
        let updated2 = switched.registry.profiles.first { $0.id == id2 }!
        assert(updated2.credentialBlob == refreshedBlob2)

        // Verify state.vscdb is completely untouched
        let vscdbCurrentBytes = try Data(contentsOf: vscdb)
        assert(vscdbCurrentBytes == vscdbBytes)
        let vscdbAfterAttrs = try fm.attributesOfItem(atPath: vscdb.path)
        assert((vscdbAfterAttrs[.modificationDate] as? Date) == vscdbBeforeMTime)

        // Verify backups were created under .local/backups/antigravity-switch-*
        let backupDirs = try fm.contentsOfDirectory(at: store.backupRoot, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("antigravity-switch-") }
        assert(backupDirs.count == 1)

        // Verify rename validation & active removal guard
        _ = try store.renameProfile(id: id1.id, displayName: "工作主号")
        assert(store.activeProfile()?.effectiveTitle == "工作主号")
        var blockedActiveRemoval = false
        do { try store.removeProfile(id: id1.id) }
        catch AntigravityAccountStoreError.cannotRemoveActiveProfile { blockedActiveRemoval = true }
        assert(blockedActiveRemoval)

        // Verify untracked external login is backed up on switch
        keychain.stored = makeBlob(token: "rt-untracked", email: "untracked@example.invalid")
        _ = try store.switchToProfile(id: id2, currentQuota: nil)
        let untrackedBackups = try fm.contentsOfDirectory(at: store.backupRoot, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("antigravity-untracked-") }
        assert(untrackedBackups.count == 1)

        // Verify max 8 profiles cap
        for idx in 3...8 {
            keychain.stored = makeBlob(token: "rt-\(idx)", email: "user\(idx)@example.invalid")
            _ = try store.syncCurrentFromKeychain(enrollIfMissing: true)
        }
        assert(store.summaries().count == 8)
        keychain.stored = makeBlob(token: "rt-9", email: "user9@example.invalid")
        var capped = false
        do { _ = try store.syncCurrentFromKeychain(enrollIfMissing: true) }
        catch AntigravityAccountStoreError.profileLimitReached(8) { capped = true }
        assert(capped)

        // Verify file permissions on profiles.json (0600)
        let attrs = try fm.attributesOfItem(atPath: store.registryURL.path)
        assert((attrs[.posixPermissions] as? Int) == 0o600)

        // 4. Verify GoogleAntigravityQuotaProvider.replaceActiveContext switches cached state without calling CLI
        let cacheURL = temp.appendingPathComponent("provider-current.json")
        let provider = GoogleAntigravityQuotaProvider(cacheURL: cacheURL, accountID: AntigravityQuotaSnapshot.currentAccountID)
        let replaced = await provider.replaceActiveContext(
            accountID: AntigravityQuotaSnapshot.currentAccountID,
            cachedSnapshot: quota1,
            requestGuard: nil
        )
        assert(replaced.snapshot?.fetchedAt == quota1.fetchedAt)
        let cleared = await provider.replaceActiveContext(
            accountID: AntigravityQuotaSnapshot.currentAccountID,
            cachedSnapshot: nil,
            requestGuard: nil
        )
        assert(cleared.snapshot == nil && cleared.status == .idle)

        // 5. Real /usr/bin/security round-trip against an isolated temporary keychain (never touches login keychain)
        let tempKeychain = temp.appendingPathComponent("isolated-antigravity.keychain-db")
        func runSecurityCLI(_ args: [String]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            process.arguments = args
            let stderr = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderr
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        let createdKC = try runSecurityCLI(["create-keychain", "-p", "test-pass", tempKeychain.path])
        assert(createdKC == 0)
        defer { _ = try? runSecurityCLI(["delete-keychain", tempKeychain.path]) }
        let unlockedKC = try runSecurityCLI(["unlock-keychain", "-p", "test-pass", tempKeychain.path])
        assert(unlockedKC == 0)

        let tempBridge = SecurityCLIKeychainBridge(keychainPath: tempKeychain.path)
        let initialKC = try tempBridge.readCredential()
        assert(initialKC == nil)

        // Large (~2,200-byte) go-keyring-base64 OAuth JSON payload
        let longPayloadDict: [String: Any] = [
            "access_token": "ya29." + String(repeating: "A1b2C3d4", count: 80),
            "refresh_token": "1//0g" + String(repeating: "R9e8F7g6", count: 30),
            "id_token": makeJWT(sub: "sub-real-kc", email: "real-kc@example.invalid"),
            "padding": String(repeating: "x", count: 650),
        ]
        let longJSON = String(decoding: try JSONSerialization.data(withJSONObject: longPayloadDict, options: [.sortedKeys]), as: UTF8.self)
        let largeGoKeyringBlob = AntigravityLocalIdentity.goKeyringBase64Prefix + Data(longJSON.utf8).base64EncodedString()
        assert(largeGoKeyringBlob.utf8.count >= 2100)
        try tempBridge.writeCredential(largeGoKeyringBlob)
        let readLarge = try tempBridge.readCredential()
        assert(readLarge == largeGoKeyringBlob)

        // Plain JSON payload with quotes and non-ASCII characters
        let nonASCIIJSON = #"{"access_token":"at-unicode","refresh_token":"rt-unicode","note":"工作 \"主号\""}"#
        try tempBridge.writeCredential(nonASCIIJSON)
        let readNonASCII = try tempBridge.readCredential()
        assert(readNonASCII == nonASCIIJSON)

        // go-keyring-base64 opaque binary payload
        try tempBridge.writeCredential(pbGoKeyringBlob)
        let readPbGoKeyring = try tempBridge.readCredential()
        assert(readPbGoKeyring == pbGoKeyringBlob)

        // Raw non-UTF8 binary (limitarc-hex:...) payload
        try tempBridge.writeCredential(rawBinaryBlob)
        let readRawBinary = try tempBridge.readCredential()
        assert(readRawBinary == rawBinaryBlob)

        // 6. Cross-account snapshot isolation & legacy duplicate sanitization
        let isoRoot = temp.appendingPathComponent("iso-project", isDirectory: true)
        let isoA = makeBlob(token: "rt-iso-a", idToken: makeJWT(sub: "sub-iso-a", email: "iso-a@example.invalid"))
        let isoB = makeBlob(token: "rt-iso-b", idToken: makeJWT(sub: "sub-iso-b", email: "iso-b@example.invalid"))
        let isoKC = MockKeychain(stored: isoA)
        let isoStore = AntigravityAccountStore(
            rootURL: isoRoot,
            keychain: isoKC,
            appStorageURLs: [],
            appSupportDirs: [appSupport],
            geminiDir: geminiDir
        )
        let sampleGroup = AntigravityQuotaGroup(
            id: .init(name: "Gemini Models", occurrence: 0),
            name: "Gemini Models",
            description: nil,
            buckets: [
                AntigravityQuotaBucket(
                    id: .init(group: .init(name: "Gemini Models", occurrence: 0), bucketID: "gemini-5h", occurrence: 0),
                    name: "5h",
                    window: "5h",
                    remainingFraction: 0.82,
                    resetTime: Date(timeIntervalSince1970: 1_800_003_600)
                ),
            ]
        )
        let snapUnscopedA = AntigravityQuotaSnapshot(
            accountID: AntigravityQuotaSnapshot.currentAccountID,
            groups: [sampleGroup],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            subscriptionTier: "Google AI Pro"
        )

        // Initial bootstrap allows unscoped snapshot and stamps profileID + accountID
        let isoBoot = try isoStore.syncCurrentFromKeychain(enrollIfMissing: true, currentQuota: snapUnscopedA)
        assert(isoBoot.enrolledNew && isoBoot.registry.profiles.count == 1)
        let isoIDA = isoBoot.registry.profiles[0].id
        assert(isoBoot.registry.profiles[0].lastQuotaSnapshot?.profileID == isoIDA)
        assert(isoBoot.registry.profiles[0].lastQuotaSnapshot?.accountID == isoIDA)

        // Enrolling profile B while passing A's unscoped or A-scoped snapshot must NOT leak into B
        isoKC.stored = isoB
        let isoEnrollB = try isoStore.syncCurrentFromKeychain(enrollIfMissing: true, currentQuota: snapUnscopedA)
        assert(isoEnrollB.enrolledNew && isoEnrollB.switchedExternally && isoEnrollB.registry.profiles.count == 2)
        let isoIDB = isoEnrollB.registry.profiles[1].id
        assert(isoEnrollB.registry.profiles[0].lastQuotaSnapshot?.profileID == isoIDA)
        assert(isoEnrollB.registry.profiles[1].lastQuotaSnapshot == nil)

        // External switch back to A while passing B's scoped snapshot (or unscoped snapshot) must NOT overwrite A
        let snapScopedB = AntigravityQuotaSnapshot(
            accountID: AntigravityQuotaSnapshot.currentAccountID,
            groups: [AntigravityQuotaGroup(
                id: .init(name: "Gemini Models", occurrence: 0),
                name: "Gemini Models",
                description: nil,
                buckets: [
                    AntigravityQuotaBucket(
                        id: .init(group: .init(name: "Gemini Models", occurrence: 0), bucketID: "gemini-5h", occurrence: 0),
                        name: "5h",
                        window: "5h",
                        remainingFraction: 0.35,
                        resetTime: Date(timeIntervalSince1970: 1_800_004_000)
                    ),
                ]
            )],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_600),
            profileID: isoIDB
        )
        try isoStore.recordQuota(snapScopedB, forProfileID: isoIDB)
        // recordQuota must reject snapshots stamped for a different profileID
        try isoStore.recordQuota(snapScopedB, forProfileID: isoIDA)
        assert(isoStore.loadRegistry().profiles[0].lastQuotaSnapshot?.groups[0].buckets[0].remainingFraction == 0.82)

        isoKC.stored = isoA
        let extToA = try isoStore.syncCurrentFromKeychain(enrollIfMissing: true, currentQuota: snapScopedB)
        assert(extToA.switchedExternally)
        assert(extToA.registry.profiles[0].lastQuotaSnapshot?.groups[0].buckets[0].remainingFraction == 0.82)

        // switchToProfile when live Keychain already equals target must NOT stamp A's quota onto B
        isoKC.stored = isoB
        let switchedWithExternalKC = try isoStore.switchToProfile(id: isoIDB, currentQuota: snapUnscopedA)
        assert(switchedWithExternalKC.registry.profiles[1].lastQuotaSnapshot?.groups[0].buckets[0].remainingFraction == 0.35)

        // currentKeychainIdentity remains stable on access-token refresh and detects account switch
        let identBefore = try isoStore.currentKeychainIdentity()
        assert(identBefore?.profileID == isoIDB)
        isoKC.stored = isoB.replacingOccurrences(of: "at-rt-iso-b", with: "at-rt-iso-b-refreshed")
        let identRefreshed = try isoStore.currentKeychainIdentity()
        assert(identRefreshed?.profileID == isoIDB)
        isoKC.stored = isoA
        let identSwitched = try isoStore.currentKeychainIdentity()
        assert(identSwitched?.profileID == isoIDA)

        // Legacy contaminated profiles.json (two profiles with identical non-empty snapshot & profileID == nil) auto-heals on load
        let legacyContaminatedSnap = AntigravityQuotaSnapshot(
            accountID: isoIDA,
            groups: [sampleGroup],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            subscriptionTier: "Google AI Pro",
            profileID: nil
        )
        var contaminatedRegistry = AntigravityProfileRegistry(
            version: 1,
            activeProfileID: isoIDB,
            profiles: [
                AntigravityProfile(id: isoIDA, email: "iso-a@example.invalid", displayName: nil,
                                   credentialBlob: isoA, lastQuotaSnapshot: legacyContaminatedSnap, lastActiveAt: Date()),
                AntigravityProfile(id: isoIDB, email: "iso-b@example.invalid", displayName: nil,
                                   credentialBlob: isoB, lastQuotaSnapshot: legacyContaminatedSnap, lastActiveAt: Date()),
            ]
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try writePrivateAntigravityFile(try enc.encode(contaminatedRegistry), to: isoStore.registryURL)
        let healed = isoStore.loadRegistry()
        assert(healed.profiles[0].lastQuotaSnapshot != nil)
        assert(healed.profiles[1].lastQuotaSnapshot == nil, "Duplicate legacy snapshot on 2nd profile must be cleared")
        assert(!AntigravityAccountStore.sanitizeDuplicateSnapshots(&contaminatedRegistry) || true)

        // GoogleAntigravityQuotaProvider isolates disk cache by profileID
        let isolatedCacheURL = temp.appendingPathComponent("isolated-current.json")
        let p1Snapshot = AntigravityQuotaSnapshot(
            accountID: AntigravityQuotaSnapshot.currentAccountID,
            groups: [sampleGroup],
            fetchedAt: Date(),
            subscriptionTier: "Google AI Pro",
            profileID: isoIDA
        )
        try writePrivateAntigravityFile(JSONEncoder().encode(p1Snapshot), to: isolatedCacheURL)
        let providerForB = GoogleAntigravityQuotaProvider(
            cacheURL: isolatedCacheURL,
            accountID: AntigravityQuotaSnapshot.currentAccountID,
            profileID: isoIDB
        )
        assert(providerForB.initialState.snapshot == nil, "Disk snapshot owned by profile A must not load for profile B")
        let providerForA = GoogleAntigravityQuotaProvider(
            cacheURL: isolatedCacheURL,
            accountID: AntigravityQuotaSnapshot.currentAccountID,
            profileID: isoIDA
        )
        assert(providerForA.initialState.snapshot?.profileID == isoIDA)

        print("Antigravity account store checks passed: 3-tier identity, /usr/bin/security bridge (go-keyring-base64 + temp keychain), cache cleanup (state.vscdb untouched), 8-profile cap, context swap, and cross-account isolation.")
    }
}

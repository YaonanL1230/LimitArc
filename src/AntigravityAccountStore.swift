import CryptoKit
import Foundation
import Security

struct AntigravityProfile: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var email: String?
    var displayName: String?
    var credentialBlob: String
    var lastQuotaSnapshot: AntigravityQuotaSnapshot?
    var lastActiveAt: Date?

    var effectiveTitle: String {
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty { return trimmed }
        if let email, !email.isEmpty {
            return email.split(separator: "@").first.map(String.init) ?? email
        }
        return "账号 \(String(id.prefix(6)))"
    }

    var credentialFingerprint: String {
        AntigravityLocalIdentity.sha256Hex(credentialBlob)
    }

    func summary(isCurrent: Bool) -> AntigravityProfileSummary {
        AntigravityProfileSummary(
            id: id,
            email: email,
            displayName: displayName,
            effectiveTitle: effectiveTitle,
            isCurrent: isCurrent,
            lastQuotaSnapshot: lastQuotaSnapshot,
            lastActiveAt: lastActiveAt
        )
    }
}

struct AntigravityProfileSummary: Equatable, Identifiable, Sendable {
    let id: String
    let email: String?
    let displayName: String?
    let effectiveTitle: String
    let isCurrent: Bool
    var lastQuotaSnapshot: AntigravityQuotaSnapshot?
    let lastActiveAt: Date?
}

struct AntigravityProfileRegistry: Codable, Equatable, Sendable {
    var version: Int = 1
    var activeProfileID: String?
    var activeLoginRevision: String?
    var profiles: [AntigravityProfile] = []

    var activeProfile: AntigravityProfile? {
        activeProfileID.flatMap { id in profiles.first { $0.id == id } }
    }

    var summaries: [AntigravityProfileSummary] {
        profiles.map { $0.summary(isCurrent: $0.id == activeProfileID) }
    }
}

extension AntigravityRequestGuard {
    private struct ProtectionRegistry: Decodable {
        struct Profile: Decodable {
            let id: String
            let lastQuotaSnapshot: AntigravityQuotaSnapshot?
            let lastActiveAt: Date?
        }
        let version: Int?
        let activeProfileID: String?
        let activeLoginRevision: String?
        let profiles: [Profile]
    }

    // Both executables resolve the same live login under the session lock.
    // Only the registry's identity metadata and Keychain item attributes are needed.
    static func activeSession(root: URL, keychain: AntigravityKeychainAccessing = SecurityCLIKeychainBridge()) -> Self {
        let directory = root.appendingPathComponent(Self.relativeDirectory)
        let current = Self(directory: directory, accountID: AntigravityQuotaSnapshot.currentAccountID)
        var live = current
        live.resolveActive = {
            let registry: ProtectionRegistry
            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let url = root.appendingPathComponent(".local/antigravity-accounts/profiles.json")
                registry = try decoder.decode(ProtectionRegistry.self, from: Data(contentsOf: url))
                guard (registry.version ?? 1) == 1 else { throw AntigravityQuotaError.protectionUnavailable }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return current
            } catch { throw AntigravityQuotaError.protectionUnavailable }
            guard let id = registry.activeProfileID else { return current }
            guard let active = registry.profiles.first(where: { $0.id == id }) else {
                throw AntigravityQuotaError.protectionUnavailable
            }
            let profile = Self(directory: directory, accountID: id)
            let cache = antigravityQuotaCacheURL(root: root, accountID: id)
            let reading = AntigravityQuotaCache(url: cache).load() ?? active.lastQuotaSnapshot
            let revision = keychain.quotaLoginRevision()
            var verified = revision != nil && (revision == registry.activeLoginRevision ||
                (reading?.profileID == id && reading?.loginRevision == revision))
            if !verified, registry.activeLoginRevision == nil, let reading, reading.profileID == id,
               let bridge = keychain as? SecurityCLIKeychainBridge {
                verified = bridge.quotaLoginRevision(unchangedSince: reading.fetchedAt) != nil
            }
            if verified {
                // Older wake helpers wrote refusals under "current". A refusal since
                // the last switch still applies until its cooldown or explicit recovery.
                if let until = try profile.rateLimitUntil(), until > Date() { return profile }
                if try current.hasProtection(since: active.lastActiveAt) { return current }
                return profile
            }
            if try profile.hasProtection() {
                var blocked = profile
                blocked.allowsRecovery = false
                return blocked
            }
            return current
        }
        return live
    }
}

enum AntigravityAccountStoreError: LocalizedError, Equatable, Sendable {
    case invalidCredential(String)
    case ambiguousIdentity
    case keychainReadFailed(String)
    case keychainWriteFailed(String)
    case verificationFailed
    case profileLimitReached(Int)
    case profileNotFound
    case cannotRemoveActiveProfile
    case invalidDisplayName(String)
    case persistenceFailed(String)
    case sessionBusy
    case registryReadFailed
    case rollbackFailed(String)

    var errorDescription: String? {
        switch self {
        case .sessionBusy: return "正在读取或更新 Antigravity 登录，请稍后重试。"
        case .registryReadFailed: return "无法读取 Antigravity 账号列表。请检查 profiles.json 的权限和内容，或从备份恢复。"
        case .rollbackFailed(let detail): return "未能完全恢复切换前的状态，请核对当前登录与本地备份。\n\(detail)"
        case .invalidCredential(let detail): return detail
        case .ambiguousIdentity: return "无法唯一确认当前登录对应的账号。请先在官方客户端核对登录，再重新收录。"
        case .keychainReadFailed(let detail): return "无法读取 Antigravity 钥匙串凭据：\(detail)"
        case .keychainWriteFailed(let detail): return "无法写入 Antigravity 钥匙串凭据：\(detail)"
        case .verificationFailed: return "钥匙串写入校验失败，未确认切换结果。"
        case .profileLimitReached(let limit): return "最多支持收录 \(limit) 个 Antigravity 账号。"
        case .profileNotFound: return "找不到指定的 Antigravity 账号。"
        case .cannotRemoveActiveProfile: return "当前正在使用此账号，请先切换到其他账号后再移除。"
        case .invalidDisplayName(let detail): return detail
        case .persistenceFailed(let detail): return "无法保存 Antigravity 账号配置：\(detail)"
        }
    }
}

protocol AntigravityKeychainAccessing: Sendable {
    func readCredential() throws -> String?
    func writeCredential(_ blob: String) throws
    func removeCredential() throws
    func quotaLoginRevision() -> String?
}

extension AntigravityKeychainAccessing {
    func quotaLoginRevision() -> String? { nil }
}

enum AntigravityLocalIdentity {
    static let goKeyringBase64Prefix = "go-keyring-base64:"
    static let rawHexPrefix = "limitarc-hex:"

    struct UnwrappedCredential: Equatable, Sendable {
        enum Format: Equatable, Sendable {
            case json
            case goKeyringBase64JSON
            case goKeyringBase64Opaque
            case base64JSON
            case opaqueBinary
        }

        let format: Format
        let jsonString: String?
        let rawBytes: Data

        var jsonObject: [String: Any]? {
            guard let jsonString,
                  let data = jsonString.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }

    struct Extracted: Equatable, Sendable {
        let id: String
        let sub: String?
        let email: String?
        let refreshTokenHash: String?
        let fingerprint: String
    }

    static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func defaultAppStorageURLs(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return [
            appSupport.appendingPathComponent("Antigravity/app_storage.json"),
            appSupport.appendingPathComponent("Antigravity/User/globalStorage/app_storage.json"),
            appSupport.appendingPathComponent("Google/Antigravity/app_storage.json"),
        ]
    }

    static func decodeBase64Tolerant(_ raw: String) -> Data? {
        var cleaned = raw.filter { !$0.isWhitespace && !$0.isNewline }
        guard !cleaned.isEmpty else { return nil }
        cleaned = cleaned
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = cleaned.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            cleaned += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters])
    }

    static func decodeHexData(_ raw: String) -> Data? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count.isMultiple(of: 2),
              trimmed.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }) else {
            return nil
        }
        var bytes = Data(capacity: trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let next = trimmed.index(index, offsetBy: 2)
            guard let byte = UInt8(trimmed[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    @discardableResult
    static func validateCredentialBlob(_ blob: String) throws -> UnwrappedCredential {
        let rawData = Data(blob.utf8)
        let trimmed = blob.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data(trimmed.utf8)
        guard !data.isEmpty, rawData.count <= 131_072 else {
            throw AntigravityAccountStoreError.invalidCredential("凭据格式或长度无效。")
        }
        return try unwrapValidated(trimmed, byteCount: data.count, allowHexRecursion: true)
    }

    private static func isJSONObject(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) != nil
    }

    private static func unwrapValidated(_ trimmed: String, byteCount: Int, allowHexRecursion: Bool) throws -> UnwrappedCredential {
        let lowerPrefix = trimmed.lowercased()
        if lowerPrefix.hasPrefix("security:") || lowerPrefix.hasPrefix("security>") {
            throw AntigravityAccountStoreError.invalidCredential("钥匙串凭据格式不受支持（长度 \(byteCount) 字节，非有效 JSON 或 go-keyring 凭据）。")
        }

        if trimmed.hasPrefix(goKeyringBase64Prefix) {
            let suffix = String(trimmed.dropFirst(goKeyringBase64Prefix.count))
            guard let decoded = decodeBase64Tolerant(suffix), !decoded.isEmpty else {
                throw AntigravityAccountStoreError.invalidCredential("钥匙串凭据的 go-keyring Base64 编码无效。")
            }
            if isJSONObject(decoded), let jsonString = String(data: decoded, encoding: .utf8) {
                return UnwrappedCredential(format: .goKeyringBase64JSON, jsonString: jsonString, rawBytes: decoded)
            }
            if decoded.count >= 8 {
                return UnwrappedCredential(format: .goKeyringBase64Opaque, jsonString: nil, rawBytes: decoded)
            }
            throw AntigravityAccountStoreError.invalidCredential("钥匙串凭据的 go-keyring Base64 编码无效。")
        }

        if trimmed.hasPrefix(rawHexPrefix) {
            let suffix = String(trimmed.dropFirst(rawHexPrefix.count))
            guard let decoded = decodeHexData(suffix), decoded.count >= 8 else {
                throw AntigravityAccountStoreError.invalidCredential("凭据格式或长度无效。")
            }
            if isJSONObject(decoded), let jsonString = String(data: decoded, encoding: .utf8) {
                return UnwrappedCredential(format: .json, jsonString: jsonString, rawBytes: decoded)
            }
            return UnwrappedCredential(format: .opaqueBinary, jsonString: nil, rawBytes: decoded)
        }

        let trimmedData = Data(trimmed.utf8)
        if isJSONObject(trimmedData) {
            return UnwrappedCredential(format: .json, jsonString: trimmed, rawBytes: trimmedData)
        }

        if allowHexRecursion, trimmed.count >= 4, let hexDecoded = decodeHexData(trimmed),
           let utf8 = String(data: hexDecoded, encoding: .utf8) {
            let inner = utf8.trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.hasPrefix(goKeyringBase64Prefix) || isJSONObject(Data(inner.utf8)) {
                return try unwrapValidated(inner, byteCount: byteCount, allowHexRecursion: false)
            }
        }

        let isPlainBase64Chars = trimmed.count >= 16 && trimmed.unicodeScalars.allSatisfy { scalar in
            ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
                || scalar == "+" || scalar == "/" || scalar == "=" || scalar == "-" || scalar == "_"
        }
        if isPlainBase64Chars, let decoded = decodeBase64Tolerant(trimmed) {
            if isJSONObject(decoded), let jsonString = String(data: decoded, encoding: .utf8) {
                return UnwrappedCredential(format: .base64JSON, jsonString: jsonString, rawBytes: decoded)
            }
            if trimmed.count >= 32, decoded.count >= 24 {
                return UnwrappedCredential(format: .opaqueBinary, jsonString: nil, rawBytes: decoded)
            }
        }

        throw AntigravityAccountStoreError.invalidCredential("钥匙串凭据格式不受支持（长度 \(byteCount) 字节，非有效 JSON 或 go-keyring 凭据）。")
    }

    static func validateDisplayName(_ raw: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard trimmed.count <= 40,
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.newlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }) else {
            throw AntigravityAccountStoreError.invalidDisplayName("显示名称最多 40 个字符，且不能包含换行或控制字符。")
        }
        return trimmed
    }

    static func extract(from credentialBlob: String,
                        appStorageURLs: [URL] = defaultAppStorageURLs(),
                        allowAppStorageFallback: Bool = true) -> Extracted {
        let fingerprint = sha256Hex(credentialBlob)
        let unwrapped = try? validateCredentialBlob(credentialBlob)
        let rootObject = unwrapped?.jsonObject ?? [:]
        var idToken: String?
        var directEmail: String?
        var refreshToken: String?

        func scan(_ dict: [String: Any], depth: Int) {
            guard depth <= 5 else { return }
            for (key, value) in dict {
                let lower = key.lowercased()
                if let str = value as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if idToken == nil, lower == "id_token" || lower == "idtoken" {
                        idToken = trimmed
                    } else if refreshToken == nil, lower == "refresh_token" || lower == "refreshtoken" {
                        refreshToken = trimmed
                    } else if directEmail == nil,
                              ["email", "user_email", "account_email", "username"].contains(lower),
                              trimmed.contains("@") {
                        directEmail = trimmed
                    }
                } else if let nested = value as? [String: Any] {
                    scan(nested, depth: depth + 1)
                }
            }
        }
        if !rootObject.isEmpty {
            scan(rootObject, depth: 0)
        } else if let rawBytes = unwrapped?.rawBytes, !rawBytes.isEmpty {
            let scanned = scanOpaqueASCII(in: rawBytes)
            idToken = scanned.idToken
            refreshToken = scanned.refreshToken
            directEmail = scanned.email
        }

        var jwtSub: String?
        var jwtEmail: String?
        if let idToken, let claims = decodeJWTPayload(idToken) {
            if let sub = claims["sub"] as? String, !sub.isEmpty { jwtSub = sub }
            if let mail = claims["email"] as? String, !mail.isEmpty { jwtEmail = mail }
        }

        var email = jwtEmail ?? directEmail
        if email == nil, allowAppStorageFallback {
            email = readLastLoginUsername(from: appStorageURLs)
        }

        let refreshHash = refreshToken.map(sha256Hex)
        let seed: String
        if let jwtSub {
            seed = "sub:\(jwtSub)"
        } else if let tokenEmail = jwtEmail ?? directEmail {
            seed = "email:\(tokenEmail.lowercased())"
        } else if let refreshHash {
            seed = "rt:\(refreshHash)"
        } else {
            seed = "blob:\(fingerprint)"
        }
        let stableID = String(sha256Hex(seed).prefix(24))
        return Extracted(id: stableID, sub: jwtSub, email: email, refreshTokenHash: refreshHash, fingerprint: fingerprint)
    }

    private static func scanOpaqueASCII(in bytes: Data) -> (idToken: String?, refreshToken: String?, email: String?) {
        let runs = printableASCIIRuns(in: bytes)
        var foundJWT: String?
        var foundRT: String?
        var foundEmail: String?

        let jwtRegex = try? NSRegularExpression(pattern: #"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*"#)
        let rtRegex = try? NSRegularExpression(pattern: #"1//[A-Za-z0-9_/-]{21,}"#)
        let emailRegex = try? NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)

        for run in runs {
            let ns = run as NSString
            let range = NSRange(location: 0, length: ns.length)
            if foundJWT == nil, let match = jwtRegex?.firstMatch(in: run, range: range) {
                let candidate = ns.substring(with: match.range)
                if decodeJWTPayload(candidate) != nil {
                    foundJWT = candidate
                }
            }
            if foundRT == nil, let match = rtRegex?.firstMatch(in: run, range: range) {
                foundRT = ns.substring(with: match.range)
            }
            if foundEmail == nil, let match = emailRegex?.firstMatch(in: run, range: range) {
                foundEmail = ns.substring(with: match.range)
            }
            if foundJWT != nil && foundRT != nil && foundEmail != nil { break }
        }
        return (foundJWT, foundRT, foundEmail)
    }

    private static func printableASCIIRuns(in bytes: Data) -> [String] {
        var runs: [String] = []
        var current = Data()
        for byte in bytes {
            if byte >= 0x21 && byte <= 0x7E {
                current.append(byte)
            } else if !current.isEmpty {
                if current.count >= 6, let str = String(data: current, encoding: .ascii) {
                    runs.append(str)
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if current.count >= 6, let str = String(data: current, encoding: .ascii) {
            runs.append(str)
        }
        return runs
    }

    static func decodeJWTPayload(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let data = decodeBase64Tolerant(String(parts[1])) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func readLastLoginUsername(from urls: [URL] = defaultAppStorageURLs()) -> String? {
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let flat = json["agy.onboarding.lastLoginUsername"] as? String {
                let trimmed = flat.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let agy = json["agy"] as? [String: Any],
               let onboarding = agy["onboarding"] as? [String: Any],
               let nested = onboarding["lastLoginUsername"] as? String {
                let trimmed = nested.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}

struct SecurityCLIKeychainBridge: AntigravityKeychainAccessing {
    struct Target: Equatable, Sendable {
        let service: String
        let account: String?
    }

    static let defaultTargets: [Target] = [
        Target(service: "gemini", account: "antigravity"),
        Target(service: "gemini:antigravity", account: nil),
    ]

    let executableURL: URL
    let targets: [Target]
    let keychainPath: String?

    init(
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/security"),
        targets: [Target] = defaultTargets,
        keychainPath: String? = nil
    ) {
        self.executableURL = executableURL
        self.targets = targets
        self.keychainPath = keychainPath
    }

    func readCredential() throws -> String? {
        for target in targets {
            let result = try runDirect(arguments: findArguments(for: target))
            let stderrText = String(decoding: result.stderr, as: UTF8.self)
            if result.exitCode == 0 {
                let raw = String(decoding: result.stdout, as: UTF8.self)
                    .replacingOccurrences(of: #"[\r\n]+$"#, with: "", options: .regularExpression)
                guard !raw.isEmpty else { continue }
                return Self.decodeSecurityOutput(raw)
            }
            if result.exitCode == 44 || stderrText.contains("could not be found") || stderrText.contains("SecKeychainSearchCopyNext") {
                continue
            }
            let detail = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AntigravityAccountStoreError.keychainReadFailed(detail.isEmpty ? "exit \(result.exitCode)" : detail)
        }
        return nil
    }

    func quotaLoginRevision() -> String? {
        quotaLoginRevision(unchangedSince: nil)
    }

    func quotaLoginRevision(unchangedSince: Date?) -> String? {
        // Request item metadata only. agy is responsible for accessing the password data.
        guard keychainPath == nil else { return nil }
        for target in targets {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: target.service,
                kSecReturnAttributes as String: true,
                kSecReturnPersistentRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            query[kSecAttrAccount as String] = target.account
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let fields = result as? [String: Any],
                  let updated = fields[kSecAttrModificationDate as String] as? Date,
                  let reference = fields[kSecValuePersistentRef as String] as? Data else { continue }
            if let unchangedSince, unchangedSince.timeIntervalSince(updated) < 1 { return nil }
            return AntigravityLocalIdentity.sha256Hex("\(updated.timeIntervalSinceReferenceDate):\(reference.base64EncodedString())")
        }
        return nil
    }

    func writeCredential(_ blob: String) throws {
        _ = try AntigravityLocalIdentity.validateCredentialBlob(blob)
        let primary = targets[0]
        let command = try addCommand(for: primary, blob: blob)
        let result = try runInteractive(command: command)
        let stderrText = String(decoding: result.stderr, as: UTF8.self)
        let stderrTrimmed = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.exitCode == 0, !stderrText.contains("security: ") else {
            throw AntigravityAccountStoreError.keychainWriteFailed(stderrTrimmed.isEmpty ? "exit \(result.exitCode)" : stderrTrimmed)
        }
        guard let readback = try readCredential(), readback == blob else {
            throw AntigravityAccountStoreError.verificationFailed
        }
    }

    func removeCredential() throws {
        let target = targets[0]
        var arguments = ["delete-generic-password", "-s", target.service]
        if let account = target.account { arguments += ["-a", account] }
        if let keychainPath { arguments.append(keychainPath) }
        let result = try runDirect(arguments: arguments)
        guard result.exitCode == 0 || result.exitCode == 44 else {
            throw AntigravityAccountStoreError.keychainWriteFailed("exit \(result.exitCode)")
        }
        guard try readCredential() == nil else { throw AntigravityAccountStoreError.verificationFailed }
    }

    func findArguments(for target: Target) -> [String] {
        var args = ["find-generic-password", "-s", target.service]
        if let account = target.account {
            args += ["-a", account]
        }
        args.append("-w")
        if let keychainPath {
            args.append(keychainPath)
        }
        return args
    }

    func addCommand(for target: Target, blob: String) throws -> String {
        var parts = ["add-generic-password", "-U", "-s", quote(target.service)]
        if let account = target.account {
            parts += ["-a", quote(account)]
        }

        if blob.hasPrefix(AntigravityLocalIdentity.rawHexPrefix) {
            let suffix = String(blob.dropFirst(AntigravityLocalIdentity.rawHexPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard AntigravityLocalIdentity.decodeHexData(suffix) != nil else {
                throw AntigravityAccountStoreError.invalidCredential("凭据格式或长度无效。")
            }
            parts += ["-X", suffix.lowercased()]
        } else if Self.isSafeSingleLineToken(blob) {
            parts += ["-w", quote(blob)]
        } else {
            let utf8 = Data(blob.utf8)
            if utf8.count <= 1800 {
                let hex = utf8.map { String(format: "%02x", $0) }.joined()
                parts += ["-X", hex]
            } else if blob.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E && $0 != "\n" && $0 != "\r" }) {
                parts += ["-w", quote(blob)]
            } else {
                throw AntigravityAccountStoreError.keychainWriteFailed("凭据内容超过安全写入长度限制。")
            }
        }

        if let keychainPath {
            parts.append(quote(keychainPath))
        }
        return parts.joined(separator: " ") + "\n"
    }

    private static func isSafeSingleLineToken(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x21 && scalar.value <= 0x7E && scalar != "\"" && scalar != "\\" && scalar != "'"
        }
    }

    private func quote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func decodeSecurityOutput(_ raw: String) -> String {
        decodeHexIfNeeded(raw)
    }

    static func decodeHexIfNeeded(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{")
            || trimmed.hasPrefix(AntigravityLocalIdentity.goKeyringBase64Prefix)
            || trimmed.hasPrefix(AntigravityLocalIdentity.rawHexPrefix) {
            return trimmed
        }
        guard trimmed.count >= 4, let bytes = AntigravityLocalIdentity.decodeHexData(trimmed) else {
            return trimmed
        }
        if let decoded = String(data: bytes, encoding: .utf8) {
            let inner = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.hasPrefix("{") || inner.hasPrefix(AntigravityLocalIdentity.goKeyringBase64Prefix) {
                return inner
            }
            return trimmed
        }
        return "\(AntigravityLocalIdentity.rawHexPrefix)\(trimmed.lowercased())"
    }

    private func runDirect(arguments: [String]) throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        try runSecurity(arguments: arguments, stdinCommand: nil)
    }

    private func runInteractive(command: String) throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        try runSecurity(arguments: ["-i"], stdinCommand: command)
    }

    private func runSecurity(arguments: [String], stdinCommand: String?) throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        let stdin = stdinCommand.map { _ in Pipe() }
        let stdout = Pipe()
        let stderr = Pipe()
        if let stdin { process.standardInput = stdin }
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw AntigravityAccountStoreError.keychainReadFailed(error.localizedDescription)
        }
        if let stdin, let data = stdinCommand?.data(using: .utf8) {
            try? stdin.fileHandleForWriting.write(contentsOf: data)
            try? stdin.fileHandleForWriting.close()
        }
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, outData, errData)
    }
}

enum AntigravitySwitchCleaner {
    static func defaultAppSupportDirs(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return [
            appSupport.appendingPathComponent("Antigravity", isDirectory: true),
            appSupport.appendingPathComponent("Google/Antigravity", isDirectory: true),
        ]
    }

    static func defaultGeminiDir(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".gemini", isDirectory: true)
    }

    /// Backs up and removes auth-locking cache files without ever reading or modifying state.vscdb.
    static func withCleanedAuthCaches<T>(
        appSupportDirs: [URL] = defaultAppSupportDirs(),
        geminiDir: URL = defaultGeminiDir(),
        backupRoot: URL,
        now: Date,
        perform: ([String]) throws -> T
    ) throws -> T {
        let manager = FileManager.default
        var candidates: [URL] = []

        for base in appSupportDirs {
            for dir in [base, base.appendingPathComponent("User/globalStorage", isDirectory: true)] {
                let needsAuth = dir.appendingPathComponent("needs-auth-cache.json")
                if manager.fileExists(atPath: needsAuth.path) { candidates.append(needsAuth) }
                if let entries = try? manager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    for entry in entries where entry.lastPathComponent.hasPrefix("credential-user-scope") {
                        candidates.append(entry)
                    }
                }
            }
        }
        let legacyToken = geminiDir.appendingPathComponent("jetski-standalone-oauth-token")
        if manager.fileExists(atPath: legacyToken.path) {
            candidates.append(legacyToken)
        }

        guard !candidates.isEmpty else { return try perform([]) }

        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let backupDir = backupRoot.appendingPathComponent("antigravity-switch-\(stamp)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try manager.createDirectory(at: backupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        var removed: [(original: URL, backup: URL)] = []
        do {
            for (index, file) in candidates.enumerated() {
                let dest = backupDir.appendingPathComponent("\(index)-\(file.lastPathComponent)")
                try writePrivateAntigravityFile(Data(contentsOf: file), to: dest)
                try manager.removeItem(at: file)
                removed.append((file, dest))
            }
            let value = try perform(removed.map { $0.original.lastPathComponent })
            pruneBackupDirectories(in: backupRoot, prefix: "antigravity-switch-", keep: 50)
            return value
        } catch {
            let originalError = error
            var failedFiles: [String] = []
            for entry in removed.reversed() {
                do { try manager.copyItem(at: entry.backup, to: entry.original) }
                catch { failedFiles.append(entry.original.lastPathComponent) }
            }
            if !failedFiles.isEmpty {
                throw AntigravityAccountStoreError.rollbackFailed(
                    originalError.localizedDescription + "\n无法恢复缓存：" + failedFiles.joined(separator: "、")
                )
            }
            throw originalError
        }
    }

    static func pruneBackupDirectories(in root: URL, prefix: String, keep: Int) {
        let manager = FileManager.default
        guard let items = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let owned = items.filter { $0.lastPathComponent.hasPrefix(prefix) }
        guard owned.count > keep else { return }
        let sorted = owned.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for obsolete in sorted.dropFirst(keep) {
            try? manager.removeItem(at: obsolete)
        }
    }
}

final class AntigravityAccountStore: @unchecked Sendable {
    static let maxProfiles = 8

    let rootURL: URL
    let registryURL: URL
    let backupRoot: URL
    let keychain: AntigravityKeychainAccessing
    let appStorageURLs: [URL]
    let appSupportDirs: [URL]
    let geminiDir: URL
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.limitarc.antigravity.accounts", qos: .userInitiated)
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()
    private let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    init(
        rootURL: URL,
        keychain: AntigravityKeychainAccessing = SecurityCLIKeychainBridge(),
        appStorageURLs: [URL] = AntigravityLocalIdentity.defaultAppStorageURLs(),
        appSupportDirs: [URL] = AntigravitySwitchCleaner.defaultAppSupportDirs(),
        geminiDir: URL = AntigravitySwitchCleaner.defaultGeminiDir()
    ) {
        self.rootURL = rootURL
        self.registryURL = rootURL.appendingPathComponent(".local/antigravity-accounts/profiles.json")
        self.backupRoot = rootURL.appendingPathComponent(".local/backups", isDirectory: true)
        self.keychain = keychain
        self.appStorageURLs = appStorageURLs
        self.appSupportDirs = appSupportDirs
        self.geminiDir = geminiDir
    }

    func performIO<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    func loadRegistry() throws -> AntigravityProfileRegistry {
        try lock.withLock { try unlockedLoadRegistry() }
    }

    func summaries() throws -> [AntigravityProfileSummary] {
        try lock.withLock {
            let reg = try unlockedLoadRegistry()
            return reg.profiles.map { $0.summary(isCurrent: $0.id == reg.activeProfileID) }
        }
    }

    func activeProfile() throws -> AntigravityProfile? {
        try lock.withLock {
            let reg = try unlockedLoadRegistry()
            guard let id = reg.activeProfileID else { return reg.profiles.first }
            return reg.profiles.first { $0.id == id } ?? reg.profiles.first
        }
    }

    var quotaCacheDirectory: URL {
        rootURL.appendingPathComponent(".local/antigravity-quota", isDirectory: true)
    }

    func currentFingerprint() throws -> String? {
        guard let blob = try keychain.readCredential() else { return nil }
        return AntigravityLocalIdentity.sha256Hex(blob)
    }

    func verifiesSwitchedLogin(profileID: String, revision: String) -> Bool {
        guard keychain.quotaLoginRevision() == revision,
              let blob = try? keychain.readCredential(),
              (try? AntigravityLocalIdentity.validateCredentialBlob(blob)) != nil else { return false }
        let identity = AntigravityLocalIdentity.extract(from: blob, allowAppStorageFallback: false)
        return lock.withLock {
            guard let registry = try? unlockedLoadRegistry(), registry.activeProfileID == profileID,
                  let index = try? matchIndex(for: identity, in: registry.profiles),
                  registry.profiles[index].id == profileID else { return false }
            return keychain.quotaLoginRevision() == revision
        }
    }

    static func snapshotMatchesProfile(_ snapshot: AntigravityQuotaSnapshot, profileID: String, allowUnscoped: Bool) -> Bool {
        if let owner = snapshot.profileID, !owner.isEmpty {
            return owner == profileID
        }
        if let accountID = snapshot.accountID, !accountID.isEmpty, accountID != AntigravityQuotaSnapshot.currentAccountID {
            return accountID == profileID
        }
        return allowUnscoped
    }

    private static func shouldUpdateSnapshot(existing: AntigravityQuotaSnapshot?, with candidate: AntigravityQuotaSnapshot) -> Bool {
        guard candidate.hasQuotaReading else { return false }
        guard let existing else { return true }
        return !existing.hasQuotaReading || candidate.fetchedAt >= existing.fetchedAt
    }

    @discardableResult
    static func sanitizeDuplicateSnapshots(_ registry: inout AntigravityProfileRegistry) -> Bool {
        var changed = false
        for idx in registry.profiles.indices {
            if let snapshot = registry.profiles[idx].lastQuotaSnapshot,
               !snapshot.hasQuotaReading || !snapshotMatchesProfile(snapshot, profileID: registry.profiles[idx].id, allowUnscoped: true) {
                registry.profiles[idx].lastQuotaSnapshot = nil
                changed = true
            }
        }
        var visited = Set<Int>()
        for i in registry.profiles.indices {
            guard !visited.contains(i),
                  let seed = registry.profiles[i].lastQuotaSnapshot,
                  !seed.groups.isEmpty else { continue }
            var cluster = [i]
            visited.insert(i)
            for j in (i + 1)..<registry.profiles.endIndex {
                guard !visited.contains(j),
                      let candidate = registry.profiles[j].lastQuotaSnapshot,
                      !candidate.groups.isEmpty,
                      seed.hasEquivalentReading(to: candidate) else { continue }
                cluster.append(j)
                visited.insert(j)
            }
            guard cluster.count > 1 else { continue }
            let explicitOwners = cluster.filter {
                registry.profiles[$0].lastQuotaSnapshot?.profileID == registry.profiles[$0].id
            }
            let owners = explicitOwners.isEmpty ? [cluster[0]] : explicitOwners
            for idx in cluster where !owners.contains(idx) {
                registry.profiles[idx].lastQuotaSnapshot = nil
                changed = true
            }
        }
        return changed
    }

    private func withActiveSession<T>(_ operation: () throws -> T) throws -> T {
        let descriptor: Int32
        do { descriptor = try AntigravityRequestGuard.lockActiveSession(root: rootURL) }
        catch AntigravityQuotaError.requestInProgress { throw AntigravityAccountStoreError.sessionBusy }
        defer { close(descriptor) }
        return try lock.withLock(operation)
    }

    private func guardForAccount(_ accountID: String) -> AntigravityRequestGuard {
        AntigravityRequestGuard(directory: rootURL.appendingPathComponent(AntigravityRequestGuard.relativeDirectory),
                                accountID: accountID)
    }

    private func readStableLogin() throws -> (String?, String?) {
        let revision = keychain.quotaLoginRevision()
        let blob = try keychain.readCredential()
        guard revision == keychain.quotaLoginRevision() else { throw AntigravityAccountStoreError.sessionBusy }
        return (blob, revision)
    }

    func syncCurrentFromKeychain(
        enrollIfMissing: Bool,
        currentQuota: AntigravityQuotaSnapshot? = nil,
        now: Date = Date()
    ) throws -> (registry: AntigravityProfileRegistry, foundCredential: Bool, enrolledNew: Bool, switchedExternally: Bool) {
        try withActiveSession {
            var reg = try unlockedLoadRegistry()
            let (blob, revision) = try readStableLogin()
            guard let blob else {
                return (reg, false, false, false)
            }
            _ = try AntigravityLocalIdentity.validateCredentialBlob(blob)
            let extracted = AntigravityLocalIdentity.extract(from: blob, allowAppStorageFallback: false)

            let previousActive = reg.activeProfileID
            if let idx = try matchIndex(for: extracted, in: reg.profiles) {
                reg.profiles[idx].credentialBlob = blob
                if let email = extracted.email {
                    reg.profiles[idx].email = email
                }
                let switched = previousActive != nil && previousActive != reg.profiles[idx].id
                let allowUnscoped = previousActive == reg.profiles[idx].id || (previousActive == nil && reg.profiles.count == 1)
                updateProfileQuotaIfMatching(&reg.profiles[idx], currentQuota: currentQuota, revision: revision, allowUnscoped: allowUnscoped)
                let previousActivation = reg.activeProfileID == reg.profiles[idx].id ? reg.profiles[idx].lastActiveAt : nil
                reg.profiles[idx].lastActiveAt = now
                reg.activeProfileID = reg.profiles[idx].id
                reg.activeLoginRevision = revision
                try guardForAccount(AntigravityQuotaSnapshot.currentAccountID).transferringProtection(
                    to: guardForAccount(reg.profiles[idx].id), since: previousActivation
                ) { try unlockedSaveRegistry(reg) }
                return (reg, true, false, switched)
            }

            guard enrollIfMissing else {
                return (reg, true, false, false)
            }
            guard reg.profiles.count < Self.maxProfiles else {
                throw AntigravityAccountStoreError.profileLimitReached(Self.maxProfiles)
            }
            let isInitialBootstrap = reg.profiles.isEmpty
            let initialSnapshot = currentQuota.flatMap { candidate in
                candidate.hasQuotaReading && Self.matchesLiveQuota(candidate, profileID: extracted.id, revision: revision, allowUnscoped: isInitialBootstrap)
                    ? rebindSnapshot(candidate, to: extracted.id)
                    : nil
            }
            let profile = AntigravityProfile(
                id: extracted.id,
                email: extracted.email ?? (isInitialBootstrap ? AntigravityLocalIdentity.readLastLoginUsername(from: appStorageURLs) : nil),
                displayName: nil,
                credentialBlob: blob,
                lastQuotaSnapshot: initialSnapshot,
                lastActiveAt: now
            )
            reg.profiles.append(profile)
            reg.activeProfileID = profile.id
            reg.activeLoginRevision = revision
            try guardForAccount(AntigravityQuotaSnapshot.currentAccountID).transferringProtection(
                to: guardForAccount(profile.id)
            ) { try unlockedSaveRegistry(reg) }
            let switched = previousActive != nil && previousActive != profile.id
            return (reg, true, true, switched)
        }
    }

    func switchToProfile(
        id targetID: String,
        currentQuota: AntigravityQuotaSnapshot? = nil,
        now: Date = Date()
    ) throws -> (registry: AntigravityProfileRegistry, target: AntigravityProfile, cleanedCaches: [String]) {
        try withActiveSession {
            var reg = try unlockedLoadRegistry()
            let (liveBlob, revision) = try readStableLogin()
            guard let targetIdx = reg.profiles.firstIndex(where: { $0.id == targetID }) else {
                throw AntigravityAccountStoreError.profileNotFound
            }
            let previousActiveID = reg.activeProfileID
            var outgoingProfile: AntigravityProfile?

            if let liveBlob, (try? AntigravityLocalIdentity.validateCredentialBlob(liveBlob)) != nil {
                let extracted = AntigravityLocalIdentity.extract(
                    from: liveBlob,
                    appStorageURLs: appStorageURLs,
                    allowAppStorageFallback: false
                )
                if let outgoingIdx = try matchIndex(for: extracted, in: reg.profiles) {
                    outgoingProfile = reg.profiles[outgoingIdx]
                    reg.profiles[outgoingIdx].credentialBlob = liveBlob
                    if let email = extracted.email { reg.profiles[outgoingIdx].email = email }
                    updateProfileQuotaIfMatching(&reg.profiles[outgoingIdx], currentQuota: currentQuota,
                                                 revision: revision, allowUnscoped: reg.activeProfileID == reg.profiles[outgoingIdx].id)
                    reg.profiles[outgoingIdx].lastActiveAt = now
                } else {
                    let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
                    let backupFile = backupRoot.appendingPathComponent("antigravity-untracked-\(stamp).json")
                    try writePrivateAntigravityFile(Data(liveBlob.utf8), to: backupFile)
                }
            }

            // The CLI may have switched to this target and renewed its login outside LimitArc.
            // Adopt that credential without rewriting the Keychain or invalidating its caches.
            let target = reg.profiles[targetIdx]
            if let outgoingProfile, outgoingProfile.id == targetID {
                guard keychain.quotaLoginRevision() == revision else { throw AntigravityAccountStoreError.sessionBusy }
                reg.activeProfileID = targetID
                reg.activeLoginRevision = revision
                let since = previousActiveID == targetID ? outgoingProfile.lastActiveAt : nil
                try guardForAccount(AntigravityQuotaSnapshot.currentAccountID).transferringProtection(
                    to: guardForAccount(targetID), since: since
                ) { try unlockedSaveRegistry(reg) }
                return (reg, target, [])
            }
            return try AntigravitySwitchCleaner.withCleanedAuthCaches(
                appSupportDirs: appSupportDirs, geminiDir: geminiDir, backupRoot: backupRoot, now: now
            ) { cleaned in
                guard keychain.quotaLoginRevision() == revision else { throw AntigravityAccountStoreError.sessionBusy }
                do {
                    try keychain.writeCredential(target.credentialBlob)
                    let (written, writtenRevision) = try readStableLogin()
                    guard written == target.credentialBlob else {
                        throw AntigravityAccountStoreError.verificationFailed
                    }
                    reg.profiles[targetIdx].lastActiveAt = now
                    reg.activeProfileID = target.id
                    reg.activeLoginRevision = writtenRevision
                    if let outgoingProfile {
                        let since = outgoingProfile.id == previousActiveID ? outgoingProfile.lastActiveAt : nil
                        try guardForAccount(AntigravityQuotaSnapshot.currentAccountID).transferringProtection(
                            to: guardForAccount(outgoingProfile.id), since: since
                        ) { try unlockedSaveRegistry(reg) }
                    } else {
                        try unlockedSaveRegistry(reg)
                    }
                    return (reg, reg.profiles[targetIdx], cleaned)
                } catch {
                    let originalError = error
                    do {
                        let current = try keychain.readCredential()
                        if current != liveBlob {
                            guard current == target.credentialBlob else {
                                throw AntigravityAccountStoreError.verificationFailed
                            }
                            if let liveBlob { try keychain.writeCredential(liveBlob) }
                            else { try keychain.removeCredential() }
                        }
                    } catch {
                        throw AntigravityAccountStoreError.rollbackFailed(
                            originalError.localizedDescription + "\n" + error.localizedDescription
                        )
                    }
                    throw originalError
                }
            }
        }
    }

    @discardableResult
    func renameProfile(id: String, displayName: String) throws -> AntigravityProfileRegistry {
        let validated = try AntigravityLocalIdentity.validateDisplayName(displayName)
        return try lock.withLock {
            var reg = try unlockedLoadRegistry()
            guard let idx = reg.profiles.firstIndex(where: { $0.id == id }) else {
                throw AntigravityAccountStoreError.profileNotFound
            }
            reg.profiles[idx].displayName = validated
            try unlockedSaveRegistry(reg)
            return reg
        }
    }

    @discardableResult
    func removeProfile(id: String) throws -> AntigravityProfileRegistry {
        try withActiveSession {
            var reg = try unlockedLoadRegistry()
            guard let idx = reg.profiles.firstIndex(where: { $0.id == id }) else {
                throw AntigravityAccountStoreError.profileNotFound
            }
            if reg.activeProfileID == id && reg.profiles.count > 1 {
                throw AntigravityAccountStoreError.cannotRemoveActiveProfile
            }
            reg.profiles.remove(at: idx)
            if reg.activeProfileID == id {
                reg.activeProfileID = reg.profiles.first?.id
                reg.activeLoginRevision = nil
                try guardForAccount(id).transferringProtection(
                    to: guardForAccount(AntigravityQuotaSnapshot.currentAccountID)
                ) { try unlockedSaveRegistry(reg) }
            } else {
                try unlockedSaveRegistry(reg)
            }
            try? FileManager.default.removeItem(at: quotaCacheDirectory.appendingPathComponent(antigravityHexFilename(for: id)))
            return reg
        }
    }

    private func matchIndex(for extracted: AntigravityLocalIdentity.Extracted, in profiles: [AntigravityProfile]) throws -> Int? {
        if let exact = profiles.firstIndex(where: { $0.credentialFingerprint == extracted.fingerprint }) { return exact }
        // A stored display email can originate from a different Desktop login, including in
        // legacy registries. Only credential-derived identities participate in matching.
        var tokenMatches: [Int] = []
        var emailMatches: [Int] = []
        for index in profiles.indices {
            let profile = profiles[index]
            let saved = AntigravityLocalIdentity.extract(from: profile.credentialBlob, allowAppStorageFallback: false)
            if let sub = extracted.sub, let savedSub = saved.sub {
                if sub == savedSub { return index }
                continue
            }
            // A refresh can temporarily omit the ID token. The original subject
            // digest remains part of the profile ID even if the next token rotates.
            if extracted.sub != nil, profile.id == extracted.id { return index }
            if let token = extracted.refreshTokenHash, token == saved.refreshTokenHash {
                tokenMatches.append(index)
            } else if let email = extracted.email, saved.email?.lowercased() == email.lowercased() {
                emailMatches.append(index)
            }
        }
        let candidates = tokenMatches.isEmpty ? emailMatches : tokenMatches
        guard candidates.count <= 1 else { throw AntigravityAccountStoreError.ambiguousIdentity }
        if let index = candidates.first { return index }
        guard !profiles.contains(where: { $0.id == extracted.id }) else {
            throw AntigravityAccountStoreError.ambiguousIdentity
        }
        return nil
    }

    private func rebindSnapshot(_ snapshot: AntigravityQuotaSnapshot, to profileID: String) -> AntigravityQuotaSnapshot {
        var copy = snapshot
        copy.accountID = profileID
        copy.profileID = profileID
        copy.loginRevision = nil
        return copy
    }

    private func updateProfileQuotaIfMatching(_ profile: inout AntigravityProfile,
                                              currentQuota: AntigravityQuotaSnapshot?,
                                              revision: String?, allowUnscoped: Bool) {
        if let currentQuota,
           Self.matchesLiveQuota(currentQuota, profileID: profile.id, revision: revision, allowUnscoped: allowUnscoped),
           Self.shouldUpdateSnapshot(existing: profile.lastQuotaSnapshot, with: currentQuota) {
            profile.lastQuotaSnapshot = rebindSnapshot(currentQuota, to: profile.id)
        }
    }

    private static func matchesLiveQuota(_ snapshot: AntigravityQuotaSnapshot, profileID: String,
                                         revision: String?, allowUnscoped: Bool) -> Bool {
        guard snapshotMatchesProfile(snapshot, profileID: profileID, allowUnscoped: true) else { return false }
        if let stamp = snapshot.loginRevision {
            return !stamp.isEmpty && stamp == revision
        }
        return snapshotMatchesProfile(snapshot, profileID: profileID, allowUnscoped: allowUnscoped)
    }

    private func unlockedLoadRegistry() throws -> AntigravityProfileRegistry {
        var decoded: AntigravityProfileRegistry
        do {
            let data = try Data(contentsOf: registryURL)
            decoded = try decoder.decode(AntigravityProfileRegistry.self, from: data)
            guard decoded.version == 1 else { throw AntigravityAccountStoreError.registryReadFailed }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AntigravityProfileRegistry()
        } catch {
            throw AntigravityAccountStoreError.registryReadFailed
        }
        if Self.sanitizeDuplicateSnapshots(&decoded) {
            try? unlockedSaveRegistry(decoded)
        }
        for index in decoded.profiles.indices {
            let id = decoded.profiles[index].id
            let url = quotaCacheDirectory.appendingPathComponent(antigravityHexFilename(for: id))
            if let snapshot = AntigravityQuotaCache(url: url).load(), snapshot.profileID == id,
               Self.shouldUpdateSnapshot(existing: decoded.profiles[index].lastQuotaSnapshot, with: snapshot) {
                decoded.profiles[index].lastQuotaSnapshot = rebindSnapshot(snapshot, to: id)
            }
        }
        return decoded
    }

    private func unlockedSaveRegistry(_ registry: AntigravityProfileRegistry) throws {
        do {
            let data = try encoder.encode(registry)
            try writePrivateAntigravityFile(data, to: registryURL)
        } catch let error as AntigravityAccountStoreError {
            throw error
        } catch {
            throw AntigravityAccountStoreError.persistenceFailed(error.localizedDescription)
        }
    }
}

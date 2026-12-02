import CryptoKit
import Foundation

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
    let lastQuotaSnapshot: AntigravityQuotaSnapshot?
    let lastActiveAt: Date?
}

struct AntigravityProfileRegistry: Codable, Equatable, Sendable {
    var version: Int = 1
    var activeProfileID: String?
    var profiles: [AntigravityProfile] = []
}

enum AntigravityAccountStoreError: LocalizedError, Equatable, Sendable {
    case invalidCredential(String)
    case keychainReadFailed(String)
    case keychainWriteFailed(String)
    case verificationFailed
    case profileLimitReached(Int)
    case profileNotFound
    case cannotRemoveActiveProfile
    case invalidDisplayName(String)
    case persistenceFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidCredential(let detail): return detail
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
            if (try? JSONSerialization.jsonObject(with: decoded) as? [String: Any]) != nil,
               let jsonString = String(data: decoded, encoding: .utf8) {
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
            if (try? JSONSerialization.jsonObject(with: decoded) as? [String: Any]) != nil,
               let jsonString = String(data: decoded, encoding: .utf8) {
                return UnwrappedCredential(format: .json, jsonString: jsonString, rawBytes: decoded)
            }
            return UnwrappedCredential(format: .opaqueBinary, jsonString: nil, rawBytes: decoded)
        }

        let trimmedData = Data(trimmed.utf8)
        if (try? JSONSerialization.jsonObject(with: trimmedData) as? [String: Any]) != nil {
            return UnwrappedCredential(format: .json, jsonString: trimmed, rawBytes: trimmedData)
        }

        if allowHexRecursion, trimmed.count >= 4, let hexDecoded = decodeHexData(trimmed),
           let utf8 = String(data: hexDecoded, encoding: .utf8) {
            let inner = utf8.trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.hasPrefix(goKeyringBase64Prefix) ||
               (try? JSONSerialization.jsonObject(with: Data(inner.utf8)) as? [String: Any]) != nil {
                return try unwrapValidated(inner, byteCount: byteCount, allowHexRecursion: false)
            }
        }

        let isPlainBase64Chars = trimmed.count >= 16 && trimmed.unicodeScalars.allSatisfy { scalar in
            ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
                || scalar == "+" || scalar == "/" || scalar == "=" || scalar == "-" || scalar == "_"
        }
        if isPlainBase64Chars, let decoded = decodeBase64Tolerant(trimmed) {
            if (try? JSONSerialization.jsonObject(with: decoded) as? [String: Any]) != nil,
               let jsonString = String(data: decoded, encoding: .utf8) {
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
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64) else { return nil }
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
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw AntigravityAccountStoreError.keychainReadFailed(error.localizedDescription)
        }
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, outData, errData)
    }

    private func runInteractive(command: String) throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["-i"]
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw AntigravityAccountStoreError.keychainReadFailed(error.localizedDescription)
        }
        if let data = command.data(using: .utf8) {
            try? stdin.fileHandleForWriting.write(contentsOf: data)
        }
        try? stdin.fileHandleForWriting.close()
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
    @discardableResult
    static func cleanAuthCaches(
        appSupportDirs: [URL] = defaultAppSupportDirs(),
        geminiDir: URL = defaultGeminiDir(),
        backupRoot: URL,
        now: Date = Date()
    ) throws -> [String] {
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

        guard !candidates.isEmpty else { return [] }

        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let backupDir = backupRoot.appendingPathComponent("antigravity-switch-\(stamp)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try manager.createDirectory(at: backupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        var cleaned: [String] = []
        for (index, file) in candidates.enumerated() {
            let name = file.lastPathComponent
            let dest = backupDir.appendingPathComponent("\(index)-\(name)")
            let data = try Data(contentsOf: file)
            try writePrivateAntigravityFile(data, to: dest)
            try manager.removeItem(at: file)
            cleaned.append(name)
        }
        pruneBackupDirectories(in: backupRoot, prefix: "antigravity-switch-", keep: 50)
        return cleaned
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

    func loadRegistry() -> AntigravityProfileRegistry {
        lock.withLock { unlockedLoadRegistry() }
    }

    func summaries() -> [AntigravityProfileSummary] {
        lock.withLock {
            let reg = unlockedLoadRegistry()
            return reg.profiles.map { $0.summary(isCurrent: $0.id == reg.activeProfileID) }
        }
    }

    func activeProfile() -> AntigravityProfile? {
        lock.withLock {
            let reg = unlockedLoadRegistry()
            guard let id = reg.activeProfileID else { return reg.profiles.first }
            return reg.profiles.first { $0.id == id } ?? reg.profiles.first
        }
    }

    struct KeychainIdentity: Equatable, Sendable {
        let profileID: String?
        let extracted: AntigravityLocalIdentity.Extracted
    }

    func currentFingerprint() throws -> String? {
        guard let blob = try keychain.readCredential() else { return nil }
        return AntigravityLocalIdentity.sha256Hex(blob)
    }

    func currentKeychainIdentity() throws -> KeychainIdentity? {
        guard let blob = try keychain.readCredential() else { return nil }
        _ = try AntigravityLocalIdentity.validateCredentialBlob(blob)
        let extracted = AntigravityLocalIdentity.extract(
            from: blob,
            appStorageURLs: appStorageURLs,
            allowAppStorageFallback: false
        )
        let matchedID = lock.withLock {
            let reg = unlockedLoadRegistry()
            return matchIndex(for: extracted, in: reg.profiles).map { reg.profiles[$0].id }
        }
        return KeychainIdentity(profileID: matchedID, extracted: extracted)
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
        guard let existing else { return true }
        return candidate.fetchedAt >= existing.fetchedAt
    }

    @discardableResult
    static func sanitizeDuplicateSnapshots(_ registry: inout AntigravityProfileRegistry) -> Bool {
        var changed = false
        for idx in registry.profiles.indices {
            if let owner = registry.profiles[idx].lastQuotaSnapshot?.profileID,
               !owner.isEmpty,
               owner != registry.profiles[idx].id {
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
            let owner = explicitOwners.count == 1 ? explicitOwners[0] : cluster[0]
            for idx in cluster where idx != owner {
                registry.profiles[idx].lastQuotaSnapshot = nil
                changed = true
            }
        }
        return changed
    }

    func syncCurrentFromKeychain(
        enrollIfMissing: Bool,
        currentQuota: AntigravityQuotaSnapshot? = nil,
        now: Date = Date()
    ) throws -> (registry: AntigravityProfileRegistry, foundCredential: Bool, enrolledNew: Bool, switchedExternally: Bool) {
        let blob = try keychain.readCredential()
        return try lock.withLock {
            var reg = unlockedLoadRegistry()
            guard let blob else {
                return (reg, false, false, false)
            }
            _ = try AntigravityLocalIdentity.validateCredentialBlob(blob)
            let allowFallback = reg.profiles.isEmpty
            let extracted = AntigravityLocalIdentity.extract(
                from: blob,
                appStorageURLs: appStorageURLs,
                allowAppStorageFallback: allowFallback
            )

            let previousActive = reg.activeProfileID
            if let idx = matchIndex(for: extracted, in: reg.profiles) {
                reg.profiles[idx].credentialBlob = blob
                if reg.profiles[idx].email == nil, let email = extracted.email {
                    reg.profiles[idx].email = email
                }
                let switched = previousActive != nil && previousActive != reg.profiles[idx].id
                let allowUnscoped = previousActive == reg.profiles[idx].id || (previousActive == nil && reg.profiles.count == 1)
                if let currentQuota,
                   Self.snapshotMatchesProfile(currentQuota, profileID: reg.profiles[idx].id, allowUnscoped: allowUnscoped),
                   Self.shouldUpdateSnapshot(existing: reg.profiles[idx].lastQuotaSnapshot, with: currentQuota) {
                    reg.profiles[idx].lastQuotaSnapshot = rebindSnapshot(currentQuota, to: reg.profiles[idx].id)
                }
                reg.profiles[idx].lastActiveAt = now
                reg.activeProfileID = reg.profiles[idx].id
                try unlockedSaveRegistry(reg)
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
                Self.snapshotMatchesProfile(candidate, profileID: extracted.id, allowUnscoped: isInitialBootstrap)
                    ? rebindSnapshot(candidate, to: extracted.id)
                    : nil
            }
            let profile = AntigravityProfile(
                id: extracted.id,
                email: extracted.email,
                displayName: nil,
                credentialBlob: blob,
                lastQuotaSnapshot: initialSnapshot,
                lastActiveAt: now
            )
            reg.profiles.append(profile)
            reg.activeProfileID = profile.id
            try unlockedSaveRegistry(reg)
            let switched = previousActive != nil && previousActive != profile.id
            return (reg, true, true, switched)
        }
    }

    func switchToProfile(
        id targetID: String,
        currentQuota: AntigravityQuotaSnapshot? = nil,
        now: Date = Date()
    ) throws -> (registry: AntigravityProfileRegistry, target: AntigravityProfile, cleanedCaches: [String]) {
        let liveBlob = try keychain.readCredential()
        return try lock.withLock {
            var reg = unlockedLoadRegistry()
            guard let targetIdx = reg.profiles.firstIndex(where: { $0.id == targetID }) else {
                throw AntigravityAccountStoreError.profileNotFound
            }
            let target = reg.profiles[targetIdx]

            if let liveBlob, (try? AntigravityLocalIdentity.validateCredentialBlob(liveBlob)) != nil {
                let extracted = AntigravityLocalIdentity.extract(
                    from: liveBlob,
                    appStorageURLs: appStorageURLs,
                    allowAppStorageFallback: false
                )
                if let outgoingIdx = matchIndex(for: extracted, in: reg.profiles) {
                    reg.profiles[outgoingIdx].credentialBlob = liveBlob
                    let outgoingID = reg.profiles[outgoingIdx].id
                    if outgoingID != target.id,
                       let currentQuota,
                       Self.snapshotMatchesProfile(currentQuota, profileID: outgoingID, allowUnscoped: reg.activeProfileID == outgoingID),
                       Self.shouldUpdateSnapshot(existing: reg.profiles[outgoingIdx].lastQuotaSnapshot, with: currentQuota) {
                        reg.profiles[outgoingIdx].lastQuotaSnapshot = rebindSnapshot(currentQuota, to: outgoingID)
                    }
                    reg.profiles[outgoingIdx].lastActiveAt = now
                } else {
                    let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
                    let backupFile = backupRoot.appendingPathComponent("antigravity-untracked-\(stamp).json")
                    try? writePrivateAntigravityFile(Data(liveBlob.utf8), to: backupFile)
                }
            }

            try keychain.writeCredential(target.credentialBlob)
            let cleaned = try AntigravitySwitchCleaner.cleanAuthCaches(
                appSupportDirs: appSupportDirs,
                geminiDir: geminiDir,
                backupRoot: backupRoot,
                now: now
            )

            reg.profiles[targetIdx].lastActiveAt = now
            reg.activeProfileID = target.id
            try unlockedSaveRegistry(reg)
            return (reg, reg.profiles[targetIdx], cleaned)
        }
    }

    @discardableResult
    func recordQuota(_ snapshot: AntigravityQuotaSnapshot, forProfileID profileID: String? = nil) throws -> AntigravityProfileRegistry {
        try lock.withLock {
            var reg = unlockedLoadRegistry()
            let targetID = profileID ?? reg.activeProfileID
            guard let targetID, let idx = reg.profiles.firstIndex(where: { $0.id == targetID }) else {
                return reg
            }
            guard Self.snapshotMatchesProfile(snapshot, profileID: targetID, allowUnscoped: true) else {
                return reg
            }
            reg.profiles[idx].lastQuotaSnapshot = rebindSnapshot(snapshot, to: targetID)
            try unlockedSaveRegistry(reg)
            return reg
        }
    }

    @discardableResult
    func renameProfile(id: String, displayName: String) throws -> AntigravityProfileRegistry {
        let validated = try AntigravityLocalIdentity.validateDisplayName(displayName)
        return try lock.withLock {
            var reg = unlockedLoadRegistry()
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
        try lock.withLock {
            var reg = unlockedLoadRegistry()
            guard let idx = reg.profiles.firstIndex(where: { $0.id == id }) else {
                throw AntigravityAccountStoreError.profileNotFound
            }
            if reg.activeProfileID == id && reg.profiles.count > 1 {
                throw AntigravityAccountStoreError.cannotRemoveActiveProfile
            }
            reg.profiles.remove(at: idx)
            if reg.activeProfileID == id {
                reg.activeProfileID = reg.profiles.first?.id
            }
            try unlockedSaveRegistry(reg)
            return reg
        }
    }

    private func matchIndex(for extracted: AntigravityLocalIdentity.Extracted, in profiles: [AntigravityProfile]) -> Int? {
        if let idx = profiles.firstIndex(where: { $0.id == extracted.id }) { return idx }
        if let email = extracted.email?.lowercased(),
           let idx = profiles.firstIndex(where: { $0.email?.lowercased() == email }) {
            return idx
        }
        if let rtHash = extracted.refreshTokenHash,
           let idx = profiles.firstIndex(where: {
               AntigravityLocalIdentity.extract(
                   from: $0.credentialBlob,
                   appStorageURLs: [],
                   allowAppStorageFallback: false
               ).refreshTokenHash == rtHash
           }) {
            return idx
        }
        return profiles.firstIndex(where: { $0.credentialFingerprint == extracted.fingerprint })
    }

    private func rebindSnapshot(_ snapshot: AntigravityQuotaSnapshot, to profileID: String) -> AntigravityQuotaSnapshot {
        var copy = snapshot
        copy.accountID = profileID
        copy.profileID = profileID
        return copy
    }

    private func unlockedLoadRegistry() -> AntigravityProfileRegistry {
        guard let data = try? Data(contentsOf: registryURL),
              var decoded = try? decoder.decode(AntigravityProfileRegistry.self, from: data) else {
            return AntigravityProfileRegistry()
        }
        if Self.sanitizeDuplicateSnapshots(&decoded) {
            try? unlockedSaveRegistry(decoded)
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

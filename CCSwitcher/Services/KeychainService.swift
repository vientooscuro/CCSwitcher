import Foundation
import Security
import Darwin
import os

private let log = FileLog("Keychain")

enum ProcessWaiter {
    struct CapturedResult {
        let completed: Bool
        let output: Data
    }

    static func waitUntilExit(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard process.isRunning else { return true }

        process.terminate()
        let terminationDeadline = Date().addingTimeInterval(0.25)
        while process.isRunning, Date() < terminationDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        return false
    }

    static func waitUntilExit(_ process: Process, capturing pipe: Pipe, timeout: TimeInterval) -> CapturedResult {
        let reader = ProcessOutputReader(pipe: pipe)
        reader.start()
        let completed = waitUntilExit(process, timeout: timeout)
        return CapturedResult(completed: completed, output: reader.waitForOutput())
    }
}

private final class ProcessOutputReader: @unchecked Sendable {
    private let handle: FileHandle
    private let output = OSAllocatedUnfairLock(initialState: Data())
    private let finished = DispatchSemaphore(value: 0)

    init(pipe: Pipe) {
        self.handle = pipe.fileHandleForReading
    }

    func start() {
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            let data = handle.readDataToEndOfFile()
            output.withLock { $0 = data }
            finished.signal()
        }
    }

    func waitForOutput() -> Data {
        finished.wait()
        return output.withLock { $0 }
    }
}

/// Per-account backup: keychain token + oauthAccount from ~/.claude.json
///
/// `@unchecked Sendable` — `AnyCodable` wraps `Any`, but in practice we only
/// store immutable JSON-derived values (NSNumber/NSString/NSNull/Array/Dict
/// of the same), so passing snapshots across actors is safe.
struct AccountBackup: Codable, @unchecked Sendable {
    /// A capture taken while the CLI holds no live login stores an intact
    /// envelope around two empty secrets, which looks like a backup everywhere
    /// else. An envelope with no `claudeAiOauth` block is an auth shape this
    /// check doesn't model, so it isn't rejected.
    var hasUsableCredentials: Bool {
        guard let data = token.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        guard let oauth = root["claudeAiOauth"] as? [String: Any] else { return true }
        let accessToken = oauth["accessToken"] as? String ?? ""
        let refreshToken = oauth["refreshToken"] as? String ?? ""
        return !accessToken.isEmpty || !refreshToken.isEmpty
    }

    private var oauthBlock: [String: Any]? {
        guard let data = token.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root["claudeAiOauth"] as? [String: Any]
    }

    var refreshToken: String? {
        guard let value = oauthBlock?["refreshToken"] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// Expiry of the refresh token itself. The CLI never extends it, so past it
    /// only a new sign-in helps. As in the CLI, a value the access token claims
    /// to outlive by more than three days is treated as stale.
    var loginEndsAt: Date? {
        guard let oauth = oauthBlock,
              let value = (oauth["refreshTokenExpiresAt"] as? NSNumber)?.doubleValue,
              value > 0 else { return nil }
        if let accessExpiry = (oauth["expiresAt"] as? NSNumber)?.doubleValue,
           accessExpiry > value + 3 * 86_400_000 { return nil }
        return Date(timeIntervalSince1970: value / 1000)
    }

    /// Writing a dead sign-in into the live slot passes `claude auth status`,
    /// which reads only local state, and the CLI then signs itself out. An
    /// expired access token alone is fine: the CLI renews it.
    func isSignInEnded(rejectedRefreshToken: String? = nil, now: Date = Date()) -> Bool {
        if let loginEndsAt, loginEndsAt <= now { return true }
        return refreshToken != nil && refreshToken == rejectedRefreshToken
    }

    let token: String
    let oauthAccount: [String: AnyCodable]
}

/// Type-erased Codable wrapper for heterogeneous JSON values.
struct AnyCodable: Codable, @unchecked Sendable {
    let value: Any

    init(_ value: Any) { self.value = value }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { value = NSNull() }
        else if let b = try? container.decode(Bool.self) { value = b }
        else if let i = try? container.decode(Int.self) { value = i }
        else if let d = try? container.decode(Double.self) { value = d }
        else if let s = try? container.decode(String.self) { value = s }
        else if let a = try? container.decode([AnyCodable].self) { value = a }
        else if let o = try? container.decode([String: AnyCodable].self) { value = o }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported type") }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case is NSNull: try container.encodeNil()
        case let b as Bool: try container.encode(b)
        case let i as Int: try container.encode(i)
        case let d as Double: try container.encode(d)
        case let s as String: try container.encode(s)
        case let a as [AnyCodable]: try container.encode(a)
        case let o as [String: AnyCodable]: try container.encode(o)
        default: throw EncodingError.invalidValue(value, .init(codingPath: [], debugDescription: "Unsupported type"))
        }
    }
}

/// Manages token + identity storage as an actor.
///
/// Calls fork `/usr/bin/security` and parse `~/.claude.json` (which can be
/// 1–10 MB) — none of that should ever happen on the main thread. Wrapping
/// the type as an `actor` guarantees every call hops to a dedicated
/// executor; chains like `switchAccount` no longer freeze the UI.
///
/// In-memory backup-store cache: `loadBackupStore` used to hit Keychain +
/// `JSONDecoder` once per `getAccountBackup` call. With N accounts and a
/// `fetchAllAccountUsage` round, that meant 2N round-trips per refresh.
/// We now keep the decoded dict in memory and invalidate on writes.
actor KeychainService {
    static let shared = KeychainService()

    private let claudeService = "Claude Code-credentials"
    private let claudeAccount: String
    private let backupsFilePath: String
    private let claudeJsonPath: String

    /// In-memory mirror of the backup store. Loaded lazily.
    private var backupCache: [String: AccountBackup]?
    private var backupReadRetryAfter: Date?
    private static let backupReadRetryInterval: TimeInterval = 60

    private init() {
        self.claudeAccount = NSUserName()

        let home = NSHomeDirectory()
        let dir = home + "/.ccswitcher"
        self.backupsFilePath = dir + "/backups.json"
        self.claudeJsonPath = home + "/.claude.json"

        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // Migrate legacy tokens.json (token-only, can't be salvaged)
        let oldPath = dir + "/tokens.json"
        if FileManager.default.fileExists(atPath: oldPath) && !FileManager.default.fileExists(atPath: backupsFilePath) {
            log.info("init: Migrating tokens.json → backups.json (old format, token-only entries)")
            try? FileManager.default.removeItem(atPath: oldPath)
        }

        log.info("init: claudeAccount=\(claudeAccount), backupsFile=\(backupsFilePath)")
    }

    // MARK: - Claude Code Token Operations (keychain via `security` CLI)

    func readClaudeToken() -> String? {
        let token = runSecurity(args: [
            "find-generic-password",
            "-s", claudeService,
            "-a", claudeAccount,
            "-w"
        ])

        if let token {
            let sanitized = token.trimmingCharacters(in: .whitespacesAndNewlines)
            log.info("[readClaudeToken] Found via security CLI, length=\(sanitized.count)")
            return sanitized
        } else {
            log.error("[readClaudeToken] No token found!")
            return nil
        }
    }

    func writeClaudeToken(_ token: String) -> Bool {
        _ = runSecurityStatus(args: ["delete-generic-password", "-s", claudeService, "-a", claudeAccount])

        let added = runSecurityStatus(args: [
            "add-generic-password",
            "-s", claudeService,
            "-a", claudeAccount,
            "-w", token,
            "-U"
        ])
        log.info("[writeClaudeToken] Result: \(added)")
        return added
    }

    // MARK: - ~/.claude.json oauthAccount Operations
    //
    // Both read and write use `JSONSerialization` directly. The previous
    // implementation round-tripped the entire ~/.claude.json (often several
    // MB) through `[String: AnyCodable]` codable trees, which was a
    // 100–500ms freeze on main thread. Now we touch only the `oauthAccount`
    // sub-tree.

    func readOAuthAccount() -> [String: AnyCodable]? {
        guard let data = FileManager.default.contents(atPath: claudeJsonPath),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let oauth = json["oauthAccount"] as? [String: Any] else {
            log.error("[readOAuthAccount] Failed to read oauthAccount from \(claudeJsonPath)")
            return nil
        }
        let wrapped = Self.wrap(oauth) as? [String: AnyCodable] ?? [:]
        let email = (wrapped["emailAddress"]?.value as? String) ?? "?"
        log.info("[readOAuthAccount] Found: email=\(email)")
        return wrapped
    }

    func writeOAuthAccount(_ oauthAccount: [String: AnyCodable]) -> Bool {
        // Write to the file the path points at: dotfile managers symlink
        // ~/.claude.json, and replacing the link with a plain file would
        // silently fork the user's config.
        let path = URL(fileURLWithPath: claudeJsonPath).resolvingSymlinksInPath().path
        let fm = FileManager.default

        // The CLI rewrites this file on its own (settings, project state). If
        // it does so between our read and our write, start over from its
        // version instead of writing a stale copy over it.
        for attempt in 1...3 {
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let data = fm.contents(atPath: path),
                  var json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                log.error("[writeOAuthAccount] Failed to read \(path)")
                return false
            }
            let modifiedAt = attrs[.modificationDate] as? Date

            json["oauthAccount"] = Self.unwrap(oauthAccount)

            let newData: Data
            do {
                newData = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            } catch {
                log.error("[writeOAuthAccount] Failed: \(error.localizedDescription)")
                return false
            }

            guard (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date == modifiedAt else {
                log.warning("[writeOAuthAccount] File changed while preparing the write (attempt \(attempt)); re-reading")
                continue
            }

            // Atomic replace that keeps the original permissions. The file
            // holds MCP server settings and is 0600; `Data.write(.atomic)`
            // would recreate it with default, world-readable permissions.
            let permissions = (attrs[.posixPermissions] as? NSNumber) ?? NSNumber(value: 0o600)
            let tmp = (path as NSString).deletingLastPathComponent + "/.claude.json.ccswitcher-\(UUID().uuidString)"
            guard fm.createFile(atPath: tmp, contents: newData, attributes: [.posixPermissions: permissions]) else {
                log.error("[writeOAuthAccount] Failed to write temporary file")
                return false
            }
            guard rename(tmp, path) == 0 else {
                log.error("[writeOAuthAccount] Failed to replace \(path): errno \(errno)")
                unlink(tmp)
                return false
            }
            let email = (oauthAccount["emailAddress"]?.value as? String) ?? "?"
            log.info("[writeOAuthAccount] Written: email=\(email)")
            return true
        }
        log.error("[writeOAuthAccount] Gave up: the file kept changing under us")
        return false
    }

    // MARK: - Account Backup Operations (token + oauthAccount)

    func saveAccountBackup(token: String, oauthAccount: [String: AnyCodable], forAccountId accountId: String) -> Bool {
        let email = (oauthAccount["emailAddress"]?.value as? String) ?? "?"
        log.info("[saveBackup] Saving for \(accountId) (\(email)), token length=\(token.count)")
        guard var store = loadBackupStore() else {
            log.error("[saveBackup] Store unreadable, refusing to overwrite it")
            return false
        }
        store[accountId] = AccountBackup(token: token, oauthAccount: oauthAccount)
        let result = saveBackupStore(store)
        if result { backupCache = store }
        log.info("[saveBackup] Result: \(result)")
        return result
    }

    func getAccountBackup(forAccountId accountId: String) -> AccountBackup? {
        guard let store = loadBackupStore() else {
            log.error("[getBackup] Store unreadable, no answer for accountId=\(accountId)")
            return nil
        }
        let backup = store[accountId]
        if let backup {
            let email = (backup.oauthAccount["emailAddress"]?.value as? String) ?? "?"
            log.info("[getBackup] Found for \(accountId) (\(email)), token length=\(backup.token.count)")
        } else {
            log.error("[getBackup] No backup for accountId=\(accountId)")
        }
        return backup
    }

    /// Ids that currently have a credential backup, from one store read.
    /// Returns ids only — callers that need a token still ask for it by id, so
    /// this can be called freely without moving secrets around.
    func backedUpAccountIds() -> Set<String> {
        loadBackupStore().map { Set($0.keys) } ?? []
    }

    @discardableResult
    func removeAccountBackup(forAccountId accountId: String) -> Bool {
        log.info("[removeBackup] Removing for accountId=\(accountId)")
        guard var store = loadBackupStore() else {
            log.error("[removeBackup] Store unreadable, refusing to overwrite it")
            return false
        }
        store.removeValue(forKey: accountId)
        let ok = saveBackupStore(store)
        if ok { backupCache = store }
        return ok
    }

    // MARK: - App Keychain operations (Backups)

    private let appBackupService = "com.vientooscuro.ccswitcher.backups"
    private let appBackupAccount = "all-accounts"

    enum BackupItemRead {
        case data(Data)
        case notFound
        case failed
    }

    enum BackupStoreLoad {
        case loaded([String: AccountBackup])
        case absent
        case failed
    }

    static func parseBackupStore(_ read: BackupItemRead) -> BackupStoreLoad {
        switch read {
        case .data(let data):
            guard let dict = try? JSONDecoder().decode([String: AccountBackup].self, from: data) else { return .failed }
            return .loaded(dict)
        case .notFound:
            return .absent
        case .failed:
            return .failed
        }
    }

    /// Reads with the same client that writes the item. Going through the
    /// `security` tool made macOS ask on every read once its access was lost,
    /// and its 5 s timeout closed the prompt while the password was being typed.
    private func readBackupItem() -> BackupItemRead {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: appBackupService,
            kSecAttrAccount as String: appBackupAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return .failed }
            return .data(data)
        case errSecItemNotFound:
            return .notFound
        default:
            log.error("[loadBackupStore] Read failed, OSStatus: \(status)")
            return .failed
        }
    }

    /// Returns nil when the store could not be read. That is never the same as
    /// an empty store: every save writes the whole store back, so treating a
    /// failed read as "no backups" would erase the other accounts. Failures
    /// aren't cached, but retries wait so a denied prompt doesn't come straight
    /// back.
    private func loadBackupStore() -> [String: AccountBackup]? {
        if let cached = backupCache {
            return cached
        }
        if let backupReadRetryAfter, Date() < backupReadRetryAfter {
            return nil
        }

        switch Self.parseBackupStore(readBackupItem()) {
        case .loaded(let dict):
            log.debug("[loadBackupStore] Loaded \(dict.count) entries from Keychain")
            backupCache = dict
            backupReadRetryAfter = nil
            return dict
        case .failed:
            log.error("[loadBackupStore] Could not read the store from Keychain")
            backupReadRetryAfter = Date().addingTimeInterval(Self.backupReadRetryInterval)
            return nil
        case .absent:
            break
        }

        // One-shot migration from local file
        if FileManager.default.fileExists(atPath: backupsFilePath),
           let data = FileManager.default.contents(atPath: backupsFilePath),
           let dict = try? JSONDecoder().decode([String: AccountBackup].self, from: data) {
            log.info("[loadBackupStore] Migrating from local backups.json to Keychain...")
            _ = saveBackupStore(dict)
            try? FileManager.default.removeItem(atPath: backupsFilePath)
            log.info("[loadBackupStore] Migration complete, local backups.json removed")
            backupCache = dict
            return dict
        }

        log.debug("[loadBackupStore] No existing backups, returning empty")
        backupCache = [:]
        return [:]
    }

    private func saveBackupStore(_ store: [String: AccountBackup]) -> Bool {
        do {
            let encoder = JSONEncoder()
            let data = try encoder.encode(store)

            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: appBackupService,
                kSecAttrAccount as String: appBackupAccount
            ]

            let attributes: [String: Any] = [
                kSecValueData as String: data
            ]

            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)

            if status == errSecItemNotFound {
                var newItem = query
                newItem[kSecValueData as String] = data
                status = SecItemAdd(newItem as CFDictionary, nil)
            }

            let success = status == errSecSuccess
            if success {
                log.debug("[saveBackupStore] Saved \(store.count) entries to Keychain")
            } else {
                log.error("[saveBackupStore] Failed to save to Keychain, OSStatus: \(status)")
            }
            return success
        } catch {
            log.error("[saveBackupStore] Failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - `security` CLI (only for Claude's keychain entry)

    /// A read can wait on a keychain access prompt, and killing `security`
    /// closes that prompt, so allow enough time to type the password.
    private static let securityReadTimeout: TimeInterval = 60

    private func runSecurity(args: [String]) -> String? {
        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = args
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let result = ProcessWaiter.waitUntilExit(process, capturing: pipe, timeout: Self.securityReadTimeout)
            guard result.completed else {
                log.warning("[runSecurity] Timed out after \(Int(Self.securityReadTimeout))s")
                return nil
            }
            guard process.terminationStatus == 0 else {
                log.debug("[runSecurity] Exit \(process.terminationStatus) for: security \(args.prefix(3).joined(separator: " "))...")
                return nil
            }
            let output = String(data: result.output, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return output?.isEmpty == true ? nil : output
        } catch {
            log.error("[runSecurity] Launch failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func runSecurityStatus(args: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            guard ProcessWaiter.waitUntilExit(process, timeout: 5) else {
                log.warning("[runSecurityStatus] Timed out after 5s")
                return false
            }
            let ok = process.terminationStatus == 0
            if !ok {
                log.debug("[runSecurityStatus] Exit \(process.terminationStatus) for: security \(args.prefix(3).joined(separator: " "))...")
            }
            return ok
        } catch {
            log.error("[runSecurityStatus] Launch failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - AnyCodable <-> plain JSON helpers

    /// Convert a plain JSONSerialization tree (NSNumber/NSString/NSNull/Array/Dict)
    /// into `AnyCodable`-wrapped form for the legacy in-memory representation.
    private static func wrap(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            return dict.mapValues { AnyCodable(wrap($0)) }
        }
        if let arr = value as? [Any] {
            return arr.map { AnyCodable(wrap($0)) }
        }
        return value
    }

    /// Walk an `AnyCodable`-wrapped tree and produce a plain Foundation tree
    /// suitable for `JSONSerialization.data(withJSONObject:)`.
    private static func unwrap(_ value: Any) -> Any {
        if let ac = value as? AnyCodable { return unwrap(ac.value) }
        if let dict = value as? [String: AnyCodable] { return dict.mapValues(unwrap) }
        if let arr = value as? [AnyCodable] { return arr.map(unwrap) }
        if let dict = value as? [String: Any] { return dict.mapValues(unwrap) }
        if let arr = value as? [Any] { return arr.map(unwrap) }
        return value
    }
}

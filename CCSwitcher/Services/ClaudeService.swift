import Foundation
import os

private let log = FileLog("Claude")

/// UserDefaults key holding the user's preferred Claude CLI path (empty = auto).
let kClaudeBinaryPathPreferenceKey = "claudeBinaryPathPreference"

/// A claude binary discovered on this Mac.
struct DetectedClaudePath: Hashable, Identifiable {
    let path: String
    let label: String
    var id: String { path }
}

/// Interacts with the Claude CLI to get auth status and manage accounts.
final class ClaudeService: @unchecked Sendable {
    static let shared = ClaudeService()
    static let activeTokenRefreshArguments = ["-p", ""]

    private struct PathState {
        var claudePath: String
        /// Monotonic counter to detect out-of-order setPath completions.
        var setPathGeneration: UInt64 = 0
    }
    private let pathState: OSAllocatedUnfairLock<PathState>

    /// Currently active path. Thread-safe.
    var claudePath: String {
        pathState.withLock { $0.claudePath }
    }

    /// Custom URLSession with a 10s request timeout — `URLSession.shared`'s
    /// default 60s causes usage fetch / token refresh to hang for up to a
    /// minute when the API endpoint is unresponsive.
    private let session: URLSession
    private let loginProcess = OSAllocatedUnfairLock<Process?>(uncheckedState: nil)

    private init() {
        let initialPath: String
        let preference = UserDefaults.standard.string(forKey: kClaudeBinaryPathPreferenceKey) ?? ""
        if !preference.isEmpty, FileManager.default.isExecutableFile(atPath: preference) {
            initialPath = preference
            log.info("Claude binary path: \(preference) (user preference)")
        } else {
            let auto = Self.autoSelectedPath()
            initialPath = auto.path
            log.info("Claude binary path: \(auto.path) (\(auto.source))")
            if !preference.isEmpty {
                log.warning("Saved preference \(preference) is no longer valid; falling back to auto")
            }
        }
        self.pathState = OSAllocatedUnfairLock(initialState: PathState(claudePath: initialPath))

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        // The usage endpoint (`/api/oauth/usage`) is the same URL for every
        // account — only the Authorization header differs. URLCache keys on the
        // URL and ignores that header, so a cached response for one account was
        // being served to another (all accounts showed the active account's
        // numbers). Disable caching entirely: these authed, per-user responses
        // must never be reused across accounts.
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    /// Update the runtime claude path. Pass nil or empty to revert to auto-detection.
    /// Does NOT validate — caller (Settings UI) is expected to validate before calling.
    /// Auto-resolution happens outside the lock (can take ~3s via shell PATH lookup);
    /// a generation counter ensures a slower call cannot overwrite a faster, later one.
    func setPath(_ override: String?) {
        let myGen = pathState.withLock { state -> UInt64 in
            state.setPathGeneration &+= 1
            return state.setPathGeneration
        }

        let resolved: (String, String)
        if let override, !override.isEmpty, FileManager.default.isExecutableFile(atPath: override) {
            resolved = (override, "override")
        } else {
            let auto = Self.autoSelectedPath()
            resolved = (auto.path, "auto/\(auto.source)")
        }

        // Auto-resolution above can take ~3s via shell PATH lookup; a slower call
        // must not overwrite a faster, later one, so re-check the generation.
        let applied = pathState.withLock { state -> Bool in
            guard myGen == state.setPathGeneration else { return false }
            state.claudePath = resolved.0
            return true
        }
        if applied {
            log.info("[setPath] \(resolved.1): \(resolved.0)")
        } else {
            log.info("[setPath] superseded by newer call, discarding \(resolved.0)")
        }
    }

    // MARK: - Detection

    /// Today's 3-tier fallback: curated → shell PATH → bare "claude".
    static func autoSelectedPath() -> (path: String, source: String) {
        for candidate in curatedPathCandidates() where FileManager.default.fileExists(atPath: candidate) {
            return (candidate, "curated")
        }
        if let shellPath = shellPathLookup() {
            return (shellPath, "shell PATH")
        }
        return ("claude", "fallback")
    }

    /// All claude binaries that actually exist on this Mac, deduplicated by
    /// resolved symlink target, ordered by discovery source.
    static func detectedPaths() -> [DetectedClaudePath] {
        var result: [DetectedClaudePath] = []
        var seenResolved = Set<String>()

        func add(_ path: String, _ label: String) {
            guard FileManager.default.fileExists(atPath: path) else { return }
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard !seenResolved.contains(resolved) else { return }
            seenResolved.insert(resolved)
            result.append(DetectedClaudePath(path: path, label: label))
        }

        for (path, label) in curatedLabeledCandidates() {
            add(path, label)
        }
        for (path, label) in nvmLabeledCandidates() {
            add(path, label)
        }
        if let shellPath = shellPathLookup() {
            add(shellPath, "From shell PATH")
        }

        return result
    }

    private static func curatedPathCandidates() -> [String] {
        curatedLabeledCandidates().map { $0.0 } + nvmLabeledCandidates().map { $0.0 }
    }

    private static func curatedLabeledCandidates() -> [(String, String)] {
        let home = NSHomeDirectory()
        return [
            ("/usr/local/bin/claude", "/usr/local/bin"),
            ("/opt/homebrew/bin/claude", "Homebrew"),
            ("/opt/local/bin/claude", "MacPorts"),
            ("\(home)/.local/bin/claude", "Anthropic native installer"),
            ("\(home)/.claude/local/claude", "Anthropic migrate installer"),
            ("\(home)/.npm-global/bin/claude", "npm global"),
            ("\(home)/.volta/bin/claude", "Volta"),
            ("\(home)/Library/pnpm/claude", "pnpm"),
            ("\(home)/.bun/bin/claude", "Bun"),
            ("\(home)/.yarn/bin/claude", "Yarn"),
        ]
    }

    /// Discover Claude binaries installed via NVM (Node Version Manager).
    /// NVM stores node versions at ~/.nvm/versions/node/<version>/bin/.
    private static func nvmLabeledCandidates() -> [(String, String)] {
        let nvmDir = "\(NSHomeDirectory())/.nvm/versions/node"
        guard FileManager.default.fileExists(atPath: nvmDir) else { return [] }
        guard let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmDir) else {
            log.warning("[nvmLabeledCandidates] NVM directory exists but could not be read: \(nvmDir)")
            return []
        }
        return versions
            .filter { !$0.hasPrefix(".") }
            .sorted()
            .map { ("\(nvmDir)/\($0)/bin/claude", "NVM \($0)") }
    }

    private static func shellPathLookup() -> String? {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-ilc", "command -v claude"]
        process.standardOutput = stdout
        process.standardError = Pipe()
        process.environment = ProcessInfo.processInfo.environment

        do {
            try process.run()
        } catch {
            log.warning("[shellPathLookup] Failed to launch /bin/zsh: \(error.localizedDescription)")
            return nil
        }

        let deadline = Date().addingTimeInterval(3.0)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            log.warning("[shellPathLookup] zsh exceeded 3s timeout; aborting")
            return nil
        }

        guard process.terminationStatus == 0 else { return nil }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        let raw = String(data: data, encoding: .utf8) ?? ""
        let candidate = raw
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard candidate.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: candidate) else {
            return nil
        }
        return candidate
    }

    private static func buildEnvironment(claudePath: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let homeDir = NSHomeDirectory()

        var extraPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(homeDir)/.local/bin",
            "\(homeDir)/.npm-global/bin"
        ]
        if claudePath.contains("/") {
            // Resolve symlinks once so NVM-installed CLIs find `node` on PATH.
            let resolved = URL(fileURLWithPath: claudePath).resolvingSymlinksInPath().path
            let resolvedBinDir = URL(fileURLWithPath: resolved).deletingLastPathComponent().path
            extraPaths.insert(resolvedBinDir, at: 0)
        }
        let existingPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = (extraPaths + [existingPath]).joined(separator: ":")
        env["HOME"] = homeDir
        return env
    }

    // MARK: - Auth Status

    func getAuthStatus() async throws -> AuthStatus {
        log.info("[getAuthStatus] Fetching auth status...")
        let output = try await runClaude(args: ["auth", "status"])
        guard let data = output.data(using: .utf8) else {
            log.error("[getAuthStatus] Invalid output (not UTF-8)")
            throw ClaudeServiceError.invalidOutput
        }
        let status = try JSONDecoder().decode(AuthStatus.self, from: data)
        log.info("[getAuthStatus] loggedIn=\(status.loggedIn), provider=\(status.apiProvider ?? "nil"), sub=\(status.subscriptionType ?? "nil")")
        return status
    }

    func refreshActiveOAuthToken() async throws {
        log.info("[refreshActiveOAuthToken] Asking Claude CLI to rotate the live token...")
        _ = try await runClaude(
            args: Self.activeTokenRefreshArguments,
            timeout: 15,
            acceptedExitCodes: [0, 1]
        )
        log.info("[refreshActiveOAuthToken] CLI refresh trigger completed")
    }

    func isClaudeAvailable() async -> Bool {
        do {
            let version = try await runClaude(args: ["--version"])
            log.info("[isClaudeAvailable] YES, version: \(version.trimmingCharacters(in: .whitespacesAndNewlines))")
            return true
        } catch {
            log.error("[isClaudeAvailable] NO, error: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Usage API

    enum UsageError: Error {
        case expired
        /// HTTP 429 from the usage endpoint. `retryAfter` is the suggested
        /// back-off in seconds (parsed from the `Retry-After` header, or 60s
        /// when the server didn't send one).
        case rateLimited(retryAfter: TimeInterval)
        case network(String)
        case decode(String)
    }

    /// Fetch usage for a specific access token
    func getUsageLimits(accessToken: String) async throws -> UsageAPIResponse {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else { throw UsageError.network("invalid url") }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        log.debug("[getUsageLimits] REQUEST URL: \(url.absoluteString)")

        let (responseData, response) = try await session.data(for: request)
        let httpResponse = response as? HTTPURLResponse
        guard httpResponse?.statusCode == 200 else {
            let responseString = String(data: responseData, encoding: .utf8) ?? ""
            let status = httpResponse?.statusCode ?? 0
            log.error("[getUsageLimits] HTTP \(status)")

            if status == 401 || responseString.contains("token_expired") {
                throw UsageError.expired
            }
            if status == 429 {
                // Honor Retry-After when present (seconds or HTTP-date; we
                // only handle the integer-seconds form here).
                let retryAfter: TimeInterval = (httpResponse?.value(forHTTPHeaderField: "Retry-After"))
                    .flatMap(TimeInterval.init) ?? 60
                log.warning("[getUsageLimits] 429 rate limited, Retry-After=\(retryAfter)s")
                throw UsageError.rateLimited(retryAfter: retryAfter)
            }
            throw UsageError.network("HTTP \(status)")
        }

        do {
            let usage = try JSONDecoder().decode(UsageAPIResponse.self, from: responseData)
            log.info("[getUsageLimits] session=\(usage.fiveHour?.utilization ?? -1)%, weekly=\(usage.sevenDay?.utilization ?? -1)%")
            return usage
        } catch {
            log.error("[getUsageLimits] Decode Error: \(error.localizedDescription)")
            throw UsageError.decode(error.localizedDescription)
        }
    }

    /// Extract access token string from a token JSON (keychain format).
    /// Shape: `{ "claudeAiOauth": { "accessToken": "...", "refreshToken": "...", "expiresAt": <ms> } }`.
    private struct TokenEnvelope: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let refreshToken: String?
            // Stored as integer milliseconds since epoch in the keychain blob.
            let expiresAt: Double?
            // Plan carried inside the keychain token blob ("max" / "team").
            // Used to detect a token↔oauthAccount desync (see CredentialIdentity).
            let subscriptionType: String?
        }
        let claudeAiOauth: OAuth
    }

    /// Parsed credentials extracted from a keychain token JSON.
    struct TokenCredentials: Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Date?
        let subscriptionType: String?
    }

    static func extractAccessToken(from tokenJSON: String) -> String? {
        extractCredentials(from: tokenJSON)?.accessToken
    }

    static func extractCredentials(from tokenJSON: String) -> TokenCredentials? {
        guard let data = tokenJSON.data(using: .utf8),
              let env = try? JSONDecoder().decode(TokenEnvelope.self, from: data) else { return nil }
        let oauth = env.claudeAiOauth
        let exp = oauth.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) }
        return TokenCredentials(accessToken: oauth.accessToken, refreshToken: oauth.refreshToken, expiresAt: exp, subscriptionType: oauth.subscriptionType)
    }

    // MARK: - Credential Identity (token↔oauthAccount desync detection)

    /// A stable fingerprint of a live-or-backup credential pair, used to detect
    /// when the keychain token and `~/.claude.json` oauthAccount have desynced
    /// onto different accounts.
    ///
    /// The keychain token (plan) and the oauthAccount file (account/org uuids)
    /// live in separate stores and are written independently — the real `claude`
    /// CLI can (and does) swap one without the other, leaving e.g. account A's
    /// oauthAccount paired with account B's team token. The prior guards trusted
    /// `oauthAccount.email` / `claude auth status`, but that email is read from
    /// the very file that desynced, so it can't see the mismatch. Comparing the
    /// token-blob `subscriptionType` against the oauthAccount identity — and both
    /// against the account's known-good backup — is what actually catches it.
    struct CredentialIdentity: Equatable, Sendable {
        let subscriptionType: String?   // from the keychain token blob
        let accountUuid: String?        // from ~/.claude.json oauthAccount
        let organizationUuid: String?   // from ~/.claude.json oauthAccount
        let email: String?              // from ~/.claude.json oauthAccount

        /// True only when every field the two identities *both* carry agrees.
        /// A differing plan (team vs max), account uuid, or org uuid means the
        /// live token↔oauthAccount pair no longer describes one account and must
        /// not be trusted or persisted. Missing fields are treated as unknown
        /// (not a conflict) so a partially-populated blob can't force a refusal.
        func describesSameAccount(as other: CredentialIdentity) -> Bool {
            if let a = accountUuid, let b = other.accountUuid, a != b { return false }
            if let a = organizationUuid, let b = other.organizationUuid, a != b { return false }
            if let a = subscriptionType, let b = other.subscriptionType, a != b { return false }
            return true
        }
    }

    /// Build a `CredentialIdentity` from a keychain token JSON + an oauthAccount.
    static func credentialIdentity(tokenJSON: String, oauthAccount: [String: AnyCodable]) -> CredentialIdentity {
        CredentialIdentity(
            subscriptionType: extractCredentials(from: tokenJSON)?.subscriptionType,
            accountUuid: oauthAccount["accountUuid"]?.value as? String,
            organizationUuid: oauthAccount["organizationUuid"]?.value as? String,
            email: oauthAccount["emailAddress"]?.value as? String
        )
    }

    /// Whether the live credential pair is consistent with the account's
    /// known-good backup fingerprint. Returns `true` when no prior backup exists
    /// (nothing to contradict — first capture after a clean login) and when the
    /// live pair `describesSameAccount(as:)` the backup. Returns `false` only on
    /// a positive conflict, so a desynced live slot is never persisted or
    /// trusted over the stored known-good credentials.
    func liveCredentialsConsistentWithBackup(accountId: String, liveToken: String, liveOAuth: [String: AnyCodable]) async -> Bool {
        guard let backup = await KeychainService.shared.getAccountBackup(forAccountId: accountId) else {
            return true // no known-good yet; the login/add flow already vouched
        }
        let live = Self.credentialIdentity(tokenJSON: liveToken, oauthAccount: liveOAuth)
        let known = Self.credentialIdentity(tokenJSON: backup.token, oauthAccount: backup.oauthAccount)
        let ok = live.describesSameAccount(as: known)
        if !ok {
            log.error("[identity] Live credentials desynced vs backup for \(accountId): live(sub=\(live.subscriptionType ?? "nil"), org=\(live.organizationUuid ?? "nil")) != known(sub=\(known.subscriptionType ?? "nil"), org=\(known.organizationUuid ?? "nil"))")
        }
        return ok
    }

    // MARK: - OAuth Token Refresh
    //
    // Performs the OAuth refresh-token grant against Claude's token endpoint
    // directly, so an expired access token can be silently revived without
    // making the user switch accounts. The endpoint URL and client_id below
    // are the same values shipped inside the public `claude` CLI binary
    // (see `strings $(which claude) | grep oauth/token`).
    private static let oauthTokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    private static let oauthClientId = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

    enum RefreshError: Error {
        /// No `refreshToken` in the stored envelope — the user must re-auth.
        case noRefreshToken
        /// Server answered `invalid_grant`: the token has been revoked or
        /// rotated past it; user must re-auth.
        case invalidGrant
        case network(String)
        case decode(String)
    }

    /// Other 4xx (429, a proxy's 403) say nothing about the token itself, so
    /// they must stay retryable instead of flagging the account for re-auth.
    static func isInvalidGrant(status: Int, body: Data) -> Bool {
        guard (400...499).contains(status),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return json["error"] as? String == "invalid_grant"
    }

    /// Refreshes the OAuth access token in-place. Reads `refreshToken` from
    /// `currentTokenJSON`, hits Claude's token endpoint, and returns a new
    /// keychain-ready JSON blob with `accessToken` / `refreshToken` /
    /// `expiresAt` replaced and every other field (`scopes`, `subscriptionType`,
    /// `rateLimitTier`, …) preserved.
    ///
    /// Caller is responsible for writing `mergedJSON` back via
    /// `KeychainService.writeClaudeToken` (active account) or
    /// `saveAccountBackup` (inactive account).
    func refreshOAuthToken(currentTokenJSON: String) async throws -> (accessToken: String, mergedJSON: String) {
        guard let data = currentTokenJSON.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var oauth = root["claudeAiOauth"] as? [String: Any],
              let refreshToken = oauth["refreshToken"] as? String,
              !refreshToken.isEmpty
        else {
            log.warning("[refreshOAuthToken] No refresh_token in stored envelope")
            throw RefreshError.noRefreshToken
        }

        var req = URLRequest(url: Self.oauthTokenURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let payload: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": Self.oauthClientId,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        log.info("[refreshOAuthToken] POST \(Self.oauthTokenURL.absoluteString)")

        let respData: Data
        let response: URLResponse
        do {
            (respData, response) = try await session.data(for: req)
        } catch {
            log.error("[refreshOAuthToken] Network error: \(error.localizedDescription)")
            throw RefreshError.network(error.localizedDescription)
        }

        let http = response as? HTTPURLResponse
        guard http?.statusCode == 200 else {
            let bodyPreview = String(data: respData, encoding: .utf8)?.prefix(300) ?? ""
            let status = http?.statusCode ?? -1
            log.error("[refreshOAuthToken] HTTP \(status): \(bodyPreview)")
            if Self.isInvalidGrant(status: status, body: respData) {
                throw RefreshError.invalidGrant
            }
            throw RefreshError.network("HTTP \(status)")
        }

        struct RefreshResponse: Decodable {
            let accessToken: String
            let refreshToken: String?
            let expiresIn: Int?
            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case refreshToken = "refresh_token"
                case expiresIn = "expires_in"
            }
        }
        let parsed: RefreshResponse
        do {
            parsed = try JSONDecoder().decode(RefreshResponse.self, from: respData)
        } catch {
            log.error("[refreshOAuthToken] Decode failed: \(error.localizedDescription)")
            throw RefreshError.decode(error.localizedDescription)
        }

        oauth["accessToken"] = parsed.accessToken
        if let newRefresh = parsed.refreshToken { oauth["refreshToken"] = newRefresh }
        if let ttlSeconds = parsed.expiresIn {
            // Keep the format the keychain blob already uses: ms since epoch.
            oauth["expiresAt"] = Int((Date().timeIntervalSince1970 + Double(ttlSeconds)) * 1000)
        }
        root["claudeAiOauth"] = oauth

        guard let mergedData = try? JSONSerialization.data(withJSONObject: root),
              let mergedJSON = String(data: mergedData, encoding: .utf8) else {
            throw RefreshError.decode("re-serialize")
        }

        log.info("[refreshOAuthToken] OK, ttl=\(parsed.expiresIn ?? 0)s, rotatedRefresh=\(parsed.refreshToken != nil)")
        return (parsed.accessToken, mergedJSON)
    }

    // MARK: - Account Switching

    /// Switches credentials and verifies. Returns the verified `AuthStatus`
    /// so the caller can avoid running `claude auth status` a second time.
    @discardableResult
    func switchAccount(from currentAccount: Account, to targetAccount: Account, liveCredentialIsSource: Bool) async throws -> AuthStatus {
        let keychain = KeychainService.shared

        log.info("[switchAccount] Switching from \(currentAccount.id) to \(targetAccount.id)")

        // Read the source live credentials once: used to refresh the source
        // backup (Step 1) and to roll back Step 3 if it half-completes.
        var sourceToken = await keychain.readClaudeToken()
        let sourceOAuth = await keychain.readOAuthAccount()

        log.info("[switchAccount] Step 1: Backing up current account...")
        if liveCredentialIsSource {
            // The live credential is the newest copy of this account's rotating
            // grant, so overwriting it unsaved can strand the account.
            let saved = await backUpLiveCredential(for: currentAccount)
            guard !Self.mustAbortSwitch(sourceSaved: saved, liveToken: sourceToken) else {
                log.error("[switchAccount] Step 1: ABORT: could not back up the current account")
                throw ClaudeServiceError.sourceBackupFailed(email: currentAccount.email)
            }
            log.info("[switchAccount] Step 1: Backup saved: \(saved)")
        } else {
            log.warning("[switchAccount] Step 1: Live credential is not confirmed to be \(currentAccount.email)'s; skipping its backup")
        }

        log.info("[switchAccount] Step 2: Reading backup for target account...")
        guard let targetBackup = await keychain.getAccountBackup(forAccountId: targetAccount.id.uuidString) else {
            log.error("[switchAccount] Step 2: No backup found for target account!")
            throw ClaudeServiceError.noTokenForAccount(targetAccount.id.uuidString)
        }
        let targetEmail = (targetBackup.oauthAccount["emailAddress"]?.value as? String) ?? "?"
        log.info("[switchAccount] Step 2: Target backup found (email=\(targetEmail))")
        guard targetBackup.hasUsableCredentials else {
            log.error("[switchAccount] Step 2: Target backup carries no OAuth secret")
            throw ClaudeServiceError.backupCredentialsUnusable(email: targetAccount.email)
        }
        if !liveCredentialIsSource {
            await salvageForeignLiveToken(restoring: targetBackup, accountId: targetAccount.id.uuidString)
        }

        // Step 3 replaces the live credentials before Step 4 can judge them, so
        // a rejected switch would otherwise sign out of the source account too.
        func rollback(after reason: String) async {
            guard let sourceToken, let sourceOAuth else {
                log.error("[switchAccount] Rollback after \(reason) skipped: source credentials weren't captured")
                return
            }
            let tokenRestored = await keychain.writeClaudeToken(sourceToken)
            let oauthRestored = await keychain.writeOAuthAccount(sourceOAuth)
            log.info("[switchAccount] Rolled back after \(reason): token=\(tokenRestored), oauthAccount=\(oauthRestored)")
        }

        // A running Claude Code session may have rotated the credential since
        // Step 1 saved it.
        if liveCredentialIsSource, let latest = await keychain.readClaudeToken(), latest != sourceToken {
            let saved = await backUpLiveCredential(for: currentAccount)
            guard !Self.mustAbortSwitch(sourceSaved: saved, liveToken: latest) else {
                throw ClaudeServiceError.sourceBackupFailed(email: currentAccount.email)
            }
            sourceToken = latest
        }

        // Write both target values. A half-written switch (new token but old
        // oauthAccount, or vice-versa) leaves the keychain desynced, and the
        // next switch would then back up the wrong account's token. Write
        // oauthAccount first, token second, and undo the first if the second
        // fails so we never persist a mismatched token/oauthAccount pair.
        log.info("[switchAccount] Step 3: Writing target credentials...")
        guard await keychain.writeOAuthAccount(targetBackup.oauthAccount) else {
            log.error("[switchAccount] Step 3: Failed to write oauthAccount to ~/.claude.json!")
            throw ClaudeServiceError.oauthAccountWriteFailed
        }
        guard await keychain.writeClaudeToken(targetBackup.token) else {
            log.error("[switchAccount] Step 3: Failed to write token; rolling back oauthAccount to keep source consistent")
            if let sourceOAuth { _ = await keychain.writeOAuthAccount(sourceOAuth) }
            throw ClaudeServiceError.keychainWriteFailed
        }
        log.info("[switchAccount] Step 3: Both token and oauthAccount written")

        log.info("[switchAccount] Step 4: Verifying with `claude auth status`...")
        let status: AuthStatus
        do {
            status = try await getAuthStatus()
        } catch {
            log.error("[switchAccount] Step 4: Could not read auth status: \(error.localizedDescription)")
            await rollback(after: "the verification call failed")
            throw error
        }
        guard status.loggedIn else {
            log.error("[switchAccount] Step 4: Not logged in after switch!")
            await rollback(after: "the CLI reported no login")
            throw ClaudeServiceError.switchVerificationFailed
        }
        if status.email != targetAccount.email {
            log.error("[switchAccount] Step 4: Logged in as \(status.email ?? "nil") instead of \(targetAccount.email)")
            await rollback(after: "the CLI reported a different account")
            throw ClaudeServiceError.switchWrongAccount(expected: targetAccount.email, actual: status.email ?? "unknown")
        }
        log.info("[switchAccount] Step 4: Switch verified — logged in as \(status.email ?? "")")
        return status
    }

    /// Authoritatively confirm the identity of the *live* Claude token by
    /// asking the CLI (`claude auth status`). The token blob itself carries no
    /// email, and `~/.claude.json`'s `oauthAccount` lives in a *different* store
    /// than the keychain token — the two can desync (e.g. the real Claude Code
    /// switches accounts out from under us), so trusting `oauthAccount.email`
    /// alone can pair a foreign token with an account's backup slot. This check
    /// reflects the identity the server actually attributes to the live token.
    /// Returns false (refuses to vouch) on any mismatch or error.
    /// A live token with blanked secrets holds nothing to lose; blocking on it
    /// would leave no way off a signed-out account.
    static func mustAbortSwitch(sourceSaved: Bool, liveToken: String?) -> Bool {
        guard !sourceSaved else { return false }
        guard let liveToken else { return true }
        return AccountBackup(token: liveToken, oauthAccount: [:]).hasUsableCredentials
    }

    private func liveTokenIdentityMatches(_ expectedEmail: String) async -> Bool {
        do {
            let status = try await getAuthStatus()
            guard status.loggedIn, let email = status.email else {
                log.warning("[identity] `auth status` reports not-logged-in; not trusting live token as \(expectedEmail)")
                return false
            }
            guard email == expectedEmail else {
                log.error("[identity] live token belongs to \(email), not \(expectedEmail) — refusing to use it")
                return false
            }
            return true
        } catch {
            log.warning("[identity] `auth status` failed (\(error.localizedDescription)); not trusting live token as \(expectedEmail)")
            return false
        }
    }

    /// Store the live token as `account`'s. The caller has established through
    /// the credential anchor that it is. `~/.claude.json` may still name someone
    /// else, so its block is kept only when it agrees; otherwise the identity
    /// already on file stays, and a later switch can't write a foreign one.
    func backUpLiveCredential(for account: Account) async -> Bool {
        let keychain = KeychainService.shared
        let accountId = account.id.uuidString
        guard let token = await keychain.readClaudeToken() else { return false }

        let liveOAuth = await keychain.readOAuthAccount()
        let oauthAccount = liveOAuth?["emailAddress"]?.value as? String == account.email
            ? liveOAuth
            : await keychain.getAccountBackup(forAccountId: accountId)?.oauthAccount
        guard let oauthAccount else {
            log.error("[backUpLive] No identity on file for \(accountId)")
            return false
        }
        guard AccountBackup(token: token, oauthAccount: oauthAccount).hasUsableCredentials else {
            log.error("[backUpLive] Live token for \(accountId) carries no OAuth secret; keeping the stored backup")
            return false
        }
        return await keychain.saveAccountBackup(token: token, oauthAccount: oauthAccount, forAccountId: accountId)
    }

    /// When the live token's owner can't be confirmed, it may still be the
    /// newest copy of someone's rotating refresh token: that account's backup
    /// was rotated past while it was active. Overwriting the slot would lose it
    /// and force a re-auth, so move it into the owner's backup first.
    private func salvageForeignLiveToken(restoring backup: AccountBackup, accountId: String) async {
        let keychain = KeychainService.shared
        guard let liveToken = await keychain.readClaudeToken() else { return }

        var others: [(id: String, backup: AccountBackup)] = []
        for id in await keychain.backedUpAccountIds() where id != accountId {
            if let other = await keychain.getAccountBackup(forAccountId: id) {
                others.append((id, other))
            }
        }
        guard let targetId = Self.salvageTargetId(
            liveToken: liveToken,
            restoringToken: backup.token,
            otherBackups: others.map { (id: $0.id, token: $0.backup.token) }
        ), let target = others.first(where: { $0.id == targetId }) else { return }

        let saved = await keychain.saveAccountBackup(token: liveToken, oauthAccount: target.backup.oauthAccount, forAccountId: targetId)
        log.info("[restore] Salvaged live token into backup of \(targetId): \(saved)")
    }

    /// The account a foreign live token belongs to. The plan in the token blob
    /// is the only identity it carries, so an ambiguous match returns nil rather
    /// than risk filing the token under the wrong account.
    static func salvageTargetId(liveToken: String, restoringToken: String, otherBackups: [(id: String, token: String)]) -> String? {
        guard let live = extractCredentials(from: liveToken),
              let plan = live.subscriptionType,
              extractCredentials(from: restoringToken)?.subscriptionType != plan else { return nil }

        let owners = otherBackups.filter { extractCredentials(from: $0.token)?.subscriptionType == plan }
        guard owners.count == 1, let owner = owners.first else { return nil }

        if let liveExpiry = live.expiresAt,
           let ownerExpiry = extractCredentials(from: owner.token)?.expiresAt,
           liveExpiry < ownerExpiry {
            return nil
        }
        return owner.id
    }

    /// Capture the current Claude auth token + oauthAccount and associate with an account.
    ///
    /// `expectedEmail` is the account we believe is currently active. Before
    /// saving we require BOTH the live `oauthAccount` email AND an authoritative
    /// `claude auth status` identity to equal `expectedEmail` — otherwise a
    /// moment of desynced app/CLI state can write account A's credentials into
    /// account B's backup slot (the bug that made a personal-Max account report
    /// a team subscription and team limits).
    /// `authoritative` marks captures that follow an explicit, just-completed
    /// `claude auth login` for `expectedEmail` (add / re-auth flows): the live
    /// slot IS the new truth and must reset the stored baseline even if it
    /// conflicts with a stale/contaminated backup. Opportunistic captures
    /// (backing up the current account before switching away) leave it `false`,
    /// so a desynced live slot can never overwrite a known-good backup.
    func captureCurrentCredentials(forAccountId accountId: String, expectedEmail: String, authoritative: Bool = false) async -> Bool {
        log.info("[capture] Capturing credentials for account \(accountId) (expect \(expectedEmail))...")
        let keychain = KeychainService.shared

        // Authoritative identity gate: confirm the live token really belongs to
        // `expectedEmail` via the server before we stash it. Checking only the
        // `~/.claude.json` oauthAccount email (below) is not enough — that file
        // and the keychain token can desync, which is how a team token once got
        // saved under a personal-Max account's backup slot.
        guard await liveTokenIdentityMatches(expectedEmail) else {
            log.error("[capture] Live identity check failed for \(expectedEmail); refusing to save backup")
            return false
        }

        guard let token = await keychain.readClaudeToken() else {
            log.error("[capture] Failed: no token found in keychain")
            return false
        }
        guard let oauthAccount = await keychain.readOAuthAccount() else {
            log.error("[capture] Failed: no oauthAccount found in ~/.claude.json")
            return false
        }
        let email = (oauthAccount["emailAddress"]?.value as? String) ?? "?"
        guard email == expectedEmail else {
            log.warning("[capture] Identity mismatch: live account is \(email) but expected \(expectedEmail); refusing to save backup")
            return false
        }
        // Even with the email agreeing, the live token blob and oauthAccount can
        // describe different accounts (a CLI-induced desync). For opportunistic
        // captures, if we already hold a known-good backup, refuse to overwrite
        // it with a live pair that conflicts on plan/account/org — that is
        // exactly how a team token once got persisted under a max account's
        // slot. Authoritative captures (post-login/re-auth) skip this: they are
        // meant to reset the baseline.
        if !authoritative,
           await !liveCredentialsConsistentWithBackup(accountId: accountId, liveToken: token, liveOAuth: oauthAccount) {
            log.error("[capture] Live credentials desynced vs known-good backup for \(expectedEmail); refusing to overwrite")
            return false
        }
        log.info("[capture] Token + oauthAccount found (email=\(email)), saving backup...")
        let result = await keychain.saveAccountBackup(token: token, oauthAccount: oauthAccount, forAccountId: accountId)
        log.info("[capture] Save result: \(result)")
        return result
    }

    /// Run `claude auth login` which opens browser for OAuth.
    func login() async throws {
        log.info("[login] Starting `claude auth login`... (will open browser)")
        defer { loginProcess.withLockUnchecked { $0 = nil } }
        _ = try await runClaude(args: ["auth", "login"], timeout: 600) { [loginProcess] process in
            loginProcess.withLockUnchecked { $0 = process }
        }
        log.info("[login] `claude auth login` process exited")

        try await Task.sleep(for: .seconds(1))
        log.info("[login] Post-login delay complete, ready for token capture")
    }

    /// Run `claude auth logout`
    /// Terminate a `claude auth login` still waiting for the browser.
    func cancelLogin() {
        loginProcess.withLockUnchecked { process in
            if process?.isRunning == true { process?.terminate() }
        }
    }

    func logout() async throws {
        log.info("[logout] Running `claude auth logout`...")
        _ = try await runClaude(args: ["auth", "logout"])
        log.info("[logout] Logout complete")
    }

    // MARK: - Version

    /// Run `<path> --version` and return the first semver-looking token.
    /// Returns nil on launch failure, non-zero exit, or no version found.
    static func readVersion(at path: String) async -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let stdout = Pipe()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = ["--version"]
                process.standardOutput = stdout
                process.standardError = Pipe()

                // Inject same PATH augmentation as runClaude so NVM-installed
                // claude can find `node` when invoked here.
                var env = ProcessInfo.processInfo.environment
                let homeDir = NSHomeDirectory()
                var extraPaths = [
                    "/opt/homebrew/bin",
                    "/usr/local/bin",
                    "\(homeDir)/.local/bin",
                    "\(homeDir)/.npm-global/bin"
                ]
                let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                let resolvedBinDir = URL(fileURLWithPath: resolved).deletingLastPathComponent().path
                extraPaths.insert(resolvedBinDir, at: 0)
                let existingPath = env["PATH"] ?? "/usr/bin:/bin"
                env["PATH"] = (extraPaths + [existingPath]).joined(separator: ":")
                env["HOME"] = homeDir
                process.environment = env

                do {
                    try process.run()
                } catch {
                    log.warning("[readVersion] launch failed for \(path): \(error.localizedDescription)")
                    continuation.resume(returning: nil)
                    return
                }

                let deadline = Date().addingTimeInterval(5.0)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if process.isRunning {
                    process.terminate()
                    log.warning("[readVersion] timed out for \(path)")
                    continuation.resume(returning: nil)
                    return
                }

                guard process.terminationStatus == 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                let raw = String(data: data, encoding: .utf8) ?? ""
                continuation.resume(returning: Self.extractSemver(from: raw))
            }
        }
    }

    /// Fetch the latest published claude-code version. Returns nil on any failure.
    static func fetchLatestVersion() async -> String? {
        guard let url = URL(string: "https://downloads.claude.ai/claude-code-releases/latest") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5.0
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                log.warning("[fetchLatestVersion] non-200 response")
                return nil
            }
            let raw = String(data: data, encoding: .utf8) ?? ""
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // Strict: the entire body must BE a semver. Protects against the CDN
            // returning an HTML error page with 200 status that happens to contain
            // dotted numbers (CSS dimensions, version strings in copy, etc.).
            return Self.isPureSemver(trimmed) ? trimmed : nil
        } catch {
            log.warning("[fetchLatestVersion] error: \(error.localizedDescription)")
            return nil
        }
    }

    /// True if the whole string is ASCII digits separated by dots (e.g. "1.0.42", "2.1.139").
    private static func isPureSemver(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 32 else { return false }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        for p in parts {
            guard !p.isEmpty else { return false }
            for ch in p {
                guard ch.isASCII, ch.isNumber else { return false }
            }
        }
        return true
    }

    /// Extract the first dotted-ASCII-numeric token from a string (e.g. "1.0.42" out of "1.0.42 (Claude Code)").
    private static func extractSemver(from text: String) -> String? {
        let allowed: (Character) -> Bool = { $0.isASCII && ($0.isNumber || $0 == ".") }
        for token in text.split(whereSeparator: { !allowed($0) }) {
            let s = String(token)
            guard isPureSemver(s) else { continue }
            return s
        }
        return nil
    }

    // MARK: - CLI Runner

    private func runClaude(
        args: [String],
        timeout: TimeInterval = 60,
        acceptedExitCodes: Set<Int32> = [0],
        onLaunch: (@Sendable (Process) -> Void)? = nil
    ) async throws -> String {
        let claudePath = self.claudePath
        let env = Self.buildEnvironment(claudePath: claudePath)
        log.debug("[runClaude] Running: \(claudePath) \(args.joined(separator: " "))")
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let pipe = Pipe()

                process.executableURL = URL(fileURLWithPath: claudePath)
                process.arguments = args
                process.standardOutput = pipe
                process.standardError = pipe
                process.environment = env

                do {
                    try process.run()
                    onLaunch?(process)
                    let result = ProcessWaiter.waitUntilExit(process, capturing: pipe, timeout: timeout)
                    let output = String(data: result.output, encoding: .utf8) ?? ""

                    guard result.completed else {
                        log.error("[runClaude] Timed out after \(Int(timeout))s")
                        continuation.resume(throwing: ClaudeServiceError.cliError("timed out after \(Int(timeout))s"))
                        return
                    }

                    if acceptedExitCodes.contains(process.terminationStatus) {
                        log.debug("[runClaude] Completed (exit \(process.terminationStatus)), output length: \(output.count)")
                        continuation.resume(returning: output)
                    } else {
                        log.error("[runClaude] Failed (exit \(process.terminationStatus))")
                        continuation.resume(throwing: ClaudeServiceError.cliError("exit \(process.terminationStatus)"))
                    }
                } catch {
                    log.error("[runClaude] Process launch failed: \(error.localizedDescription)")
                    continuation.resume(throwing: ClaudeServiceError.processLaunchFailed(error))
                }
            }
        }
    }
}

// MARK: - Errors

enum ClaudeServiceError: LocalizedError {
    case invalidOutput
    case cliError(String)
    case processLaunchFailed(Error)
    case noTokenForAccount(String)
    case keychainWriteFailed
    case oauthAccountWriteFailed
    case switchVerificationFailed
    case switchWrongAccount(expected: String, actual: String)
    case backupCredentialsUnusable(email: String)
    case sourceBackupFailed(email: String)

    var errorDescription: String? {
        switch self {
        case .sourceBackupFailed(let email):
            return String(localized: "Couldn't save the sign-in of \(email), so nothing was switched.", bundle: L10n.bundle)
        case .backupCredentialsUnusable(let email):
            return String(localized: "The stored credentials for \(email) are empty. Use re-authenticate to sign in again.", bundle: L10n.bundle)
        case .invalidOutput:
            return "Invalid output from Claude CLI"
        case .cliError(let msg):
            return "Claude CLI error: \(msg)"
        case .processLaunchFailed(let error):
            return "Failed to launch Claude: \(error.localizedDescription)"
        case .noTokenForAccount:
            return "No stored backup for target account"
        case .keychainWriteFailed:
            return "Failed to write token to keychain"
        case .oauthAccountWriteFailed:
            return "Failed to write oauthAccount to ~/.claude.json"
        case .switchVerificationFailed:
            return "Account switch verification failed"
        case .switchWrongAccount(let expected, let actual):
            return "Switch failed: expected \(expected) but got \(actual). Try removing and re-adding the account."
        }
    }
}

import SwiftUI
import Combine

private let log = FileLog("AppState")

/// Central app state managing accounts, usage data, and active sessions.
@MainActor
final class AppState: ObservableObject {
    // MARK: - Published State

    @Published var accounts: [Account] = []
    @Published var activeAccount: Account?
    @Published var accountUsage: [UUID: UsageAPIResponse] = [:]
    @Published var activeSessions: [SessionInfo] = []
    @Published var isLoading = false
    @Published private(set) var isStatisticsLoading = false
    @Published var isLoggingIn = false
    @Published var errorMessage: String?
    @Published var claudeAvailable = false
    @Published var lastUsageRefresh: Date?
    @Published var costSummary: CostSummary = .empty
    @Published var activityStats: ActivityStats = .empty
    @Published var usageSummary: UsageSummary = .empty
    @Published var recentActivity: [DailyActivity] = []
    private(set) var hasStatisticsSnapshot = false

    struct UsageErrorState {
        let isExpired: Bool
        let isRateLimited: Bool
        let message: String
    }

    @Published var accountUsageErrors: [UUID: UsageErrorState] = [:]

    /// Account ids that have a usable credential backup. Consumed by the
    /// Accounts tab so `body` never awaits the Keychain. Refreshed only when the
    /// set can have changed — never on the periodic poll.
    @Published var accountsWithBackups: Set<UUID> = []

    // MARK: - Services

    private let claudeService = ClaudeService.shared
    private let statsParser = StatsParser.shared
    private let costParser = CostParser.shared
    private let activityParser = ActivityParser.shared
    private let keychain = KeychainService.shared

    /// Ties the live keychain credential to the account that owns it, so neither
    /// usage attribution nor a backup has to trust `~/.claude.json`'s identity
    /// block, which any running Claude Code session can rewrite.
    private let credentialAnchor = CredentialAnchorStore()

    private let accountsKey = "com.ccswitcher.accounts"
    private var refreshTimer: Timer?

    /// Debounce token for `saveAccounts` — small mutations like `lastUsed`
    /// shouldn't trigger a synchronous JSONEncoder + UserDefaults write.
    private var pendingSaveTask: Task<Void, Never>?
    private var statisticsGeneration = UUID()
    private var lastStatisticsSnapshotAt: Date?
    private var statisticsWaiters: [CheckedContinuation<Void, Never>] = []
    private static let statisticsMinInterval: TimeInterval = 60
    private var accountRefreshGeneration = UUID()

    /// Set by `ProviderHub` at init. `refresh()` and `updateAccountLabel`
    /// call this instead of writing the widget snapshot directly — only the
    /// hub knows whether Claude is the active provider.
    var didRefresh: (() -> Void)?

    /// True when the popover is visible. While false, the auto-refresh timer
    /// pauses so we don't spend CPU/network when the user can't see the UI.
    private var menuVisible: Bool = false

    private var refreshIntervalSeconds: TimeInterval = 300

    /// Per-account back-off: when a usage request returns 429, the account
    /// is excluded from `fetchAllAccountUsage` until this date passes.
    /// Cleared on success.
    private var accountUsageRateLimitedUntil: [UUID: Date] = [:]

    /// The refresh_token the OAuth server rejected (`invalid_grant`), per
    /// account. Re-trying the same broken token just wastes requests and is the
    /// fastest way to trip the usage endpoint's 429, so the account is skipped
    /// while its stored token is still this one. Any new token (re-auth, a
    /// salvage, the CLI writing the live slot) is retried on the next poll.
    private var accountRejectedRefreshToken: [UUID: String] = [:]

    /// Per-account timestamp of the last usage fetch attempt. Inactive
    /// accounts change slowly and don't need polling every cycle, so they are
    /// skipped unless `Self.inactiveUsageMinInterval` has elapsed (or the
    /// caller forces). The active account is always fetched.
    private var accountUsageLastAttempt: [UUID: Date] = [:]
    private static let inactiveUsageMinInterval: TimeInterval = 15 * 60

    /// In-flight refresh tasks keyed by accountId. Two simultaneous
    /// `fetchAllAccountUsage` invocations on the same expired token would
    /// otherwise both call `refreshOAuthToken`; the first one would consume
    /// the refresh_token and the second would get `invalid_grant`. By
    /// awaiting an existing in-flight task we collapse those into one POST.
    private var inFlightRefresh: [UUID: Task<Bool, Never>] = [:]

    /// Global throttle. `fetchAllAccountUsage` is a no-op if `refresh()` was
    /// called less than `Self.usageMinInterval` ago — this stops the menu-
    /// open + manual-button + timer combo from stacking up bursts of N
    /// parallel requests against the rate-limited usage endpoint.
    private var lastUsageFetchAttempt: Date?
    private static let usageMinInterval: TimeInterval = 30
    /// Cap on concurrent in-flight usage requests inside one fetch round.
    private static let usageMaxConcurrency = 3

    /// When each account's usage was last read successfully.
    private var accountUsageSampledAt: [UUID: Date] = [:]

    // MARK: - Auto-switch

    private var isSwitching = false

    /// Written by SettingsView via @AppStorage.
    private var autoSwitchEnabled: Bool {
        UserDefaults.standard.bool(forKey: "autoSwitchEnabled")
    }

    private var autoSwitchThreshold: Double {
        let stored = UserDefaults.standard.double(forKey: "autoSwitchThreshold")
        return stored == 0 ? 90 : stored
    }

    /// A candidate must sit this far below the threshold, so two accounts
    /// hovering at the line never ping-pong.
    private static let autoSwitchHysteresis: Double = 10
    private static let autoSwitchCooldown: TimeInterval = 300

    private var lastAutoSwitchAt: Date?
    private var isEvaluatingAutoSwitch = false

    // MARK: - Initialization

    init() {
        log.info("[init] Loading accounts from UserDefaults...")
        loadAccounts()
        log.info("[init] Loaded \(self.accounts.count) accounts, active: \(self.activeAccount?.id.uuidString ?? "none")")

        // Hydrate from last-known widget snapshot so the UI has something to
        // show before the first refresh completes.
        hydrateFromWidgetCache()

        // Run the (non-essential) keychain health diagnostic once at startup,
        // off the main thread. Used to run on every refresh — totally
        // unnecessary every 5 minutes.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            Task.detached(priority: .background) { [weak self] in
                await self?.diagnoseTokenHealth()
                await self?.refreshBackupPresence()
            }
        }
    }

    // MARK: - Refresh

    /// Refresh all derived state.
    /// - Parameter knownStatus: pass a freshly-obtained `AuthStatus` to skip
    ///   re-running `claude auth status` (an expensive CLI fork). Used by
    ///   `switchTo` and `loginNewAccount` to avoid double-querying.
    func refresh(knownStatus: AuthStatus? = nil, force: Bool = false) async {
        let cycleStart = Date()
        await runRefresh(knownStatus: knownStatus, force: force)
        // A skipped or superseded refresh must not decide anything.
        guard let lastUsageRefresh, lastUsageRefresh >= cycleStart else { return }
        await evaluateAutoSwitch(cycleStart: cycleStart)
    }

    private func runRefresh(knownStatus: AuthStatus?, force: Bool) async {
        guard !isLoggingIn else {
            log.info("[refresh] Skipping: login in progress")
            return
        }
        guard let accountRefreshGeneration = beginAccountRefresh(
            force: force,
            hasKnownStatus: knownStatus != nil
        ) else {
            log.info("[refresh] Skipping overlapping automatic refresh")
            return
        }
        defer { finishAccountRefresh(generation: accountRefreshGeneration) }
        errorMessage = nil

        if let knownStatus {
            claudeAvailable = true
            await updateActiveAccount(from: knownStatus)
        } else {
            claudeAvailable = await claudeService.isClaudeAvailable()
            log.info("[refresh] Claude available: \(self.claudeAvailable)")

            if claudeAvailable {
                do {
                    let status = try await claudeService.getAuthStatus()
                    await updateActiveAccount(from: status)
                } catch {
                    log.error("[refresh] getAuthStatus failed: \(error.localizedDescription)")
                    errorMessage = error.localizedDescription
                }
            }
        }

        // Login/switch/reauth pass `knownStatus` — those flows have to refresh
        // immediately because account state actually changed. The user-clicked
        // refresh button passes `force: true` for the same reason.
        await fetchAllAccountUsage(force: force || knownStatus != nil)
        guard self.accountRefreshGeneration == accountRefreshGeneration else { return }
        lastUsageRefresh = Date()

        // Stats come from ~/.claude JSON caches (synchronous, cheap).
        usageSummary = statsParser.getUsageSummary()
        recentActivity = statsParser.getRecentActivity(days: 7)
        activeSessions = statsParser.getActiveSessions()

        while force, isStatisticsLoading {
            await waitForStatisticsRefresh()
            guard self.accountRefreshGeneration == accountRefreshGeneration else { return }
        }
        let statisticsStartedAt = Date()
        guard let statisticsGeneration = beginStatisticsRefresh(force: force, now: statisticsStartedAt) else {
            didRefresh?()
            return
        }

        // Heavy JSONL parsing: walk the filesystem once via the shared cache,
        // then pull aggregated outputs. The cache actor runs off the main
        // thread, so awaiting these does not block the UI.
        await SessionParseCacheV2.shared.refreshFromFilesystem()
        let cost = await costParser.getCostSummary()
        let activity = await activityParser.getTodayStats()
        await SessionParseCacheV2.shared.releaseResidentData()
        guard self.statisticsGeneration == statisticsGeneration else { return }
        costSummary = cost
        activityStats = activity
        finishStatisticsRefresh(generation: statisticsGeneration, snapshotAt: statisticsStartedAt)

        log.info("[refresh] Usage: weekly=\(self.usageSummary.weeklyMessages) msgs, \(self.activeSessions.count) active sessions, today=$\(String(format: "%.2f", cost.todayCost)) turns=\(activity.conversationTurns)")

        didRefresh?()
    }

    func beginStatisticsRefresh(force: Bool, now: Date = Date()) -> UUID? {
        isLoading = false
        // A widget snapshot only contains today's headline, never the daily
        // series. Rebuild the series once after launch so Costs cannot present
        // a cached total as though it were complete history.
        let isFresh = lastStatisticsSnapshotAt.map {
            Calendar.current.isDate($0, inSameDayAs: now)
                && now.timeIntervalSince($0) >= 0
                && now.timeIntervalSince($0) < Self.statisticsMinInterval
        } ?? false
        guard (force || !hasStatisticsSnapshot || !isFresh), !isStatisticsLoading else { return nil }
        let generation = UUID()
        statisticsGeneration = generation
        isStatisticsLoading = true
        return generation
    }

    func beginAccountRefresh(force: Bool, hasKnownStatus: Bool = false) -> UUID? {
        guard force || hasKnownStatus || !isLoading else { return nil }
        let generation = UUID()
        accountRefreshGeneration = generation
        isLoading = true
        return generation
    }

    func finishAccountRefresh(generation: UUID) {
        guard accountRefreshGeneration == generation else { return }
        isLoading = false
    }

    private func waitForStatisticsRefresh() async {
        guard isStatisticsLoading else { return }
        await withCheckedContinuation { statisticsWaiters.append($0) }
    }

    func finishStatisticsRefresh(generation: UUID, snapshotAt: Date? = nil) {
        guard statisticsGeneration == generation else { return }
        if let snapshotAt {
            hasStatisticsSnapshot = true
            lastStatisticsSnapshotAt = snapshotAt
        }
        isStatisticsLoading = false
        let waiters = statisticsWaiters
        statisticsWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func startAutoRefresh(interval: TimeInterval = 300) {
        refreshIntervalSeconds = interval
        // The menu-bar strip (StatusItemController) is always on screen, so the
        // periodic refresh runs unconditionally rather than being gated on a
        // popover being open.
        scheduleRefreshTimer()
    }

    func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// Called when the menu bar popover is opened. Triggers an immediate
    /// refresh and (re)starts the periodic timer.
    func menuDidAppear() {
        menuVisible = true
        scheduleRefreshTimer()
    }

    /// Called when the popover is dismissed. Pauses the periodic refresh —
    /// no point spending CPU/network polling state nobody can see.
    func menuDidDisappear() {
        menuVisible = false
        stopAutoRefresh()
    }

    private func scheduleRefreshTimer() {
        stopAutoRefresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: refreshIntervalSeconds, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.refresh()
            }
        }
    }

    private func hydrateFromWidgetCache() {
        guard let cached = WidgetData.load(provider: AIProviderType.claudeCode.rawValue) else { return }
        log.info("[init] Hydrating from widget cache: today=$\(String(format: "%.2f", cached.todayCost)), turns=\(cached.conversationTurns)")
        // Only fields that map cleanly; the rest will fill in on first refresh.
        costSummary = CostSummary(todayCost: cached.todayCost, dailyCosts: [])
        activityStats = ActivityStats(
            conversationTurns: cached.conversationTurns,
            activeCodingMinutes: ActivityStats.minutes(from: cached.activeCodingTime),
            toolUsage: [:],
            linesWritten: cached.linesWritten,
            modelUsage: cached.modelUsage
        )
        lastUsageRefresh = cached.lastUpdated
    }

    // MARK: - Account Management

    func addAccount() async {
        log.info("[addAccount] Starting add current account flow...")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            log.error("[addAccount] Aborted: Claude CLI not found")
            return
        }

        do {
            let status = try await claudeService.getAuthStatus()
            guard status.loggedIn, let email = status.email else {
                errorMessage = String(localized: "Not logged in to Claude. Run 'claude auth login' first.", bundle: L10n.bundle)
                log.error("[addAccount] Aborted: not logged in")
                return
            }
            log.info("[addAccount] Current auth: logged in, sub=\(status.subscriptionType ?? "nil")")

            if accounts.contains(where: { $0.email == email }) {
                errorMessage = String(localized: "Account already exists", bundle: L10n.bundle)
                log.warning("[addAccount] Aborted: duplicate account")
                return
            }

            var account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                subscriptionType: status.subscriptionType,
                isActive: accounts.isEmpty
            )
            log.info("[addAccount] Created account model, id=\(account.id)")

            // The CLI reports the identity block, which can name an account the
            // live token doesn't belong to.
            if let ownerId = await liveCredentialOwner().credentialAccountId,
               let owner = accounts.first(where: { $0.id == ownerId }), owner.email != email {
                errorMessage = String(localized: "Claude reports \(email), but the stored sign-in still belongs to \(owner.email). Switch accounts once, then add.", bundle: L10n.bundle)
                log.error("[addAccount] Aborted: live credential belongs to \(owner.email), not \(email)")
                return
            }

            log.info("[addAccount] Capturing token from keychain...")
            let captured = await claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString, expectedEmail: account.email)
            if !captured {
                errorMessage = String(localized: "Could not capture auth token from keychain", bundle: L10n.bundle)
                log.error("[addAccount] Token capture failed!")
                return
            }
            log.info("[addAccount] Token captured successfully")
            await anchorLiveCredential(to: account.id)

            if accounts.isEmpty {
                account.isActive = true
                activeAccount = account
                log.info("[addAccount] First account, setting as active")
            }

            accounts.append(account)
            scheduleSave()
            await refreshBackupPresence()
            log.info("[addAccount] Account saved. Total accounts: \(self.accounts.count)")
        } catch {
            errorMessage = error.localizedDescription
            log.error("[addAccount] Error: \(error.localizedDescription)")
        }
    }

    func loginNewAccount() async {
        log.info("[loginNewAccount] ===== Starting login new account flow =====")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            log.error("[loginNewAccount] Aborted: Claude CLI not found")
            return
        }

        isLoggingIn = true
        errorMessage = nil

        do {
            if let current = activeAccount {
                log.info("[loginNewAccount] Step 1: Backing up current account (\(current.email))...")
                let backed = await backUpLiveCredential(as: current)
                log.info("[loginNewAccount] Step 1: Backup result: \(backed)")
            } else {
                log.info("[loginNewAccount] Step 1: No active account, skipping backup")
            }

            log.info("[loginNewAccount] Step 2: Running `claude auth login`...")
            try await claudeService.login()
            log.info("[loginNewAccount] Step 2: Login process completed")

            log.info("[loginNewAccount] Step 3: Reading post-login state...")
            let status = try await claudeService.getAuthStatus()
            guard status.loggedIn, let email = status.email else {
                errorMessage = String(localized: "Login did not complete", bundle: L10n.bundle)
                log.error("[loginNewAccount] Step 3: Not logged in after login!")
                isLoggingIn = false
                return
            }
            log.info("[loginNewAccount] Step 3: Logged in as \(email)")

            if let existing = accounts.firstIndex(where: { $0.email == email }) {
                log.info("[loginNewAccount] Step 4: Account already exists, refreshing backup")
                let existingId = accounts[existing].id
                if await claudeService.captureCurrentCredentials(forAccountId: existingId.uuidString, expectedEmail: email, authoritative: true) {
                    await anchorLiveCredential(to: existingId)
                }
                errorMessage = String(localized: "Account already exists - credentials refreshed", bundle: L10n.bundle)
                lastAutoSwitchAt = Date()
                isLoggingIn = false
                return
            }

            let account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                subscriptionType: status.subscriptionType,
                isActive: true
            )
            log.info("[loginNewAccount] Step 5: Created account, id=\(account.id)")

            let captured = await claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString, expectedEmail: account.email)
            if !captured {
                errorMessage = String(localized: "Could not capture credentials", bundle: L10n.bundle)
                log.error("[loginNewAccount] Step 5: Capture failed!")
                isLoggingIn = false
                return
            }
            await anchorLiveCredential(to: account.id)

            for i in accounts.indices {
                accounts[i].isActive = false
            }
            accounts.append(account)
            activeAccount = account
            lastAutoSwitchAt = Date()
            scheduleSave()
            await refreshBackupPresence()
            log.info("[loginNewAccount] Step 6: New account active. Total: \(self.accounts.count)")

            isLoggingIn = false
            // Pass the freshly-known status so refresh skips a second
            // `claude auth status` fork.
            await refresh(knownStatus: status)
            log.info("[loginNewAccount] ===== Login completed =====")
        } catch {
            errorMessage = error.localizedDescription
            isLoggingIn = false
            log.error("[loginNewAccount] Error: \(error.localizedDescription)")
        }
    }

    func updateAccountLabel(_ account: Account, label: String?) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        let trimmed = label?.trimmingCharacters(in: .whitespaces)
        accounts[index].customLabel = (trimmed?.isEmpty == true) ? nil : trimmed
        if accounts[index].isActive {
            activeAccount = accounts[index]
        }
        scheduleSave()
        didRefresh?()
        log.info("[updateAccountLabel] Set label for \(account.email): \(trimmed ?? "nil")")
    }

    func removeAccount(_ account: Account) {
        guard activeAccount?.id == account.id else {
            dropAccount(account)
            return
        }
        let others = accounts.filter { $0.id != account.id }
        guard !others.isEmpty else {
            dropAccount(account)
            return
        }
        // The CLI is signed in to this account, so move it away first, while the
        // model still says so: otherwise `switchTo` sees nothing to do.
        Task {
            var next = others[0]
            for candidate in others where await isSwitchable(candidate) {
                next = candidate
                break
            }
            await switchTo(next)
            guard activeAccount?.id != account.id else {
                log.warning("[removeAccount] Could not switch away from \(account.id); keeping it")
                return
            }
            dropAccount(account)
        }
    }

    private func dropAccount(_ account: Account) {
        log.info("[removeAccount] Removing account \(account.id)")
        Task { await keychain.removeAccountBackup(forAccountId: account.id.uuidString) }
        credentialAnchor.forget(accountId: account.id)
        accounts.removeAll { $0.id == account.id }
        accountUsage[account.id] = nil
        accountUsageErrors[account.id] = nil
        if activeAccount?.id == account.id { activeAccount = nil }
        scheduleSave()
        Task { await refreshBackupPresence() }
        log.info("[removeAccount] Done. Remaining accounts: \(self.accounts.count)")
    }

    func switchTo(_ account: Account) async {
        guard let currentActive = activeAccount, currentActive.id != account.id else {
            log.info("[switchTo] No switch needed (same account or no active account)")
            return
        }
        guard !isSwitching else {
            log.info("[switchTo] Another switch is in progress")
            return
        }
        isSwitching = true
        defer { isSwitching = false }

        log.info("[switchTo] ===== Switching from \(currentActive.email) to \(account.email) =====")

        guard let targetBackup = await keychain.getAccountBackup(forAccountId: account.id.uuidString) else {
            log.error("[switchTo] ABORT: no backup for target account")
            errorMessage = String(localized: "No stored credentials for \(account.email). Use re-authenticate to fix.", bundle: L10n.bundle)
            return
        }
        guard targetBackup.hasUsableCredentials else {
            log.error("[switchTo] ABORT: backup for target account carries no OAuth secret")
            errorMessage = String(localized: "The stored credentials for \(account.email) are empty. Use re-authenticate to sign in again.", bundle: L10n.bundle)
            return
        }
        guard !targetBackup.isSignInEnded(rejectedRefreshToken: accountRejectedRefreshToken[account.id]) else {
            log.error("[switchTo] ABORT: the target's sign-in has ended")
            markSignInEnded(account, backup: targetBackup)
            errorMessage = accountUsageErrors[account.id]?.message
            return
        }

        isLoading = true
        CredentialWriteGate.isBusy = true
        defer { CredentialWriteGate.isBusy = false }
        do {
            // switchAccount returns the verified status — pass it to refresh
            // so we don't fork `claude auth status` a second time.
            let liveCredentialIsSource = await liveCredentialOwner().credentialAccountId == currentActive.id
            let status = try await claudeService.switchAccount(from: currentActive, to: account, liveCredentialIsSource: liveCredentialIsSource)
            await anchorLiveCredential(to: account.id)

            for i in accounts.indices {
                accounts[i].isActive = (accounts[i].id == account.id)
                if accounts[i].id == account.id {
                    accounts[i].lastUsed = Date()
                }
            }
            activeAccount = account
            lastAutoSwitchAt = Date()
            // Not debounced: a pending quit may go through right after this.
            saveAccountsImmediate()
            CredentialWriteGate.isBusy = false

            // Fresh credentials in place — drop any stale block so usage is
            // retried immediately for the account we just switched to.
            clearUsageBlocks(for: account.id)
            await refresh(knownStatus: status)
            log.info("[switchTo] ===== Switch completed =====")
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
            log.error("[switchTo] Switch failed: \(error.localizedDescription)")
        }
    }

    /// Re-authenticate an account by running `claude auth login` and capturing fresh credentials.
    func reauthenticateAccount(_ account: Account) async {
        log.info("[reauth] ===== Re-authenticating account \(account.id) (\(account.email)) =====")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            return
        }

        isLoggingIn = true
        errorMessage = nil

        do {
            if let current = activeAccount, current.id != account.id {
                log.info("[reauth] Backing up current account before login...")
                await backUpLiveCredential(as: current)
            }

            log.info("[reauth] Running `claude auth login`...")
            try await claudeService.login()

            let status = try await claudeService.getAuthStatus()
            guard status.loggedIn, let email = status.email else {
                errorMessage = String(localized: "Login did not complete", bundle: L10n.bundle)
                isLoggingIn = false
                return
            }

            guard email == account.email else {
                errorMessage = String(localized: "Logged in as \(email), but expected \(account.email). Credentials not updated.", bundle: L10n.bundle)
                log.error("[reauth] Email mismatch: got \(email), expected \(account.email)")
                isLoggingIn = false
                return
            }

            let captured = await claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString, expectedEmail: account.email, authoritative: true)
            log.info("[reauth] Token capture result: \(captured)")
            if captured { await anchorLiveCredential(to: account.id) }

            if let index = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[index].orgName = status.orgName
                accounts[index].subscriptionType = status.subscriptionType

                for i in accounts.indices {
                    accounts[i].isActive = (i == index)
                }
                activeAccount = accounts[index]
                lastAutoSwitchAt = Date()
                scheduleSave()
            }

            // Fresh credentials captured — clear the invalid-refresh / 429
            // block so the account recovers on the next fetch instead of
            // staying stuck behind a stale back-off from the old token.
            clearUsageBlocks(for: account.id)
            await refreshBackupPresence()
            isLoggingIn = false
            await refresh(knownStatus: status)
            log.info("[reauth] ===== Re-authentication completed =====")
        } catch {
            errorMessage = error.localizedDescription
            isLoggingIn = false
            log.error("[reauth] Error: \(error.localizedDescription)")
        }
    }

    // MARK: - Auto-switch evaluation

    /// Move off the active account once it reaches the threshold. Candidates are
    /// ranked from the samples we hold, and the chosen one is re-read first when
    /// this cycle didn't sample it: inactive accounts are polled rarely, and their
    /// quota may have been spent elsewhere meanwhile.
    private func evaluateAutoSwitch(cycleStart: Date) async {
        guard autoSwitchEnabled, !isEvaluatingAutoSwitch, !isLoggingIn, !isSwitching, !isLoading,
              let active = activeAccount else { return }
        if let lastAutoSwitchAt, Date().timeIntervalSince(lastAutoSwitchAt) < Self.autoSwitchCooldown { return }

        let threshold = autoSwitchThreshold
        let activeSampledThisCycle = (accountUsageSampledAt[active.id] ?? .distantPast) >= cycleStart
        guard let activeUtil = AutoSwitchEngine.bindingUtilization(accountUsage[active.id], requireKnownWindow: !activeSampledThisCycle),
              activeUtil >= threshold else { return }

        isEvaluatingAutoSwitch = true
        defer { isEvaluatingAutoSwitch = false }

        let candidates = accounts.filter { $0.id != active.id }
        var switchable = Set<UUID>()
        for candidate in candidates where await isSwitchable(candidate) {
            switchable.insert(candidate.id)
        }
        let ranked = AutoSwitchEngine.rankedTargets(
            active: active,
            candidates: candidates,
            usageByAccount: accountUsage,
            isSwitchable: { switchable.contains($0.id) },
            activeSampledThisCycle: activeSampledThisCycle,
            threshold: threshold,
            hysteresisPct: Self.autoSwitchHysteresis
        )
        guard !ranked.isEmpty else { return }

        // The trigger reading only speaks for the account holding the live
        // credential, so an unresolved desync never moves the user.
        guard await liveCredentialOwner().credentialAccountId == active.id else {
            log.warning("[autoSwitch] Live credential is not confirmed to be the active account's; staying put")
            return
        }

        log.info("[autoSwitch] Active account at \(Int(activeUtil))% (threshold \(Int(threshold))%); \(ranked.count) candidate(s)")
        let ceiling = threshold - Self.autoSwitchHysteresis
        var freshRequestBudget = 1
        for target in ranked {
            let usage: UsageAPIResponse?
            if let sampledAt = accountUsageSampledAt[target.id], sampledAt >= cycleStart {
                usage = accountUsage[target.id]
            } else if freshRequestBudget > 0 {
                freshRequestBudget -= 1
                usage = await fetchUsageNow(for: target)
            } else {
                continue
            }

            guard let verifiedUtil = AutoSwitchEngine.bindingUtilization(usage), verifiedUtil <= ceiling else {
                log.info("[autoSwitch] Candidate \(target.id) failed verification; trying next")
                continue
            }

            // The awaits above can span a login, a refresh or a manual switch.
            guard !isLoggingIn, !isLoading, !isSwitching, activeAccount?.id == active.id else {
                log.info("[autoSwitch] State changed during verification; standing down")
                return
            }

            log.info("[autoSwitch] Switching to \(target.id), verified at \(Int(verifiedUtil))%")
            lastAutoSwitchAt = Date()
            await switchTo(target)
            return
        }
        log.info("[autoSwitch] Threshold reached but no candidate verified; staying put")
    }

    private func isSwitchable(_ account: Account) async -> Bool {
        guard accountRejectedRefreshToken[account.id] == nil,
              accountUsageErrors[account.id]?.isExpired != true,
              let backup = await keychain.getAccountBackup(forAccountId: account.id.uuidString) else { return false }
        return backup.hasUsableCredentials && !backup.isSignInEnded()
    }

    /// Show the account as signed out and stop sending its dead refresh token.
    private func markSignInEnded(_ account: Account, backup: AccountBackup) {
        accountRejectedRefreshToken[account.id] = backup.refreshToken ?? ""
        accountUsage[account.id] = nil
        accountUsageErrors[account.id] = UsageErrorState(
            isExpired: true,
            isRateLimited: false,
            message: String(localized: "The sign-in for \(account.email) has expired. Use re-authenticate to sign in again.", bundle: L10n.bundle)
        )
    }

    /// One reading from an inactive account's stored token. Never refreshes the
    /// token: a candidate that can't answer right now just isn't chosen.
    private func fetchUsageNow(for account: Account) async -> UsageAPIResponse? {
        if let until = accountUsageRateLimitedUntil[account.id], until > Date() { return nil }
        guard let tokenJSON = await keychain.getAccountBackup(forAccountId: account.id.uuidString)?.token,
              let credentials = ClaudeService.extractCredentials(from: tokenJSON) else { return nil }
        do {
            let usage = try await claudeService.getUsageLimits(accessToken: credentials.accessToken)
            accountUsage[account.id] = usage
            accountUsageSampledAt[account.id] = Date()
            accountUsageErrors[account.id] = nil
            return usage
        } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
            accountUsageRateLimitedUntil[account.id] = Date().addingTimeInterval(retryAfter)
            return nil
        } catch {
            log.info("[autoSwitch] Could not read usage for candidate \(account.id): \(error)")
            return nil
        }
    }

    // MARK: - Credential ownership

    private func liveCredentialOwner() async -> LiveCredentialOwner {
        let tokenJSON = await keychain.readClaudeToken()
        let accessToken = tokenJSON.flatMap(ClaudeService.extractAccessToken(from:))
        let claimedEmail = await keychain.readOAuthAccount()?["emailAddress"]?.value as? String
        let claimedId = claimedEmail.flatMap { email in accounts.first(where: { $0.email == email })?.id }

        var backupOwners: [String: UUID] = [:]
        for account in accounts {
            if let backup = await keychain.getAccountBackup(forAccountId: account.id.uuidString),
               let token = ClaudeService.extractAccessToken(from: backup.token) {
                backupOwners[token] = account.id
            }
        }
        return credentialAnchor.resolveOwner(accessToken: accessToken, claimedAccountId: claimedId) { backupOwners[$0] }
    }

    /// Only for the moments CCSwitcher established the pairing itself: a
    /// completed switch, login or re-auth, never on the identity block's word.
    private func anchorLiveCredential(to accountId: UUID) async {
        guard let tokenJSON = await keychain.readClaudeToken(),
              let accessToken = ClaudeService.extractAccessToken(from: tokenJSON) else { return }
        credentialAnchor.anchor(accountId: accountId, accessToken: accessToken)
    }

    /// Back up the live credential as `account`'s, but only when it really is.
    @discardableResult
    private func backUpLiveCredential(as account: Account) async -> Bool {
        guard await liveCredentialOwner().credentialAccountId == account.id else {
            log.warning("[capture] Live credential is not confirmed to be \(account.email)'s; skipping backup")
            return false
        }
        return await claudeService.backUpLiveCredential(for: account)
    }

    // MARK: - Usage

    /// Clear all per-account usage blocks (429 back-off, invalid-refresh flag,
    /// poll throttle) for one account. Called when the user explicitly re-issues
    /// that account's credentials (switch / re-auth) so the fresh token is
    /// retried on the very next fetch instead of staying stuck behind a stale
    /// block. Other accounts are left untouched.
    private func clearUsageBlocks(for accountId: UUID) {
        accountUsageRateLimitedUntil[accountId] = nil
        accountRejectedRefreshToken[accountId] = nil
        accountUsageLastAttempt[accountId] = nil
    }

    private func fetchAllAccountUsage(force: Bool = false) async {
        // Global throttle: collapse menu-open + manual-button + timer bursts
        // into one call per `usageMinInterval`. `force` lets login/switch
        // flows refresh immediately when account state actually changed.
        let now = Date()
        if !force, let last = lastUsageFetchAttempt, now.timeIntervalSince(last) < Self.usageMinInterval {
            log.debug("[fetchUsage] Skipped (cooldown — last attempt \(Int(now.timeIntervalSince(last)))s ago)")
            return
        }
        lastUsageFetchAttempt = now

        // Collect tokens up front (sequentially — keychain is a serial actor).
        // Accounts that are still in a per-account 429 back-off window OR
        // marked as having an invalid refresh token are skipped: the prior
        // `accountUsageErrors[id]` entry is preserved so the UI keeps showing
        // the right message.
        var requests: [(account: Account, accessToken: String)] = []
        var freshErrors: [UUID: UsageErrorState] = [:]
        let liveCredentialOwnerId = await liveCredentialOwner().credentialAccountId
        for account in accounts {
            if let until = accountUsageRateLimitedUntil[account.id], until > now {
                let remaining = Int(until.timeIntervalSince(now))
                log.info("[fetchUsage] Skipping \(account.email) — rate limited for \(remaining)s more")
                if let existing = accountUsageErrors[account.id] {
                    freshErrors[account.id] = existing
                }
                continue
            }
            // Inactive accounts change slowly; poll them at most once per
            // `inactiveUsageMinInterval` to keep the endpoint load (and 429
            // risk) down. The active account and forced fetches always go.
            if !force, !account.isActive,
               let last = accountUsageLastAttempt[account.id],
               now.timeIntervalSince(last) < Self.inactiveUsageMinInterval {
                if let existing = accountUsageErrors[account.id] {
                    freshErrors[account.id] = existing
                }
                continue
            }
            var tokenJSON: String?
            if account.isActive {
                // The live credential may only fill the card of the account it
                // belongs to; the identity block can name someone else.
                guard liveCredentialOwnerId == account.id else {
                    log.warning("[fetchUsage] Live credential is not confirmed to be \(account.email)'s; taking no reading")
                    accountUsage[account.id] = nil
                    freshErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Can't tell which account the current sign-in belongs to. Switch accounts once to re-sync.", bundle: L10n.bundle))
                    continue
                }
                tokenJSON = await keychain.readClaudeToken()
            } else {
                tokenJSON = await keychain.getAccountBackup(forAccountId: account.id.uuidString)?.token
            }
            guard let tokenJSON, let credentials = ClaudeService.extractCredentials(from: tokenJSON) else {
                log.warning("[fetchUsage] No token for \(account.email), skipping")
                if accountRejectedRefreshToken[account.id] != nil, let existing = accountUsageErrors[account.id] {
                    freshErrors[account.id] = existing
                }
                continue
            }
            if let rejected = accountRejectedRefreshToken[account.id] {
                if credentials.refreshToken == rejected {
                    log.info("[fetchUsage] Skipping \(account.email) — refresh_token invalid, awaiting re-auth")
                    if let existing = accountUsageErrors[account.id] {
                        freshErrors[account.id] = existing
                    }
                    continue
                }
                log.info("[fetchUsage] \(account.email): stored token changed since rejection, retrying")
                accountRejectedRefreshToken[account.id] = nil
            }
            let accessToken = credentials.accessToken
            accountUsageLastAttempt[account.id] = now
            requests.append((account, accessToken))
        }
        accountUsageErrors = freshErrors

        struct Result {
            let accountId: UUID
            let isActive: Bool
            let email: String
            let payload: Swift.Result<UsageAPIResponse, Error>
        }

        // Cap concurrency: feeding 5+ parallel requests at the same instant
        // is the easiest way to trip the per-IP/per-user rate limit on the
        // usage endpoint. Process in chunks of `usageMaxConcurrency`.
        var results: [Result] = []
        let chunkSize = Self.usageMaxConcurrency
        for chunkStart in stride(from: 0, to: requests.count, by: chunkSize) {
            let chunk = Array(requests[chunkStart..<min(chunkStart + chunkSize, requests.count)])
            let chunkResults: [Result] = await withTaskGroup(of: Result.self) { group in
                for req in chunk {
                    group.addTask { [claudeService] in
                        do {
                            let usage = try await claudeService.getUsageLimits(accessToken: req.accessToken)
                            return Result(accountId: req.account.id, isActive: req.account.isActive, email: req.account.email, payload: .success(usage))
                        } catch {
                            return Result(accountId: req.account.id, isActive: req.account.isActive, email: req.account.email, payload: .failure(error))
                        }
                    }
                }
                var collected: [Result] = []
                for await r in group { collected.append(r) }
                return collected
            }
            results.append(contentsOf: chunkResults)
        }

        for r in results {
            switch r.payload {
            case .success(let usage):
                accountUsage[r.accountId] = usage
                accountUsageSampledAt[r.accountId] = Date()
                accountUsageErrors[r.accountId] = nil
                accountUsageRateLimitedUntil[r.accountId] = nil
                log.info("[fetchUsage] \(r.email): session=\(usage.fiveHour?.utilization ?? -1)%, weekly=\(usage.sevenDay?.utilization ?? -1)%")

            case .failure(let error):
                if let usageError = error as? ClaudeService.UsageError {
                    switch usageError {
                    case .expired:
                        if r.isActive {
                            // ACTIVE account: never issue our own OAuth
                            // refresh-token grant. The live keychain credential
                            // holds a *rotating* refresh token that the real
                            // `claude` CLI / Claude Code also refreshes. Two
                            // independent refreshers inevitably desync, and when
                            // the stale copy is presented the server's
                            // refresh-token reuse detection revokes the entire
                            // token family — a persistent invalid_grant that
                            // only a manual `claude` re-auth clears (the 1-2 day
                            // "refresh failed" loop). Use the CLI's empty print
                            // path to rotate credentials without inference so
                            // there is exactly one writer of the live token.
                            log.warning("[fetchUsage] Token expired for \(r.email), delegating refresh to CLI")
                            do {
                                try await claudeService.refreshActiveOAuthToken()
                                if let refreshedJSON = await keychain.readClaudeToken(),
                                   let refreshedToken = ClaudeService.extractAccessToken(from: refreshedJSON) {
                                    // A refresh rotates the credential without changing whose it is.
                                    credentialAnchor.anchor(accountId: r.accountId, accessToken: refreshedToken)
                                    if let usage = try? await claudeService.getUsageLimits(accessToken: refreshedToken) {
                                        accountUsage[r.accountId] = usage
                                        accountUsageSampledAt[r.accountId] = Date()
                                        accountUsageErrors[r.accountId] = nil
                                        log.info("[fetchUsage] Recovered \(r.email) via delegated CLI refresh.")
                                        continue
                                    }
                                }
                            } catch {
                                log.error("[fetchUsage] Delegated refresh failed: \(error.localizedDescription)")
                            }
                            accountUsage[r.accountId] = nil
                            accountUsageErrors[r.accountId] = UsageErrorState(isExpired: true, isRateLimited: false, message: String(localized: "Session expired. Please re-authenticate this account in Claude Code.", bundle: L10n.bundle))
                        } else {
                            // INACTIVE backup account: CCSwitcher is the sole
                            // owner of this keychain entry, so no external
                            // client races our refresh — a direct OAuth grant is
                            // safe here.
                            log.warning("[fetchUsage] Token expired for \(r.email), attempting OAuth refresh")
                            if await refreshAndRetryUsage(accountId: r.accountId, isActive: false, email: r.email) {
                                continue
                            }
                            // Don't clobber the specific invalid_grant message that
                            // `performRefreshAndRetry` already wrote.
                            if accountRejectedRefreshToken[r.accountId] == nil {
                                accountUsage[r.accountId] = nil
                                accountUsageErrors[r.accountId] = UsageErrorState(isExpired: true, isRateLimited: false, message: String(localized: "Session expired. Please re-authenticate this account in Claude Code.", bundle: L10n.bundle))
                            }
                        }

                    case .rateLimited(let retryAfter):
                        let until = Date().addingTimeInterval(retryAfter)
                        accountUsageRateLimitedUntil[r.accountId] = until
                        log.warning("[fetchUsage] \(r.email) rate-limited, backing off \(Int(retryAfter))s")
                        // Keep the previously fetched usage visible — a 429
                        // doesn't invalidate prior numbers, only blocks
                        // refreshes. Show the rate-limit message in addition.
                        accountUsageErrors[r.accountId] = UsageErrorState(isExpired: false, isRateLimited: true, message: String(localized: "API rate-limited. Retrying automatically.", bundle: L10n.bundle))

                    default:
                        accountUsage[r.accountId] = nil
                        accountUsageErrors[r.accountId] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Could not fetch usage: \(error.localizedDescription)", bundle: L10n.bundle))
                    }
                } else {
                    accountUsage[r.accountId] = nil
                    accountUsageErrors[r.accountId] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Could not fetch usage: \(error.localizedDescription)", bundle: L10n.bundle))
                }
            }
        }
    }

    /// Try to refresh an expired OAuth token in-place (no account switch
    /// required) and retry the usage call. Returns true on full recovery —
    /// `accountUsage` / `accountUsageErrors` have been updated.
    ///
    /// Only called for INACTIVE backup accounts (`isActive: false`, writes
    /// through `saveAccountBackup`). The active account must NOT use this path:
    /// its live refresh token rotates and is shared with the real `claude` CLI,
    /// so issuing our own grant trips the server's reuse detection and revokes
    /// the whole token family. The active account delegates to the CLI instead
    /// (see the `.expired` handling in `fetchUsage`).
    ///
    /// Per-account dedup: if a refresh is already running for `accountId`,
    /// the caller awaits the existing task instead of starting a parallel
    /// POST (which would burn the just-rotated refresh_token).
    private func refreshAndRetryUsage(accountId: UUID, isActive: Bool, email: String) async -> Bool {
        if let existing = inFlightRefresh[accountId] {
            log.info("[refresh] Coalescing with in-flight refresh for \(email)")
            return await existing.value
        }
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.performRefreshAndRetry(accountId: accountId, isActive: isActive, email: email)
        }
        inFlightRefresh[accountId] = task
        let result = await task.value
        inFlightRefresh[accountId] = nil
        return result
    }

    private func performRefreshAndRetry(accountId: UUID, isActive: Bool, email: String) async -> Bool {
        let storedJSON: String?
        if isActive {
            storedJSON = await keychain.readClaudeToken()
        } else {
            storedJSON = await keychain.getAccountBackup(forAccountId: accountId.uuidString)?.token
        }
        guard let storedJSON else {
            log.warning("[refresh] No stored token for \(email)")
            return false
        }
        if !isActive,
           let account = accounts.first(where: { $0.id == accountId }),
           let backup = await keychain.getAccountBackup(forAccountId: accountId.uuidString),
           backup.isSignInEnded() {
            log.info("[refresh] \(email): sign-in has ended; not sending the refresh token")
            markSignInEnded(account, backup: backup)
            return false
        }

        // Log the refresh_token prefix so we can verify the read→POST→save
        // chain preserves the token correctly. Truncated for safety.
        if let creds = ClaudeService.extractCredentials(from: storedJSON),
           let rt = creds.refreshToken {
            log.info("[refresh] \(email): using refresh_token \(rt.prefix(8))… (len=\(rt.count))")
        }

        let refreshed: (accessToken: String, mergedJSON: String)
        do {
            refreshed = try await claudeService.refreshOAuthToken(currentTokenJSON: storedJSON)
        } catch ClaudeService.RefreshError.invalidGrant {
            log.error("[refresh] \(email): server rejected refresh_token (invalid_grant). Marking account as needing re-auth.")
            accountRejectedRefreshToken[accountId] = ClaudeService.extractCredentials(from: storedJSON)?.refreshToken ?? ""
            accountUsage[accountId] = nil
            accountUsageErrors[accountId] = UsageErrorState(
                isExpired: true,
                isRateLimited: false,
                message: String(localized: "Session expired and refresh failed. Run `claude` in Terminal to re-authenticate, then click refresh.", bundle: L10n.bundle)
            )
            return false
        } catch {
            log.error("[refresh] OAuth refresh failed for \(email): \(error)")
            return false
        }

        if let newCreds = ClaudeService.extractCredentials(from: refreshed.mergedJSON),
           let newRT = newCreds.refreshToken {
            log.info("[refresh] \(email): new refresh_token \(newRT.prefix(8))… (len=\(newRT.count))")
        }

        if isActive {
            let ok = await keychain.writeClaudeToken(refreshed.mergedJSON)
            if !ok {
                log.error("[refresh] writeClaudeToken failed for \(email)")
                return false
            }
        } else {
            guard let backup = await keychain.getAccountBackup(forAccountId: accountId.uuidString) else {
                log.error("[refresh] Backup vanished for \(email) during refresh")
                return false
            }
            let ok = await keychain.saveAccountBackup(token: refreshed.mergedJSON, oauthAccount: backup.oauthAccount, forAccountId: accountId.uuidString)
            if !ok {
                log.error("[refresh] saveAccountBackup failed for \(email)")
                return false
            }
            // Sanity check: read back what we just wrote.
            if let verify = await keychain.getAccountBackup(forAccountId: accountId.uuidString)?.token,
               let creds = ClaudeService.extractCredentials(from: verify),
               let rt = creds.refreshToken {
                log.info("[refresh] \(email): post-save refresh_token \(rt.prefix(8))…")
            } else {
                log.error("[refresh] \(email): post-save verify FAILED — could not re-read backup")
            }
        }

        do {
            let usage = try await claudeService.getUsageLimits(accessToken: refreshed.accessToken)
            accountUsage[accountId] = usage
            accountUsageSampledAt[accountId] = Date()
            accountUsageErrors[accountId] = nil
            log.info("[refresh] Recovered \(email) via direct OAuth refresh")
            return true
        } catch {
            log.error("[refresh] Retry after refresh failed for \(email): \(error)")
            return false
        }
    }

    // MARK: - Diagnostics

    /// One Keychain read, refreshed on the events that can change which accounts
    /// have backups. Kept out of `refresh` on purpose: the periodic cycle must
    /// not touch the Keychain.
    private func refreshBackupPresence() async {
        let ids = await keychain.backedUpAccountIds()
        accountsWithBackups = Set(ids.compactMap(UUID.init(uuidString:)))
    }

    /// Passive health check — runs once at startup and after login/switch.
    private func diagnoseTokenHealth() async {
        guard !accounts.isEmpty else { return }

        log.info("[diagnose] === Health Check ===")
        log.info("[diagnose] Accounts: \(self.accounts.count), active: \(self.activeAccount?.email ?? "none")")

        if let liveOAuth = await keychain.readOAuthAccount() {
            let liveEmail = (liveOAuth["emailAddress"]?.value as? String) ?? "?"
            log.info("[diagnose] Live oauthAccount: \(liveEmail)")
        } else {
            log.warning("[diagnose] Live oauthAccount: MISSING")
        }

        switch await liveCredentialOwner() {
        case .owned(let id):
            log.info("[diagnose] Live credential belongs to: \(self.accounts.first(where: { $0.id == id })?.email ?? id.uuidString)")
        case .desynced(_, let credential):
            log.warning("[diagnose] DESYNCED: identity block and live credential disagree; credential is \(self.accounts.first(where: { $0.id == credential })?.email ?? credential.uuidString)")
        case .unknown:
            log.warning("[diagnose] Live credential owner: UNKNOWN")
        }

        for account in accounts {
            if let backup = await keychain.getAccountBackup(forAccountId: account.id.uuidString) {
                let backupEmail = (backup.oauthAccount["emailAddress"]?.value as? String) ?? "?"
                log.info("[diagnose] Backup [\(account.email)]: OK (email=\(backupEmail))")
            } else {
                log.warning("[diagnose] Backup [\(account.email)]: MISSING — switch will fail")
            }
        }

        log.info("[diagnose] === End Health Check ===")
    }

    // MARK: - Widget

    /// Flattens current Claude state for the desktop widget. `ProviderHub`
    /// reads this only when Claude is the active provider, hashes it, and
    /// writes it — this computed property does neither.
    var widgetSnapshot: WidgetData {
        let showFullEmail = UserDefaults.standard.bool(forKey: "showFullEmail")
        let widgetAccounts = accounts.map { account in
            let usage = accountUsage[account.id]
            let error = accountUsageErrors[account.id]
            return WidgetAccountData(
                email: account.displayEmail(obfuscated: !showFullEmail),
                displayName: account.effectiveDisplayName(obfuscated: !showFullEmail),
                subscriptionType: account.displaySubscriptionType,
                isActive: account.isActive,
                sessionUtilization: usage?.fiveHour?.utilization,
                sessionResetTime: usage?.fiveHour?.resetTimeString,
                weeklyUtilization: usage?.sevenDay?.utilization,
                weeklyResetTime: usage?.sevenDay?.resetTimeString,
                extraUsageEnabled: usage?.extraUsage?.isEnabled,
                hasError: error != nil,
                errorMessage: error?.message,
                scopedLimits: (usage?.scopedModelLimits ?? []).map {
                    WidgetScopedLimit(modelName: $0.modelName, utilization: $0.utilization, resetTime: $0.resetTime)
                }
            )
        }

        return WidgetData(
            accounts: widgetAccounts,
            todayCost: costSummary.todayCost,
            conversationTurns: activityStats.conversationTurns,
            activeCodingTime: activityStats.activeCodingTimeString,
            linesWritten: activityStats.linesWritten,
            modelUsage: activityStats.modelUsage,
            lastUpdated: Date(),
            provider: AIProviderType.claudeCode.rawValue
        )
    }

    // MARK: - Persistence

    private func loadAccounts() {
        guard let data = UserDefaults.standard.data(forKey: accountsKey),
              let decoded = try? JSONDecoder().decode([Account].self, from: data) else {
            log.info("[loadAccounts] No saved accounts found")
            return
        }
        accounts = decoded
        activeAccount = accounts.first(where: \.isActive)
        log.info("[loadAccounts] Loaded \(decoded.count) accounts")
    }

    /// Coalesce rapid mutations (e.g. `lastUsed = Date()` + `isActive` flips
    /// during a switch) into a single 200ms-debounced write.
    private func scheduleSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.saveAccountsImmediate()
        }
    }

    private func saveAccountsImmediate() {
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: accountsKey)
            log.debug("[saveAccounts] Saved \(self.accounts.count) accounts to UserDefaults")
        }
    }

    private func updateActiveAccount(from status: AuthStatus) async {
        guard status.loggedIn, let email = status.email else { return }

        // The CLI reports the identity block, but every API call is billed
        // against the credential, so the active badge belongs to its owner.
        if case .desynced(_, let credentialOwner) = await liveCredentialOwner(),
           let index = accounts.firstIndex(where: { $0.id == credentialOwner }) {
            if activeAccount?.id != credentialOwner { lastAutoSwitchAt = Date() }
            for i in accounts.indices {
                accounts[i].isActive = (i == index)
            }
            activeAccount = accounts[index]
            scheduleSave()
            log.warning("[updateActiveAccount] Claude reports \(email) but the live credential is \(self.accounts[index].email)'s")
            if email != accounts[index].email {
                errorMessage = String(localized: "Claude reports \(email), but the stored sign-in is still \(accounts[index].email)'s — another Claude Code session rewrote the identity. Switch accounts once to re-sync.", bundle: L10n.bundle)
            }
            return
        }

        if let index = accounts.firstIndex(where: { $0.email == email }) {
            // An account chosen outside the app gets the same grace as a manual switch.
            if activeAccount?.id != accounts[index].id { lastAutoSwitchAt = Date() }
            for i in accounts.indices {
                accounts[i].isActive = (i == index)
            }
            accounts[index].orgName = status.orgName
            accounts[index].subscriptionType = status.subscriptionType
            activeAccount = accounts[index]
            scheduleSave()
            log.info("[updateActiveAccount] Matched existing account at index \(index)")
        } else if accounts.isEmpty {
            let account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                subscriptionType: status.subscriptionType,
                isActive: true
            )
            accounts.append(account)
            activeAccount = account
            if await claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString, expectedEmail: account.email) {
                await anchorLiveCredential(to: account.id)
            }
            scheduleSave()
            await refreshBackupPresence()
            log.info("[updateActiveAccount] Auto-created first account, id=\(account.id)")
        } else {
            log.info("[updateActiveAccount] Logged-in account not in our list (might be new)")
        }
    }
}

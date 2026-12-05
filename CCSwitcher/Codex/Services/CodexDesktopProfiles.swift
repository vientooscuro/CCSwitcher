import AppKit

@MainActor
enum CodexWindowVisibility {
    static func hasVisibleWindow(processIdentifier: Int32) -> Bool {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return hasVisibleWindow(in: windows, processIdentifier: processIdentifier)
    }

    static func hasVisibleWindow(in windows: [[String: Any]], processIdentifier: Int32) -> Bool {
        windows.contains { window in
            (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processIdentifier
                && (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
                && (window[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
                && ((window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0
        }
    }
}

struct CodexDesktopProfile: Equatable, Sendable {
    let home: URL
    let launchHome: URL
    let userData: URL
    let isDefault: Bool

    var authURL: URL { home.appendingPathComponent("auth.json") }
    var launchArguments: [String] { ["--user-data-dir=\(userData.path)"] }

    func environment(inheriting source: [String: String]) -> [String: String] {
        let allowed = Set(["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "__CF_USER_TEXT_ENCODING"])
        var environment = source.filter { allowed.contains($0.key) }
        environment["CODEX_HOME"] = launchHome.path
        environment["CODEX_ELECTRON_USER_DATA_PATH"] = userData.path
        return environment
    }
}

@MainActor
final class CodexDesktopProfiles {
    private static let defaultAccountKey = "codexDesktopDefaultAccountID"
    private let userHome: URL
    private let defaults: UserDefaults

    init(userHome: URL = FileManager.default.homeDirectoryForCurrentUser, defaults: UserDefaults = .standard) {
        self.userHome = userHome
        self.defaults = defaults
    }

    var defaultAccountID: UUID? {
        defaults.string(forKey: Self.defaultAccountKey).flatMap(UUID.init(uuidString:))
    }

    var defaultProfile: CodexDesktopProfile {
        CodexDesktopProfile(
            home: userHome.appendingPathComponent(".codex", isDirectory: true),
            launchHome: userHome.appendingPathComponent(".codex", isDirectory: true),
            userData: userHome.appendingPathComponent("Library/Application Support/Codex", isDirectory: true),
            isDefault: true
        )
    }

    var statisticsHomes: [URL] {
        let root = userHome.appendingPathComponent("Library/Application Support/CCSwitcher/CodexProfiles")
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        return [defaultProfile.home] + directories
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .map { $0.appendingPathComponent("home") }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.path < $1.path }
    }

    func bindDefault(to id: UUID) {
        guard defaultAccountID == nil else { return }
        defaults.set(id.uuidString, forKey: Self.defaultAccountKey)
    }

    func profile(for id: UUID) -> CodexDesktopProfile {
        guard id != defaultAccountID else { return defaultProfile }
        let root = userHome.appendingPathComponent("Library/Application Support/CCSwitcher/CodexProfiles/\(id.uuidString)")
        return CodexDesktopProfile(
            home: root.appendingPathComponent("home", isDirectory: true),
            // Keep the IPC socket below macOS's 104-byte Unix socket path limit.
            launchHome: userHome.appendingPathComponent("Library/CCS/\(id.uuidString)", isDirectory: true),
            userData: root.appendingPathComponent("desktop", isDirectory: true),
            isDefault: false
        )
    }

    func prepare(_ profile: CodexDesktopProfile) throws {
        guard !profile.isDefault else { return }
        let manager = FileManager.default
        for directory in [profile.home.deletingLastPathComponent(), profile.home, profile.userData] {
            if (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        let shortcutDirectory = profile.launchHome.deletingLastPathComponent()
        if (try? shortcutDirectory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try manager.createDirectory(at: shortcutDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shortcutDirectory.path)
        // Codex recreates its home as a plain directory if the shortcut disappears while it runs.
        let isStray = (try? profile.launchHome.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
            .map { $0.isDirectory == true && $0.isSymbolicLink != true } ?? false
        if isStray {
            // Files can't move under a live process; opening will just activate it.
            guard Self.runningInstance(for: profile) == nil else { return }
            try adoptStrayHome(of: profile)
        }
        if manager.fileExists(atPath: profile.launchHome.path) {
            guard (try? manager.destinationOfSymbolicLink(atPath: profile.launchHome.path)) == profile.home.path else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
        } else {
            try manager.createSymbolicLink(at: profile.launchHome, withDestinationURL: profile.home)
        }
        let config = profile.home.appendingPathComponent("config.toml")
        if !manager.fileExists(atPath: config.path) {
            let contents = Data("cli_auth_credentials_store = \"file\"\n".utf8)
            guard manager.createFile(atPath: config.path, contents: contents, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    private func adoptStrayHome(of profile: CodexDesktopProfile) throws {
        let manager = FileManager.default
        func isDirectory(_ url: URL) -> Bool {
            (try? manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
        }
        func merge(_ source: URL, into destination: URL) throws {
            if !manager.fileExists(atPath: destination.path) {
                try manager.moveItem(at: source, to: destination)
            } else if isDirectory(source), isDirectory(destination) {
                for name in try manager.contentsOfDirectory(atPath: source.path) {
                    try merge(source.appendingPathComponent(name), into: destination.appendingPathComponent(name))
                }
                if try manager.contentsOfDirectory(atPath: source.path).isEmpty { try manager.removeItem(at: source) }
            }
        }
        // Top-level files are databases with sidecars, which must never be mixed with the profile's own.
        for name in try manager.contentsOfDirectory(atPath: profile.launchHome.path) {
            let source = profile.launchHome.appendingPathComponent(name)
            if isDirectory(source) { try merge(source, into: profile.home.appendingPathComponent(name)) }
        }
        if try manager.contentsOfDirectory(atPath: profile.launchHome.path).isEmpty {
            try manager.removeItem(at: profile.launchHome)
        } else {
            let leftovers = profile.home.appendingPathComponent("recovered-shortcut-\(UUID().uuidString)")
            try manager.moveItem(at: profile.launchHome, to: leftovers)
        }
    }

    static func open(_ profile: CodexDesktopProfile) async throws {
        guard let applicationURL = applicationURL else {
            throw NSError(domain: "CodexDesktop", code: 1, userInfo: [NSLocalizedDescriptionKey: "Install Codex in /Applications before opening a desktop account."])
        }
        // Electron's lock identifies the exact profile even after CCSwitcher restarts.
        if let running = runningInstance(for: profile) {
            try await activateAndWaitForWindow(running)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        // Chromium checks its native singleton before Electron reads the environment.
        configuration.arguments = profile.launchArguments
        configuration.environment = profile.environment(inheriting: ProcessInfo.processInfo.environment)
        let launched = try await NSWorkspace.shared.openApplication(at: applicationURL, configuration: configuration)
        var detected: NSRunningApplication?
        for _ in 0..<100 {
            if let running = runningInstance(for: profile) {
                detected = running
                running.activate(options: [.activateAllWindows])
                if CodexWindowVisibility.hasVisibleWindow(processIdentifier: running.processIdentifier) {
                    running.activate(options: [.activateAllWindows])
                    return
                }
            }
            if launched.isTerminated { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "CodexDesktop", code: 3, userInfo: [
            NSLocalizedDescriptionKey: detected == nil
                ? "Codex did not start the isolated profile. Your existing login is unchanged."
                : "Codex started the isolated profile but did not show its window. Try Open Codex again."
        ])
    }

    private static func activateAndWaitForWindow(_ running: NSRunningApplication) async throws {
        running.activate(options: [.activateAllWindows])
        for _ in 0..<100 {
            guard !running.isTerminated else { break }
            if CodexWindowVisibility.hasVisibleWindow(processIdentifier: running.processIdentifier) {
                running.activate(options: [.activateAllWindows])
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "CodexDesktop", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "The isolated Codex process is running but its window could not be shown."
        ])
    }

    private static func runningInstance(for profile: CodexDesktopProfile) -> NSRunningApplication? {
        guard let lock = try? FileManager.default.destinationOfSymbolicLink(atPath: profile.userData.appendingPathComponent("SingletonLock").path),
              let pidString = lock.split(separator: "-").last,
              let pid = Int32(pidString),
              let running = NSRunningApplication(processIdentifier: pid),
              running.bundleIdentifier == "com.openai.codex", !running.isTerminated else { return nil }
        return running
    }

    static var applicationURL: URL? {
        // Codex was renamed to ChatGPT; the old bundle may still be installed beside it.
        let installed = ["/Applications/ChatGPT.app", "/Applications/Codex.app"]
        return installed.lazy.map { URL(fileURLWithPath: $0) }
            .first { Bundle(url: $0)?.bundleIdentifier == "com.openai.codex" }
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum ProviderCLIError: LocalizedError {
    case missing(Provider)
    case profileMissing
    case signInFailed
    case usageFailed
    case signedOut
    case updateAntigravity

    var errorDescription: String? {
        switch self {
        case .missing(let provider): "Install \(provider.name) to connect this subscription."
        case .profileMissing: "Reconnect this subscription in Settings."
        case .signInFailed: "Sign-in did not finish. Try connecting again."
        case .usageFailed: "The provider could not return quota details. Quota Glance will retry."
        case .signedOut: "Reconnect this subscription in Settings."
        case .updateAntigravity: "Update Antigravity to 1.5.22 or newer to read Gemini coding quota."
        }
    }
}

enum ProviderCLI {
    static func isInstalled(_ provider: Provider) -> Bool {
        executable(for: provider) != nil
    }

    static func connect(
        _ subscription: Subscription,
        handoff: @escaping @Sendable (ProviderSignIn) -> Void
    ) async throws {
        guard subscription.provider != .chatGPT else { throw ProviderCLIError.signInFailed }
        let task = Task.detached(priority: .utility) {
            try connectBlocking(subscription, handoff: handoff)
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func read(_ subscription: Subscription) async throws -> UsageSnapshot {
        guard subscription.provider != .chatGPT else { throw ProviderCLIError.usageFailed }
        let task = Task.detached(priority: .utility) { try readBlocking(subscription) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func executable(for provider: Provider) -> String? {
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser.path
        let names = provider == .claude ? ["claude"] : ["agy", "antigravity"]
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map(String.init).filter { $0.hasPrefix("/") }
        var candidates = names.flatMap { name in
            path.map { "\($0)/\(name)" } + [
                "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "\(home)/.local/bin/\(name)"
            ]
        }
        if provider == .gemini {
            candidates.append("\(home)/Library/Application Support/Quota Glance/Runtimes/Antigravity/antigravity")
            let managedRoot = URL(fileURLWithPath: home)
                .appendingPathComponent(".t3/tools/antigravity-acp/darwin-arm64")
            if let data = try? Data(contentsOf: managedRoot.appendingPathComponent("active.json")),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let release = json["releaseId"] as? String,
               !release.isEmpty, !release.contains("/"), !release.contains("..") {
                candidates.append(managedRoot.appendingPathComponent("versions/\(release)/antigravity").path)
            }
            candidates += [
                "\(home)/.t3/bin/agy",
                "\(home)/Library/Application Support/T3 Code/bin/agy",
                "/Applications/Antigravity.app/Contents/Resources/app/bin/agy"
            ]
        }
        return candidates.first { manager.isExecutableFile(atPath: $0) }
    }

    private static func connectBlocking(
        _ subscription: Subscription,
        handoff: @escaping @Sendable (ProviderSignIn) -> Void
    ) throws {
        try Task.checkCancellation()
        guard let executable = executable(for: subscription.provider) else {
            throw ProviderCLIError.missing(subscription.provider)
        }
        guard let profile = subscription.cliProfile, !profile.isEmpty else {
            throw ProviderCLIError.profileMissing
        }
        try prepareProfile(profile, provider: subscription.provider)
        switch subscription.provider {
        case .claude:
            try connectClaude(executable: executable, profile: profile, handoff: handoff)
        case .gemini:
            try connectAntigravity(executable: executable, profile: profile, handoff: handoff)
        case .chatGPT:
            throw ProviderCLIError.signInFailed
        }
    }

    private static func connectClaude(
        executable: String, profile: String,
        handoff: @escaping @Sendable (ProviderSignIn) -> Void
    ) throws {
        let capture = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-glance-claude-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: capture) }
        let urlFile = capture.appendingPathComponent("url")
        let helper = capture.appendingPathComponent("browser")
        let quoted = urlFile.path.replacingOccurrences(of: "'", with: "'\"'\"'")
        let helperSource = "#!/bin/sh\nprintf '%s\\n' \"$1\" > '\(quoted)'\n"
        try helperSource.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

        var environment = cleanEnvironment()
        environment["CLAUDE_CONFIG_DIR"] = profile
        environment["BROWSER"] = helper.path
        let process = try launch(executable, ["auth", "login", "--claudeai"], environment: environment)
        defer { stop(process) }
        let writer = (process.standardInput as! Pipe).fileHandleForWriting
        noSigpipe(writer)
        let reader = (process.standardOutput as! Pipe).fileHandleForReading
        var output = Data()
        var printed: (URL, Date)?
        var handedOff = false
        let deadline = Date().addingTimeInterval(600)
        while process.isRunning, Date() < deadline {
            try Task.checkCancellation()
            if !handedOff, let text = try? String(contentsOf: urlFile, encoding: .utf8),
               let url = approvedURL(text, hosts: ["claude.ai", "claude.com", "anthropic.com"]) {
                handoff(ProviderSignIn(url: url))
                handedOff = true
            }
            if let line = try readLine(reader, buffer: &output, timeoutMS: 100),
               let url = approvedURL(line, hosts: ["claude.ai", "claude.com", "anthropic.com"]) {
                printed = printed ?? (url, .now)
            }
            // Give the BROWSER helper time to publish the automatic-loopback URL first.
            if !handedOff, let (url, seenAt) = printed, Date().timeIntervalSince(seenAt) >= 0.5 {
                let submit: (@Sendable (String) -> Void)?
                if usesLoopbackCallback(url) {
                    submit = nil
                } else {
                    submit = { code in
                        guard code.count <= 4_096, !code.contains(where: { $0.isNewline }) else { return }
                        try? writer.write(contentsOf: Data((code + "\n").utf8))
                    }
                }
                handoff(ProviderSignIn(url: url, submitCode: submit))
                handedOff = true
            }
        }
        guard !process.isRunning, handedOff, process.terminationStatus == 0,
              claudeIdentity(executable: executable, profile: profile) != nil else {
            throw ProviderCLIError.signInFailed
        }
    }

    private static func connectAntigravity(
        executable: String, profile: String,
        handoff: @escaping @Sendable (ProviderSignIn) -> Void
    ) throws {
        try requireCurrentAntigravity(executable)
        var environment = antigravityEnvironment(profile: profile)
        environment["BROWSER"] = "true"
        let geminiDirectory = URL(fileURLWithPath: profile).appendingPathComponent(".gemini").path
        let process = try launch(executable, ["acp", "--gemini-dir", geminiDirectory,
                                              "--app-data-dir", "antigravity-acp", "--login"],
                                 environment: environment)
        defer { stop(process) }
        let writer = (process.standardInput as! Pipe).fileHandleForWriting
        noSigpipe(writer)
        let reader = (process.standardOutput as! Pipe).fileHandleForReading
        let prefix = "Open the following link to authenticate the ACP server: "
        var buffer = Data()
        var handedOff = false
        let deadline = Date().addingTimeInterval(600)
        while (process.isRunning || !buffer.isEmpty), Date() < deadline {
            try Task.checkCancellation()
            if let line = try readLine(reader, buffer: &buffer, timeoutMS: 200) {
                let value = line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : line
                if !handedOff, let url = approvedGoogleURL(value) {
                    handoff(ProviderSignIn(url: url, submitCode: { code in
                        guard code.count <= 2_048, !code.contains(where: { $0.isNewline }) else { return }
                        try? writer.write(contentsOf: Data((code + "\n").utf8))
                    }))
                    handedOff = true
                }
            } else if !process.isRunning { break }
        }
        guard !process.isRunning else { throw ProviderCLIError.signInFailed }
        process.waitUntilExit()
        guard handedOff, process.terminationStatus == 0 else { throw ProviderCLIError.signInFailed }
    }

    private static func readBlocking(_ subscription: Subscription) throws -> UsageSnapshot {
        try Task.checkCancellation()
        guard let executable = executable(for: subscription.provider) else {
            throw ProviderCLIError.missing(subscription.provider)
        }
        guard let profile = subscription.cliProfile, !profile.isEmpty else {
            throw ProviderCLIError.profileMissing
        }
        switch subscription.provider {
        case .claude: return try readClaude(executable: executable, profile: profile)
        case .gemini: return try readAntigravity(executable: executable, profile: profile)
        case .chatGPT: throw ProviderCLIError.usageFailed
        }
    }

    private static func readClaude(executable: String, profile: String) throws -> UsageSnapshot {
        guard let identity = claudeIdentity(executable: executable, profile: profile) else {
            throw ProviderCLIError.signedOut
        }
        var environment = cleanEnvironment()
        environment["CLAUDE_CONFIG_DIR"] = profile
        let args = ["--print", "--input-format", "stream-json", "--output-format", "stream-json",
                    "--verbose", "--no-session-persistence", "--strict-mcp-config", "--tools", "",
                    "--setting-sources", "user", "--settings",
                    "{\"disableAllHooks\":true,\"remoteControlAtStartup\":false}"]
        let process = try launch(executable, args, environment: environment)
        defer { stop(process) }
        let writer = (process.standardInput as! Pipe).fileHandleForWriting
        noSigpipe(writer)
        let reader = (process.standardOutput as! Pipe).fileHandleForReading
        let initialize: [String: Any] = [
            "type": "control_request", "request_id": "quota-glance-init",
            "request": ["subtype": "initialize"]
        ]
        var bytes = try JSONSerialization.data(withJSONObject: initialize)
        bytes.append(10)
        try writer.write(contentsOf: bytes)
        let request: [String: Any] = [
            "type": "control_request", "request_id": "quota-glance-usage",
            "request": ["subtype": "get_usage", "skip_behaviors": true]
        ]
        bytes = try JSONSerialization.data(withJSONObject: request)
        bytes.append(10)
        try writer.write(contentsOf: bytes)
        var buffer = Data()
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            try Task.checkCancellation()
            guard let line = try readLine(reader, buffer: &buffer, timeoutMS: 200) else { continue }
            guard let root = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  root["type"] as? String == "control_response",
                  let envelope = root["response"] as? [String: Any],
                  envelope["request_id"] as? String == "quota-glance-usage",
                  envelope["subtype"] as? String == "success",
                  let response = envelope["response"] as? [String: Any] else { continue }
            guard response["rate_limits_available"] as? Bool == true,
                  let limits = response["rate_limits"] as? [String: Any] else {
                throw ProviderCLIError.signedOut
            }
            return try claudeSnapshot(limits, account: identity["email"] as? String)
        }
        throw ProviderCLIError.usageFailed
    }

    static func claudeSnapshot(_ limits: [String: Any], account: String? = nil) throws -> UsageSnapshot {
        let definitions = [
            (key: "five_hour", name: "5-hour limit", durationMinutes: 300),
            (key: "seven_day", name: "Weekly limit", durationMinutes: 10_080)
        ]
        var windows = definitions.compactMap { definition -> UsageWindow? in
            let (key, name, durationMinutes) = definition
            guard let value = limits[key] as? [String: Any] else { return nil }
            return UsageWindow(name: name, usedPercent: value["utilization"] as? Double,
                               resetsAt: parseDate(value["resets_at"]),
                               durationMinutes: durationMinutes)
        }
        if let scoped = limits["model_scoped"] as? [[String: Any]] {
            windows += scoped.compactMap { value in
                guard let display = value["display_name"] as? String else { return nil }
                return UsageWindow(name: "Weekly · \(display)",
                                   usedPercent: value["utilization"] as? Double,
                                   resetsAt: parseDate(value["resets_at"]),
                                   durationMinutes: 10_080)
            }
        }
        return try UsageSnapshot(windows: windows, account: account)
    }

    private static func readAntigravity(executable: String, profile: String) throws -> UsageSnapshot {
        try requireCurrentAntigravity(executable)
        let manager = FileManager.default
        let source = URL(fileURLWithPath: profile)
            .appendingPathComponent(".gemini/antigravity-acp/antigravity-oauth-token")
        guard manager.fileExists(atPath: source.path) else { throw ProviderCLIError.signedOut }
        let result = try runToEnd(executable, ["usage", "--json"],
                                  environment: antigravityEnvironment(profile: profile), timeout: 30)
        guard result.status == 0 else { throw ProviderCLIError.usageFailed }
        return try antigravitySnapshot(result.stdout)
    }

    static func antigravitySnapshot(_ data: Data) throws -> UsageSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["status"] as? String == "SUCCESS",
              let command = root["command"] as? [String: Any],
              let content = command["data"] as? [String: Any],
              let groups = content["groups"] as? [[String: Any]] else {
            throw ProviderCLIError.usageFailed
        }
        var windows: [UsageWindow] = []
        for group in groups where (group["name"] as? String)?.localizedCaseInsensitiveContains("gemini") == true {
            let groupName = (group["name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? "Gemini"
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let remaining = bucket["remaining_fraction"] as? Double, remaining.isFinite else { continue }
                let window = bucket["window"] as? String
                let label = window == "5h" ? "5-hour" : window == "weekly" ? "Weekly"
                    : (bucket["name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? "Quota"
                let durationMinutes: Int? = switch window {
                case "5h": 300
                case "weekly": 10_080
                default: nil
                }
                if let value = UsageWindow(name: "\(groupName) · \(label)",
                                           usedPercent: (1 - remaining) * 100,
                                           resetsAt: parseDate(bucket["reset_time"]),
                                           durationMinutes: durationMinutes) {
                    windows.append(value)
                }
            }
        }
        return try UsageSnapshot(windows: windows)
    }

    private static func prepareProfile(_ profile: String, provider: Provider) throws {
        try FileManager.default.createDirectory(atPath: profile, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: profile)
        guard provider == .gemini else { return }
        let directory = URL(fileURLWithPath: profile).appendingPathComponent(".gemini/antigravity-acp")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let usageDirectory = directory.deletingLastPathComponent().appendingPathComponent("antigravity-cli")
        if !FileManager.default.fileExists(atPath: usageDirectory.path) {
            try FileManager.default.createSymbolicLink(atPath: usageDirectory.path,
                                                       withDestinationPath: "antigravity-acp")
        }
        let settings = directory.appendingPathComponent("settings.json")
        try Data("{\"auth\":{\"type\":\"oauth-personal\"}}\n".utf8).write(to: settings, options: .atomic)
    }

    private static func claudeIdentity(executable: String, profile: String) -> [String: Any]? {
        var environment = cleanEnvironment()
        environment["CLAUDE_CONFIG_DIR"] = profile
        guard let result = try? runToEnd(executable, ["auth", "status", "--json"],
                                         environment: environment, timeout: 30), result.status == 0,
              let value = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else { return nil }
        return value["loggedIn"] as? Bool == true ? value : nil
    }

    private static func cleanEnvironment() -> [String: String] {
        var result = ProcessInfo.processInfo.environment
        for name in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN", "GEMINI_API_KEY",
                     "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS"] { result.removeValue(forKey: name) }
        return result
    }

    private static func antigravityEnvironment(profile: String) -> [String: String] {
        var environment = cleanEnvironment()
        environment.removeValue(forKey: "DISPLAY")
        environment.removeValue(forKey: "WAYLAND_DISPLAY")
        environment["HOME"] = profile
        environment["USERPROFILE"] = profile
        environment["GEMINI_HOME"] = URL(fileURLWithPath: profile).appendingPathComponent(".gemini").path
        environment["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        environment["SSH_CONNECTION"] = environment["SSH_CONNECTION"] ?? "127.0.0.1 0 127.0.0.1 0"
        environment["PYTHONUNBUFFERED"] = "1"
        environment["ELECTRON_RUN_AS_NODE"] = "1"
        return environment
    }

    private static func launch(_ executable: String, _ arguments: [String],
                               environment: [String: String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = Pipe()
        process.standardOutput = Pipe()
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private static func runToEnd(_ executable: String, _ arguments: [String],
                                 environment: [String: String], timeout: TimeInterval) throws
        -> (status: Int32, stdout: Data) {
        let process = try launch(executable, arguments, environment: environment)
        let output = (process.standardOutput as! Pipe).fileHandleForReading
        defer { stop(process) }
        var data = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var reachedEOF = false
        while process.isRunning || !reachedEOF {
            try Task.checkCancellation()
            guard Date() < deadline else { throw ProviderCLIError.usageFailed }
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw ProviderCLIError.usageFailed }
            if ready > 0 {
                var bytes = [UInt8](repeating: 0, count: 8_192)
                let count = bytes.withUnsafeMutableBytes {
                    Darwin.read(output.fileDescriptor, $0.baseAddress!, $0.count)
                }
                if count > 0 {
                    data.append(contentsOf: bytes.prefix(count))
                    guard data.count <= 1_048_576 else { throw ProviderCLIError.usageFailed }
                } else {
                    reachedEOF = true
                }
            } else if !process.isRunning {
                reachedEOF = true
            }
        }
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    static func stop(_ process: Process) {
        try? (process.standardInput as? Pipe)?.fileHandleForWriting.close()
        try? (process.standardOutput as? Pipe)?.fileHandleForReading.close()
        guard process.isRunning else { return }
        process.terminate()
        let deadline = DispatchTime.now() + .milliseconds(500)
        while process.isRunning, DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.025)
        }
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    private static func noSigpipe(_ handle: FileHandle) {
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    private static func readLine(_ reader: FileHandle, buffer: inout Data, timeoutMS: Int32) throws -> String? {
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let data = buffer[..<end]
                buffer.removeSubrange(...end)
                return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, timeoutMS)
            if ready == 0 { return nil }
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw ProviderCLIError.usageFailed }
            var bytes = [UInt8](repeating: 0, count: 4_096)
            let count = bytes.withUnsafeMutableBytes {
                Darwin.read(reader.fileDescriptor, $0.baseAddress!, $0.count)
            }
            guard count > 0 else { return nil }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count <= 1_048_576 else { throw ProviderCLIError.usageFailed }
        }
    }

    private static func approvedURL(_ value: String, hosts: [String]) -> URL? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 16_384, !text.contains(where: { $0.isWhitespace }),
              let url = URL(string: text),
              url.scheme == "https", url.user == nil, url.password == nil, let host = url.host else { return nil }
        return hosts.contains(where: { host == $0 || host.hasSuffix(".\($0)") }) ? url : nil
    }

    private static func approvedGoogleURL(_ value: String) -> URL? {
        guard let url = approvedURL(value, hosts: ["accounts.google.com"]),
              url.path == "/o/oauth2/auth",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.queryItems?.first(where: { $0.name == "response_type" })?.value == "code",
              components.queryItems?.first(where: { $0.name == "redirect_uri" })?.value
                == "https://antigravity.google/oauth-callback",
              !(components.queryItems?.first(where: { $0.name == "state" })?.value ?? "").isEmpty else { return nil }
        return url
    }

    private static func usesLoopbackCallback(_ url: URL) -> Bool {
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "redirect_uri" })?.value,
              let callback = URL(string: value), callback.scheme == "http",
              let host = callback.host else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private static func parseDate(_ value: Any?) -> Date? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
        return date?.timeIntervalSince1970 ?? 0 > 0 ? date : nil
    }

    private static func compareVersion(_ lhs: String, to rhs: String) -> ComparisonResult {
        let left = lhs.split(separator: ".").compactMap { Int($0) }
        let right = rhs.split(separator: ".").compactMap { Int($0) }
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a < b { return .orderedAscending }
            if a > b { return .orderedDescending }
        }
        return .orderedSame
    }

    private static func requireCurrentAntigravity(_ executable: String) throws {
        let result = try runToEnd(executable, ["--version"], environment: cleanEnvironment(), timeout: 10)
        guard result.status == 0, let text = String(data: result.stdout, encoding: .utf8),
              let parsed = text.split(whereSeparator: { !$0.isNumber && $0 != "." }).first(where: {
                  $0.split(separator: ".").count >= 3
              }) else { return }
        if compareVersion(String(parsed), to: "1.5.22") == .orderedAscending {
            throw ProviderCLIError.updateAntigravity
        }
    }
}

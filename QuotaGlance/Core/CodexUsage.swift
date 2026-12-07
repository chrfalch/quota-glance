import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum CodexUsage {
    static func read(_ subscription: Subscription) async throws -> UsageSnapshot {
        try await run(subscription) { rpc in
            try readAccount(&rpc)
        }
    }

    static func connect(
        _ subscription: Subscription, handoff: @escaping @Sendable (ProviderSignIn) -> Void
    ) async throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: subscription.codexHome, isDirectory: true),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try await run(subscription) { rpc in
            let response: [String: Any]
            do {
                try rpc.send(id: 2, method: "account/login/start", params: ["type": "chatgpt"])
                response = try rpc.result(id: 2, timeout: 20)
            } catch UsageError.codexFailed {
                try rpc.send(id: 3, method: "account/login/start", params: ["type": "chatgptDeviceCode"])
                response = try rpc.result(id: 3, timeout: 20)
            }
            guard let id = response["loginId"] as? String,
                  let address = (response["verificationUrl"] ?? response["authUrl"]) as? String,
                  let url = URL(string: address), url.scheme == "https",
                  url.host == "auth.openai.com" || url.host == "auth0.openai.com",
                  url.user == nil, url.password == nil else { throw UsageError.codexFailed }
            handoff(ProviderSignIn(url: url, deviceCode: response["userCode"] as? String))
            do {
                try rpc.awaitLogin(id: id, timeout: 600)
            } catch {
                try? rpc.send(id: 4, method: "account/login/cancel", params: ["loginId": id],
                              sendWhenCancelled: true)
                throw error
            }
        }
    }

    private static func run<Result: Sendable>(
        _ subscription: Subscription, operation: @escaping @Sendable (inout CodexRPC) throws -> Result
    ) async throws -> Result {
        let probe = Task.detached(priority: .utility) { try withRPC(subscription, operation) }
        return try await withTaskCancellationHandler {
            try await probe.value
        } onCancel: {
            probe.cancel()
        }
    }

    static func isInstalled(for subscription: Subscription) -> Bool {
        executable(for: subscription) != nil
    }

    private static func executable(for subscription: Subscription) -> String? {
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        let standardPaths = ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path]
        let environment = ProcessInfo.processInfo.environment
        let path = standardPaths + (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        let executable: String?
        if !subscription.codexExecutable.isEmpty {
            let custom = (subscription.codexExecutable as NSString).expandingTildeInPath
            executable = manager.isExecutableFile(atPath: custom) ? custom : nil
        } else {
            let bundled = ["/Applications/ChatGPT.app", "/Applications/Codex.app",
                           home.appendingPathComponent("Applications/ChatGPT.app").path,
                           home.appendingPathComponent("Applications/Codex.app").path]
                .flatMap { ["\($0)/Contents/Resources/codex", "\($0)/Contents/Resources/codex-cli/bin/codex"] }
            executable = (path.filter { $0.hasPrefix("/") }.map { "\($0)/codex" } + bundled)
                .first { manager.isExecutableFile(atPath: $0) }
        }
        return executable
    }

    private static func withRPC<Result>(
        _ subscription: Subscription, _ operation: (inout CodexRPC) throws -> Result
    ) throws -> Result {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path,
                               environment["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        if !subscription.codexHome.isEmpty {
            environment["CODEX_HOME"] = (subscription.codexHome as NSString).expandingTildeInPath
        }
        if subscription.codexManagedProfile == true {
            environment.removeValue(forKey: "OPENAI_API_KEY")
            environment.removeValue(forKey: "CODEX_API_KEY")
        }
        guard let executable = executable(for: subscription) else { throw UsageError.codexMissing }
        try Task.checkCancellation()

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        let credentialOptions = subscription.codexManagedProfile == true
            ? ["-c", "cli_auth_credentials_store=\"file\""] : []
        process.arguments = credentialOptions + ["-s", "read-only", "-a", "never", "app-server"]
        process.currentDirectoryURL = home
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw UsageError.codexFailed
        }
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        #if canImport(Darwin)
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
        defer { ProviderCLI.stop(process) }

        var rpc = CodexRPC(writer: writer, reader: reader)
        try rpc.send(id: 1, method: "initialize", params: [
            "clientInfo": ["name": "quota_glance", "title": "Quota Glance", "version": "1.0"]
        ])
        _ = try rpc.result(id: 1, timeout: 12)
        try rpc.send(method: "initialized")
        return try operation(&rpc)
    }

    private static func readAccount(_ rpc: inout CodexRPC) throws -> UsageSnapshot {
        try rpc.send(id: 5, method: "account/read", params: ["refreshToken": false])
        let identity = try rpc.result(id: 5, timeout: 10)
        guard let account = identity["account"] as? [String: Any],
              ["chatgpt", "chatgptAuthTokens"].contains(account["type"] as? String ?? "") else {
            throw UsageError.codexSignIn
        }

        try rpc.send(id: 6, method: "account/rateLimits/read", params: ["excludeResetCreditDetails": true])
        return try snapshot(try rpc.result(id: 6, timeout: 12), email: account["email"] as? String)
    }

    static func snapshot(_ response: [String: Any], email: String?) throws -> UsageSnapshot {
        let mapped = response["rateLimitsByLimitId"] as? [String: [String: Any]]
        guard let limits = mapped?["codex"] ?? response["rateLimits"] as? [String: Any] else {
            throw UsageError.unexpectedResponse
        }
        var windows = ["primary", "secondary"].compactMap { key -> UsageWindow? in
            guard let window = limits[key] as? [String: Any] else { return nil }
            let durationMinutes = (window["windowDurationMins"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let name = switch durationMinutes {
            case 300: "5-hour limit"
            case 1_440: "Daily limit"
            case 10_080: "Weekly limit"
            case 43_200: "30-day limit"
            case let minutes? where minutes > 0:
                minutes.isMultiple(of: 1_440) ? "\(minutes / 1_440)-day limit"
                    : minutes.isMultiple(of: 60) ? "\(minutes / 60)-hour limit" : "\(minutes)-minute limit"
            default: key == "primary" ? "Primary limit" : "Secondary limit"
            }
            let reset = (window["resetsAt"] as? Double).flatMap {
                $0 > 0 && $0.isFinite ? Date(timeIntervalSince1970: $0) : nil
            }
            return UsageWindow(name: name, usedPercent: window["usedPercent"] as? Double,
                               resetsAt: reset, durationMinutes: durationMinutes)
        }
        if response["ordinaryUsageAllowed"] as? Bool == false,
           !windows.contains(where: { $0.remaining == 0 }),
           let blocked = UsageWindow(name: "Included usage", usedPercent: 100, resetsAt: nil) {
            windows.append(blocked)
        }
        return try UsageSnapshot(windows: windows, account: email)
    }
}

private struct CodexRPC {
    let writer: FileHandle
    let reader: FileHandle
    private var buffer = Data()

    init(writer: FileHandle, reader: FileHandle) {
        self.writer = writer
        self.reader = reader
    }

    func send(id: Int? = nil, method: String, params: [String: Any]? = nil,
              sendWhenCancelled: Bool = false) throws {
        if !sendWhenCancelled { try Task.checkCancellation() }
        var request: [String: Any] = ["method": method]
        request["id"] = id
        request["params"] = params
        do {
            var bytes = try JSONSerialization.data(withJSONObject: request)
            bytes.append(10)
            try writer.write(contentsOf: bytes)
        } catch {
            throw UsageError.codexFailed
        }
    }

    mutating func result(id: Int, timeout: TimeInterval) throws -> [String: Any] {
        let message = try receive(timeout: timeout) { $0["id"] as? Int == id }
        guard let result = message["result"] as? [String: Any] else { throw UsageError.codexFailed }
        return result
    }

    mutating func awaitLogin(id: String, timeout: TimeInterval) throws {
        let message = try receive(timeout: timeout) {
            $0["method"] as? String == "account/login/completed"
                && ($0["params"] as? [String: Any])?["loginId"] as? String == id
        }
        guard (message["params"] as? [String: Any])?["success"] as? Bool == true else {
            throw UsageError.codexLoginFailed
        }
    }

    private mutating func receive(
        timeout: TimeInterval, matching: ([String: Any]) -> Bool
    ) throws -> [String: Any] {
        let deadline = DispatchTime.now() + timeout
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 4096)

        while DispatchTime.now() < deadline {
            try Task.checkCancellation()
            while let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer.prefix(upTo: end))
                buffer.removeSubrange(...end)
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      matching(message) else { continue }
                return message
            }
            guard buffer.count < 1_048_576 else { throw UsageError.codexFailed }
            let ready = poll(&descriptor, 1, 200)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw UsageError.codexFailed }
            let count = bytes.withUnsafeMutableBytes {
                read(reader.fileDescriptor, $0.baseAddress!, $0.count)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw UsageError.codexFailed }
            buffer.append(contentsOf: bytes.prefix(count))
        }
        throw UsageError.codexTimedOut
    }
}

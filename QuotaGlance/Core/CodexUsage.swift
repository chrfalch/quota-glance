import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum CodexUsage {
    static func read(_ subscription: Subscription) async throws -> UsageSnapshot {
        let probe = Task.detached(priority: .utility) { try readSynchronously(subscription) }
        return try await withTaskCancellationHandler {
            try await probe.value
        } onCancel: {
            probe.cancel()
        }
    }

    private static func readSynchronously(_ subscription: Subscription) throws -> UsageSnapshot {
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        let standardPaths = ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path]
        var environment = ProcessInfo.processInfo.environment
        let path = standardPaths + (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        environment["PATH"] = path.joined(separator: ":")
        if !subscription.codexHome.isEmpty {
            environment["CODEX_HOME"] = (subscription.codexHome as NSString).expandingTildeInPath
        }

        let executable: String?
        if !subscription.codexExecutable.isEmpty {
            let custom = (subscription.codexExecutable as NSString).expandingTildeInPath
            executable = manager.isExecutableFile(atPath: custom) ? custom : nil
        } else {
            let bundled = ["/Applications/ChatGPT.app", "/Applications/Codex.app",
                           home.appendingPathComponent("Applications/ChatGPT.app").path,
                           home.appendingPathComponent("Applications/Codex.app").path]
                .map { "\($0)/Contents/Resources/codex" }
            executable = (path.filter { $0.hasPrefix("/") }.map { "\($0)/codex" } + bundled)
                .first { manager.isExecutableFile(atPath: $0) }
        }
        guard let executable else { throw UsageError.codexMissing }
        try Task.checkCancellation()

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-s", "read-only", "-a", "never", "app-server"]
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
        defer {
            try? writer.close()
            try? reader.close()
            if process.isRunning {
                process.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                    if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                }
            }
        }

        var rpc = CodexRPC(writer: writer, reader: reader)
        try rpc.send(id: 1, method: "initialize", params: [
            "clientInfo": ["name": "quota_glance", "title": "Quota Glance", "version": "1.0"]
        ])
        _ = try rpc.result(id: 1, timeout: 12)
        try rpc.send(method: "initialized")
        try rpc.send(id: 2, method: "account/read")
        let identity = try rpc.result(id: 2, timeout: 10)
        guard let account = identity["account"] as? [String: Any],
              ["chatgpt", "chatgptAuthTokens"].contains(account["type"] as? String ?? "") else {
            throw UsageError.codexSignIn
        }

        try rpc.send(id: 3, method: "account/rateLimits/read", params: ["excludeResetCreditDetails": true])
        return try snapshot(try rpc.result(id: 3, timeout: 12), email: account["email"] as? String)
    }

    static func snapshot(_ response: [String: Any], email: String?) throws -> UsageSnapshot {
        let mapped = response["rateLimitsByLimitId"] as? [String: [String: Any]]
        guard let limits = mapped?["codex"] ?? response["rateLimits"] as? [String: Any] else {
            throw UsageError.unexpectedResponse
        }
        var windows = ["primary", "secondary"].compactMap { key -> UsageWindow? in
            guard let window = limits[key] as? [String: Any] else { return nil }
            let name = switch window["windowDurationMins"] as? Int {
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
            return UsageWindow(name: name, usedPercent: window["usedPercent"] as? Double, resetsAt: reset)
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

    func send(id: Int? = nil, method: String, params: [String: Any]? = nil) throws {
        try Task.checkCancellation()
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
        let deadline = DispatchTime.now() + timeout
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 4096)

        while DispatchTime.now() < deadline {
            try Task.checkCancellation()
            while let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer.prefix(upTo: end))
                buffer.removeSubrange(...end)
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      message["id"] as? Int == id else { continue }
                guard let result = message["result"] as? [String: Any] else {
                    throw UsageError.codexFailed
                }
                return result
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

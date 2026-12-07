import Foundation

enum Provider: String, CaseIterable, Codable, Identifiable, Sendable {
    case claude, chatGPT, gemini

    var id: Self { self }

    var name: String {
        switch self {
        case .claude: "Claude"
        case .gemini: "Gemini · Antigravity"
        case .chatGPT: "ChatGPT · Codex"
        }
    }

    var markAsset: String {
        switch self {
        case .claude: "ProviderClaude"
        case .gemini: "ProviderGemini"
        case .chatGPT: "ProviderOpenAI"
        }
    }

    var installURL: URL {
        switch self {
        case .claude: URL(string: "https://code.claude.com/docs/en/setup")!
        case .gemini: URL(string: "https://antigravity.google/download")!
        case .chatGPT: URL(string: "https://developers.openai.com/codex/cli")!
        }
    }
}

struct ProviderSignIn: Sendable {
    let url: URL
    var deviceCode: String?
    var submitCode: (@Sendable (String) -> Void)?
}

struct Subscription: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let provider: Provider
    var name: String
    var codexExecutable = ""
    var codexHome = ""
    var codexManagedProfile: Bool?
    var cliProfile: String?

    init(id: UUID = UUID(), provider: Provider, name: String) {
        self.id = id
        self.provider = provider
        self.name = name
    }

    var requiresReconnect: Bool { provider != .chatGPT && cliProfile == nil }

    var dashboard: URL? {
        switch provider {
        case .claude: URL(string: "https://claude.ai/settings/usage")
        case .gemini: nil
        case .chatGPT: URL(string: "https://chatgpt.com/codex/settings/usage")
        }
    }

    func hasSameSource(as other: Self) -> Bool {
        provider == other.provider && cliProfile == other.cliProfile
            && codexExecutable == other.codexExecutable && codexHome == other.codexHome
            && codexManagedProfile == other.codexManagedProfile
    }
}

struct UsageWindow: Sendable {
    let name: String
    let usedPercent: Double
    let resetsAt: Date?
    let durationMinutes: Int?

    init?(name: String, usedPercent: Double?, resetsAt: Date?, durationMinutes: Int? = nil) {
        guard let usedPercent, usedPercent.isFinite, usedPercent >= 0 else { return nil }
        self.name = name
        self.usedPercent = min(100, usedPercent)
        self.resetsAt = resetsAt
        self.durationMinutes = durationMinutes.flatMap { $0 > 0 ? $0 : nil }
    }

    var remaining: Double { 100 - usedPercent }

    var remainingText: String {
        if remaining > 0 && remaining < 1 { return "<1% left" }
        let displayed = (remaining * 10).rounded(.down) / 10
        if (displayed == 10 || displayed == 30) && remaining > displayed {
            return ">\(Int(displayed))% left"
        }
        return "\(displayed.formatted(.number.precision(.fractionLength(0...1))))% left"
    }

    var level: UsageLevel {
        if remaining <= 10 { return .critical }
        if remaining <= 30 { return .low }
        return .available
    }
}

struct UsageSnapshot: Sendable {
    let windows: [UsageWindow]
    let account: String?
    let capturedAt: Date

    init(windows: [UsageWindow], account: String? = nil, capturedAt: Date = .now) throws {
        guard !windows.isEmpty else { throw UsageError.noWindows }
        self.windows = windows
        self.account = account
        self.capturedAt = capturedAt
    }
}

enum UsageLevel {
    case available, low, critical, unknown
}

struct UsageReading {
    var snapshot: UsageSnapshot?
    var issue: String?
    var refreshing = false

    func currentWindow(at time: Date) -> UsageWindow? {
        guard issue == nil, let snapshot else { return nil }
        // A past reset can also be returned by a provider for an already inactive window.
        // Only a reset that occurred after capture makes the snapshot stale.
        guard !snapshot.windows.contains(where: {
            guard let reset = $0.resetsAt else { return false }
            return reset > snapshot.capturedAt && reset <= time
        }) else { return nil }
        return snapshot.windows.min { $0.remaining < $1.remaining }
    }
}

enum UsageError: LocalizedError, Equatable {
    case reconnect, noWindows, unexpectedResponse
    case codexMissing, codexSignIn, codexTimedOut, codexFailed, codexLoginFailed

    var errorDescription: String? {
        switch self {
        case .reconnect: "Reconnect this subscription in Settings to use its provider CLI."
        case .noWindows: "The provider returned no quota windows for this account."
        case .unexpectedResponse: "The provider returned an unrecognized usage response."
        case .codexMissing: "Install the Codex CLI to connect this subscription."
        case .codexSignIn: "Reconnect this ChatGPT subscription in Settings."
        case .codexTimedOut: "The Codex CLI timed out. Try again."
        case .codexFailed: "Codex couldn’t complete the request. Update the Codex CLI and try again."
        case .codexLoginFailed: "ChatGPT sign-in didn’t finish. Try connecting again."
        }
    }
}

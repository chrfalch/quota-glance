import Foundation

enum Provider: String, CaseIterable, Codable, Identifiable, Sendable {
    case claude, gemini, chatGPT

    var id: Self { self }

    var name: String {
        switch self {
        case .claude: "Claude"
        case .gemini: "Gemini"
        case .chatGPT: "ChatGPT · Codex"
        }
    }

    var glyph: String {
        switch self {
        case .claude: "C"
        case .gemini: "G"
        case .chatGPT: "O"
        }
    }

    var needsBrowserSession: Bool { self != .chatGPT }
}

struct Subscription: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let provider: Provider
    var name: String
    var organizationID: UUID?
    var googleAccountIndex = 0
    var codexExecutable = ""
    var codexHome = ""

    init(id: UUID = UUID(), provider: Provider, name: String) {
        self.id = id
        self.provider = provider
        self.name = name
    }

    var geminiAccountPath: String {
        googleAccountIndex > 0 ? "/u/\(googleAccountIndex)" : ""
    }

    var dashboard: URL {
        switch provider {
        case .claude: URL(string: "https://claude.ai/settings/usage")!
        case .gemini: URL(string: "https://gemini.google.com\(geminiAccountPath)/usage")!
        case .chatGPT: URL(string: "https://chatgpt.com/codex/settings/usage")!
        }
    }

    func hasSameSource(as other: Self) -> Bool {
        provider == other.provider && organizationID == other.organizationID
            && googleAccountIndex == other.googleAccountIndex
            && codexExecutable == other.codexExecutable && codexHome == other.codexHome
    }
}

struct UsageWindow: Sendable {
    let name: String
    let usedPercent: Double
    let resetsAt: Date?

    init?(name: String, usedPercent: Double?, resetsAt: Date?) {
        guard let usedPercent, usedPercent.isFinite, usedPercent >= 0 else { return nil }
        self.name = name
        self.usedPercent = min(100, usedPercent)
        self.resetsAt = resetsAt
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
    case missingSession, signInAgain, invalidSession, noWindows, unexpectedResponse
    case verification, rateLimited, http(Int), network
    case noOrganization, chooseOrganization, organizationNotFound
    case codexMissing, codexSignIn, codexTimedOut, codexFailed

    var errorDescription: String? {
        switch self {
        case .missingSession: "Edit this subscription in Settings to add its browser session."
        case .signInAgain: "Open the usage dashboard, sign in, then update the browser session in Settings."
        case .invalidSession: "Enter a valid session value copied from the usage dashboard."
        case .noWindows: "The provider returned no quota windows for this account."
        case .unexpectedResponse: "The provider returned an unrecognized usage response."
        case .verification: "Complete verification on the provider’s dashboard, then update the session."
        case .rateLimited: "The provider paused usage requests. Try again later."
        case .http(let status): "The usage request returned HTTP \(status)."
        case .network: "The provider couldn’t be reached. Quota Glance will retry."
        case .noOrganization: "This Claude login has no subscription workspace."
        case .chooseOrganization: "This Claude login has several workspaces. Enter its organization ID in Settings."
        case .organizationNotFound: "This Claude login couldn’t find the organization entered in Settings."
        case .codexMissing: "Install the Codex CLI or set its executable path in Settings."
        case .codexSignIn: "Run codex login with the ChatGPT account for this subscription."
        case .codexTimedOut: "The Codex CLI timed out while reading usage."
        case .codexFailed: "The Codex CLI couldn’t read usage. Check your login and update the CLI if needed."
        }
    }
}

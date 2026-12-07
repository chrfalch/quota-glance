import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

struct PaceSummary: Sendable {
    private enum State: String, CaseIterable, Sendable {
        case exhausted = "exhausted"
        case over = "over pace"
        case on = "on pace"
        case under = "under pace"

        var urgent: Bool { self == .exhausted || self == .over }
    }

    private struct WindowPace: Sendable {
        let state: State
        let difference: Double
        let reset: Date?

        init?(window: UsageWindow, capturedAt: Date, now: Date) {
            if let reset = window.resetsAt, reset <= now { return nil }
            reset = window.resetsAt
            if window.remaining == 0 {
                state = .exhausted
                difference = 101
                return
            }
            guard let reset, let minutes = window.durationMinutes else { return nil }
            let duration = Double(minutes) * 60
            let elapsed = capturedAt.timeIntervalSince(reset) + duration
            guard elapsed >= 0, elapsed < duration else { return nil }
            difference = window.usedPercent - elapsed / duration * 100
            state = if difference > 5 { .over } else if difference < -5 { .under } else { .on }
        }
    }

    private let groups: [(state: State, labels: [String])]
    let validUntil: Date?

    init(subscriptions: [Subscription], readings: [UUID: UsageReading], now: Date) {
        let counts = Dictionary(grouping: subscriptions, by: \.provider).mapValues(\.count)
        var numbers: [Provider: Int] = [:]
        var labels: [State: [String]] = [:]
        var expiry: Date?

        for subscription in subscriptions {
            let provider = subscription.provider
            let number = numbers[provider, default: 0] + 1
            numbers[provider] = number
            guard let reading = readings[subscription.id], reading.issue == nil, !reading.refreshing,
                  let snapshot = reading.snapshot, snapshot.capturedAt <= now,
                  let pace = snapshot.windows.compactMap({
                      WindowPace(window: $0, capturedAt: snapshot.capturedAt, now: now)
                  }).max(by: {
                      if $0.difference == $1.difference {
                          return ($0.reset ?? .distantFuture) > ($1.reset ?? .distantFuture)
                      }
                      return $0.difference < $1.difference
                  }) else { continue }
            let name = switch provider {
            case .claude: "Claude"
            case .chatGPT: "Codex"
            case .gemini: "Gemini"
            }
            let label = counts[provider, default: 0] > 1 ? "\(name) \(number)" : name
            labels[pace.state, default: []].append(label)
            if let reset = pace.reset { expiry = min(expiry ?? reset, reset) }
        }

        groups = State.allCases.compactMap { state in labels[state].map { (state, $0) } }
        validUntil = expiry
    }

    var fallback: String {
        guard !groups.isEmpty else { return "No current quota windows have enough information to estimate pace." }
        let urgent = groups.filter { $0.state.urgent }.map(clause)
        let rest = groups.filter { !$0.state.urgent }.map(clause)
        return [urgent, rest].filter { !$0.isEmpty }
            .map { $0.joined(separator: ", and ") + "." }
            .joined(separator: " ")
    }

    private func clause(state: State, labels: [String]) -> String {
        let subject: String
        switch labels.count {
        case 1: subject = labels[0]
        case 2: subject = labels.joined(separator: " and ")
        default: subject = "\(labels[0]) and \(labels.count - 1) others"
        }
        return "\(subject) \(labels.count == 1 ? "is" : "are") \(state.rawValue)"
    }

    func generate() async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), !groups.isEmpty {
            let model = SystemLanguageModel.default
            guard case .available = model.availability, !Task.isCancelled else { return nil }

            // Each clause is already computed from quota windows. No account names or provider payloads go to the model.
            let facts = groups.map(clause)
            let session = LanguageModelSession(model: model, instructions: """
                Write a brief quota pace summary in English using the provided fact clauses verbatim and in order.
                Join the clauses naturally into one or two short sentences. Do not add an introduction or any new facts.
                """)
            do {
                let result = try await session.respond(
                    to: facts.joined(separator: "\n"),
                    options: GenerationOptions(temperature: 0, maximumResponseTokens: 80)
                )
                try Task.checkCancellation()
                let text = result.content.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                // Keep all computed facts in order and accept only connecting words or punctuation between them.
                let pattern = facts.map(NSRegularExpression.escapedPattern(for:))
                    .joined(separator: #"(?:,?(?: and| while)|[.!?]) "#)
                let sentences = text.split { ".!?".contains($0) }
                if text.count <= 200, sentences.count <= 2,
                   text.range(of: "^" + pattern + #"[.!?]$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    return text
                }
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }
}

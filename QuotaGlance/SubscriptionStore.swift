import AppKit
import Combine

@MainActor
final class SubscriptionStore: ObservableObject {
    static let refreshOptions = [1, 5, 15, 30]

    @Published private(set) var subscriptions: [Subscription]
    @Published private(set) var readings: [UUID: UsageReading] = [:]
    @Published private(set) var refreshMinutes: Int
    @Published private(set) var now = Date.now
    @Published private var generatedPace: (text: String, validUntil: Date?)?

    private let defaults: UserDefaults
    private var refreshTasks: [UUID: Task<Void, Never>] = [:]
    private var paceTask: Task<Void, Never>?
    private var nextRefreshAt = Date.distantPast
    private var timer: AnyCancellable?
    private var wakeObserver: AnyCancellable?
    private static let subscriptionKey = "subscriptions.v1"
    private static let intervalKey = "refreshMinutes"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let data = defaults.data(forKey: Self.subscriptionKey)
        subscriptions = data.flatMap { try? JSONDecoder().decode([Subscription].self, from: $0) } ?? []
        let savedInterval = defaults.integer(forKey: Self.intervalKey)
        refreshMinutes = Self.refreshOptions.contains(savedInterval) ? savedInterval : 5
    }

    var isRefreshing: Bool { readings.values.contains(where: { $0.refreshing }) }

    var paceSummary: String? {
        guard !subscriptions.isEmpty else { return nil }
        if isRefreshing { return "Checking quota pace…" }
        if let generatedPace, generatedPace.validUntil.map({ now < $0 }) ?? true {
            return generatedPace.text
        }
        return PaceSummary(subscriptions: subscriptions, readings: readings, now: now).fallback
    }

    func start() {
        guard timer == nil else { return }
        refreshAll()
        timer = Timer.publish(every: 15, tolerance: 2, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] time in
                Task { @MainActor in
                    guard let self else { return }
                    self.now = time
                    if time >= self.nextRefreshAt { self.refreshAll() }
                }
            }
        wakeObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshAll() }
            }
    }

    func setRefreshMinutes(_ value: Int) {
        guard Self.refreshOptions.contains(value), value != refreshMinutes else { return }
        refreshMinutes = value
        defaults.set(value, forKey: Self.intervalKey)
        refreshAll()
    }

    func save(_ subscription: Subscription) throws {
        let previous = subscriptions.first(where: { $0.id == subscription.id })
        var updated = subscriptions
        if let index = updated.firstIndex(where: { $0.id == subscription.id }) {
            updated[index] = subscription
        } else {
            updated.append(subscription)
        }
        let settings = try JSONEncoder().encode(updated)
        invalidatePace()
        if previous?.hasSameSource(as: subscription) != true {
            cancelRefresh(for: subscription.id)
            readings.removeValue(forKey: subscription.id)
        }
        defaults.set(settings, forKey: Self.subscriptionKey)
        subscriptions = updated
        if let previous, !previous.hasSameSource(as: subscription) {
            discardProfile(previous)
        }
        refresh(subscription)
        summarizeIfIdle()
    }

    func remove(_ subscription: Subscription) throws {
        let updated = subscriptions.filter { $0.id != subscription.id }
        let settings = try JSONEncoder().encode(updated)
        invalidatePace()
        cancelRefresh(for: subscription.id)
        readings.removeValue(forKey: subscription.id)
        defaults.set(settings, forKey: Self.subscriptionKey)
        subscriptions = updated
        discardProfile(subscription)
        summarizeIfIdle()
    }

    func refreshAll() {
        invalidatePace()
        now = .now
        nextRefreshAt = now.addingTimeInterval(Double(refreshMinutes) * 60)
        subscriptions.forEach { refresh($0) }
        summarizeIfIdle()
    }

    private func refresh(_ subscription: Subscription) {
        let id = subscription.id
        if subscription.requiresReconnect {
            readings[id] = UsageReading(issue: UsageError.reconnect.localizedDescription)
            return
        }
        guard refreshTasks[id] == nil else { return }
        readings[id, default: UsageReading()].refreshing = true
        refreshTasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await (subscription.provider == .chatGPT
                    ? CodexUsage.read(subscription) : ProviderCLI.read(subscription))
                try Task.checkCancellation()
                self.readings[id] = UsageReading(snapshot: snapshot)
            } catch {
                guard !Task.isCancelled else { return }
                var reading = self.readings[id, default: UsageReading()]
                reading.issue = error.localizedDescription
                reading.refreshing = false
                self.readings[id] = reading
            }
            self.now = .now
            self.refreshTasks[id] = nil
            self.summarizeIfIdle()
        }
    }

    private func invalidatePace() {
        paceTask?.cancel()
        paceTask = nil
        generatedPace = nil
    }

    private func summarizeIfIdle() {
        guard refreshTasks.isEmpty, !subscriptions.isEmpty else { return }
        let facts = PaceSummary(subscriptions: subscriptions, readings: readings, now: .now)
        paceTask = Task { [weak self] in
            guard let text = await facts.generate(), !Task.isCancelled,
                  facts.validUntil.map({ Date.now < $0 }) ?? true else { return }
            self?.generatedPace = (text, facts.validUntil)
        }
    }

    private func cancelRefresh(for id: UUID) {
        refreshTasks.removeValue(forKey: id)?.cancel()
    }

    func prepareConnection(_ subscription: Subscription) -> Subscription {
        var draft = subscription
        let directory = Self.profiles(for: draft.provider).appendingPathComponent(UUID().uuidString)
        if draft.provider == .chatGPT {
            draft.codexHome = directory.path
            draft.codexManagedProfile = true
        } else {
            draft.cliProfile = directory.path
        }
        return draft
    }

    func discardProfile(_ subscription: Subscription) {
        let path = subscription.provider == .chatGPT
            ? (subscription.codexManagedProfile == true ? subscription.codexHome : nil)
            : subscription.cliProfile
        guard let path else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        guard directory.deletingLastPathComponent().path == Self.profiles(for: subscription.provider).path,
              UUID(uuidString: directory.lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    private static func profiles(for provider: Provider) -> URL {
        let folder = switch provider {
        case .claude: "Claude"
        case .gemini: "Antigravity"
        case .chatGPT: "Codex"
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Quota Glance", isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
    }
}

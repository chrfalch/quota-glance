import AppKit
import Combine
import Security

@MainActor
final class SubscriptionStore: ObservableObject {
    static let refreshOptions = [1, 5, 15, 30]

    @Published private(set) var subscriptions: [Subscription]
    @Published private(set) var readings: [UUID: UsageReading] = [:]
    @Published private(set) var refreshMinutes: Int
    @Published private(set) var now = Date.now

    private let defaults: UserDefaults
    private let web = WebUsage()
    private var refreshTasks: [UUID: Task<Void, Never>] = [:]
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

    func save(_ subscription: Subscription, newSession: String?) throws {
        let previous = subscriptions.first(where: { $0.id == subscription.id })
        var updated = subscriptions
        if let index = updated.firstIndex(where: { $0.id == subscription.id }) {
            updated[index] = subscription
        } else {
            updated.append(subscription)
        }
        let settings = try JSONEncoder().encode(updated)
        if let newSession {
            let cookie = try BrowserSession.normalized(newSession, for: subscription.provider)
            try SessionKeychain.set(cookie, for: subscription.id)
        } else if previous == nil && subscription.provider.needsBrowserSession {
            throw UsageError.missingSession
        }
        if newSession != nil || previous?.hasSameSource(as: subscription) != true {
            cancelRefresh(for: subscription.id)
            readings.removeValue(forKey: subscription.id)
        }
        defaults.set(settings, forKey: Self.subscriptionKey)
        subscriptions = updated
        refresh(subscription)
    }

    func remove(_ subscription: Subscription) throws {
        let updated = subscriptions.filter { $0.id != subscription.id }
        let settings = try JSONEncoder().encode(updated)
        if subscription.provider.needsBrowserSession { try SessionKeychain.remove(subscription.id) }
        cancelRefresh(for: subscription.id)
        readings.removeValue(forKey: subscription.id)
        defaults.set(settings, forKey: Self.subscriptionKey)
        subscriptions = updated
    }

    func refreshAll() {
        now = .now
        nextRefreshAt = now.addingTimeInterval(Double(refreshMinutes) * 60)
        subscriptions.forEach { refresh($0) }
    }

    private func refresh(_ subscription: Subscription) {
        let id = subscription.id
        guard refreshTasks[id] == nil else { return }
        readings[id, default: UsageReading()].refreshing = true
        refreshTasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let snapshot: UsageSnapshot
                if subscription.provider.needsBrowserSession {
                    let cookie = try SessionKeychain.read(id)
                    snapshot = try await self.web.read(subscription, cookie: cookie)
                } else {
                    snapshot = try await CodexUsage.read(subscription)
                }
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
        }
    }

    private func cancelRefresh(for id: UUID) {
        refreshTasks.removeValue(forKey: id)?.cancel()
    }
}

private enum SessionKeychain {
    private static let service = "com.quotaglance.app.browser-session"

    private static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString
        ]
    }

    static func read(_ id: UUID) throws -> String {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        attributes[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { throw UsageError.missingSession }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw UsageError.invalidSession
        }
        return value
    }

    static func set(_ value: String, for id: UUID) throws {
        var attributes = query(id)
        let secret = Data(value.utf8)
        let changes = [kSecValueData as String: secret] as CFDictionary
        var status = SecItemUpdate(attributes as CFDictionary, changes)
        if status == errSecItemNotFound {
            attributes[kSecValueData as String] = secret
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }
}

private struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        if status == errSecInteractionNotAllowed {
            return "Unlock your login Keychain or replace this session in Settings."
        }
        return "Keychain couldn’t access this session (\(status))."
    }
}

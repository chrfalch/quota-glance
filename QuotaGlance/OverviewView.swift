import AppKit
import SwiftUI

@MainActor
struct OverviewView: View {
    @ObservedObject var store: SubscriptionStore
    let openSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Quota Glance")
                        .font(.system(size: 19, weight: .semibold))
                    Text("Subscription usage")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Refreshing usage")
                } else {
                    Button(action: store.refreshAll) {
                        Image(systemName: "arrow.clockwise")
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh now")
                    .accessibilityLabel("Refresh now")
                    .disabled(store.subscriptions.isEmpty)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 13)
            .padding(.bottom, store.paceSummary == nil ? 13 : 8)

            if let summary = store.paceSummary {
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }

            Divider()

            if store.subscriptions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 25, weight: .light))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Add a subscription")
                        .font(.headline)
                    Text("Track Claude, Antigravity, and Codex usage.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Open Settings", action: openSettings)
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
            } else {
                ScrollView {
                    VStack(spacing: 9) {
                        ForEach(store.subscriptions) { subscription in
                            UsageCard(
                                subscription: subscription,
                                reading: store.readings[subscription.id] ?? UsageReading(),
                                time: store.now
                            )
                        }
                    }
                    .padding(12)
                }
                .frame(height: scrollHeight)
            }

            Divider()

            HStack(spacing: 10) {
                Button("Settings…", action: openSettings)
                    .buttonStyle(.borderless)
                    .keyboardShortcut(",", modifiers: .command)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("q", modifiers: .command)
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 354)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var scrollHeight: CGFloat {
        let estimate = store.subscriptions.reduce(24) { height, subscription in
            let reading = store.readings[subscription.id]
            let windows = reading?.snapshot?.windows ?? []
            let detail = windows.reduce(0) { $0 + ($1.resetsAt == nil ? 27 : 40) }
            return height + 77 + detail + (reading?.issue == nil ? 0 : 42)
        }
        return CGFloat(min(412, estimate))
    }
}

private struct UsageCard: View {
    let subscription: Subscription
    let reading: UsageReading
    let time: Date

    private var current: UsageWindow? { reading.currentWindow(at: time) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                ProviderSquare(provider: subscription.provider, level: current?.level ?? .unknown)
                VStack(alignment: .leading, spacing: 2) {
                    Text(subscription.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(subscription.provider.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if let current {
                    Text(current.remainingText)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .fixedSize()
                        .accessibilityLabel("Lowest quota, \(current.remainingText)")
                }
                if let dashboard = subscription.dashboard {
                    Link(destination: dashboard) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(5)
                    }
                    .foregroundStyle(.secondary)
                    .help("Open usage dashboard")
                    .accessibilityLabel("Open usage dashboard for \(subscription.name)")
                }
            }

            if let issue = reading.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if current == nil {
                Text(reading.refreshing ? "Checking usage…" : "Waiting for a fresh reading…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let snapshot = reading.snapshot {
                Divider()
                ForEach(Array(snapshot.windows.enumerated()), id: \.offset) { _, window in
                    WindowRow(window: window, current: current != nil)
                }
                HStack {
                    if let account = snapshot.account, !account.isEmpty {
                        Text(account)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 5)
                    let stamp = snapshot.capturedAt.formatted(
                        snapshot.capturedAt.distance(to: time) > 86_400
                            ? .dateTime.month().day().hour().minute()
                            : .dateTime.hour().minute()
                    )
                    Text(current == nil ? "Last known \(stamp)" : "Checked \(stamp)")
                        .fixedSize()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

private struct WindowRow: View {
    let window: UsageWindow
    let current: Bool

    private static let remainingGradient = LinearGradient(
        stops: [
            .init(color: Color(nsColor: UsageLevel.critical.fill), location: 0),
            .init(color: Color(nsColor: UsageLevel.critical.fill), location: 0.10),
            .init(color: Color(nsColor: UsageLevel.low.fill), location: 0.30),
            .init(color: Color(nsColor: UsageLevel.low.fill), location: 0.50),
            .init(color: Color(nsColor: UsageLevel.available.fill), location: 0.80),
            .init(color: Color(nsColor: UsageLevel.available.fill), location: 1)
        ],
        startPoint: .leading, endPoint: .trailing
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(window.name)
                Spacer()
                Text(window.remainingText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            GeometryReader { geometry in
                let filledWidth = geometry.size.width * window.remaining / 100
                Capsule()
                    .fill(.primary.opacity(0.08))
                    .overlay(alignment: .leading) {
                        if filledWidth > 0 {
                            Group {
                                if current {
                                    Self.remainingGradient
                                } else {
                                    Color(nsColor: UsageLevel.unknown.fill)
                                }
                            }
                            // Keep the color scale tied to the full track as the capsule gets shorter.
                            .mask(alignment: .leading) { Capsule().frame(width: filledWidth) }
                        }
                    }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
            if let reset = window.resetsAt {
                Text("Resets \(reset.formatted(.dateTime.weekday(.abbreviated).hour().minute()))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct ProviderSquare: View {
    let provider: Provider
    let level: UsageLevel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        Image(provider.markAsset)
            .renderingMode(.original)
            .resizable()
            .scaledToFit()
            .frame(width: 18, height: 18)
            .frame(width: 28, height: 28)
            .background(.white, in: shape)
            .overlay { shape.strokeBorder(Color(nsColor: level.fill), lineWidth: 2) }
            .accessibilityHidden(true)
    }
}

import AppKit
import Foundation
import SwiftUI

@MainActor
struct PreferencesView: View {
    @ObservedObject var store: SubscriptionStore
    @State private var editor: EditorRoute?
    @State private var removal: Subscription?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Subscriptions")
                        .font(.title2.weight(.semibold))
                    Text("Each subscription adds a square to your menu bar.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    editor = EditorRoute()
                } label: {
                    Label("Add Subscription", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }

            if store.subscriptions.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "square.stack")
                        .font(.system(size: 28, weight: .light))
                        .accessibilityHidden(true)
                    Text("No subscriptions yet")
                        .font(.headline)
                    Text("Connect a provider to see its coding quota.")
                        .font(.subheadline)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(store.subscriptions) { subscription in
                            subscriptionRow(subscription)
                            if subscription.id != store.subscriptions.last?.id { Divider() }
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .frame(maxHeight: .infinity)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            }

            Divider()

            HStack {
                Text("Refresh usage every")
                Spacer()
                Picker("Refresh usage every", selection: Binding(
                    get: { store.refreshMinutes }, set: { store.setRefreshMinutes($0) }
                )) {
                    ForEach(SubscriptionStore.refreshOptions, id: \.self) { minutes in
                        Text(minutes == 1 ? "1 minute" : "\(minutes) minutes").tag(minutes)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }

            HStack(spacing: 14) {
                legend("Above 30%", level: .available)
                legend(">10% to 30%", level: .low)
                legend("10% or less", level: .critical)
                legend("Unavailable", level: .unknown)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(minWidth: 490, minHeight: 415)
        .sheet(item: $editor) { route in
            SubscriptionEditor(store: store, subscription: route.subscription)
        }
        .alert("Remove subscription?", isPresented: Binding(
            get: { removal != nil },
            set: { if !$0 { removal = nil } }
        ), presenting: removal) { subscription in
            Button("Remove", role: .destructive) {
                do {
                    try store.remove(subscription)
                } catch {
                    self.error = error.localizedDescription
                }
                removal = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: { subscription in
            Text("Remove \(subscription.name) and its Quota Glance CLI profile?")
        }
        .alert("Couldn’t remove subscription", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func subscriptionRow(_ subscription: Subscription) -> some View {
        let reading = store.readings[subscription.id]
        let current = reading?.currentWindow(at: store.now)
        return HStack(spacing: 10) {
            ProviderSquare(provider: subscription.provider, level: current?.level ?? .unknown)
            VStack(alignment: .leading, spacing: 3) {
                Text(subscription.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(subscription.provider.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(current?.remainingText ?? (reading?.refreshing == true ? "Checking…" : "Unavailable"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Button(subscription.requiresReconnect ? "Reconnect…" : "Edit…") {
                editor = EditorRoute(subscription: subscription)
            }
            Button {
                removal = subscription
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("Remove \(subscription.name)")
            .help("Remove \(subscription.name)")
        }
        .padding(.vertical, 10)
    }

    private func legend(_ label: String, level: UsageLevel) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(nsColor: level.fill))
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(label)
        }
    }

    private struct EditorRoute: Identifiable {
        let id = UUID()
        var subscription: Subscription?
    }
}

@MainActor
private struct SubscriptionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: SubscriptionStore
    let subscription: Subscription?

    @State private var provider: Provider
    @State private var name: String
    @State private var signIn: ProviderSignIn?
    @State private var signInTask: Task<Void, Never>?
    @State private var attempt: UUID?
    @State private var code = ""
    @FocusState private var codeFocused: Bool
    @State private var codeSubmitted = false
    @State private var error: String?
    @State private var needsAntigravityUpdate = false

    init(store: SubscriptionStore, subscription: Subscription?) {
        self.store = store
        self.subscription = subscription
        _provider = State(initialValue: subscription?.provider ?? .claude)
        _name = State(initialValue: subscription?.name ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(subscription == nil ? "Add Subscription" : "Edit Subscription")
                .font(.title2.weight(.semibold))

            if subscription == nil {
                Picker("Provider", selection: $provider) {
                    ForEach(Provider.allCases) { option in
                        Label(option.name, image: option.markAsset).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .disabled(connecting)
            }

            TextField("Name", text: $name, prompt: Text("Optional, for example Work"))
                .disabled(connecting)

            if let signIn {
                signInControls(signIn)
            } else if connecting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Starting \(provider.name) sign-in…")
                }
                .foregroundStyle(.secondary)
            } else if !installed {
                Link("Install the \(provider.name) CLI", destination: provider.installURL)
            } else if provider == .gemini {
                Text("Tracks Antigravity’s Gemini coding quota.")
                    .foregroundStyle(.secondary)
            }

            if let problem = error {
                Text(problem)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if needsAntigravityUpdate {
                Link("Get Antigravity CLI", destination: provider.installURL)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if !connecting {
                    if subscription != nil {
                        Button("Save Name") { save(draft) }
                    }
                    Button(subscription == nil ? "Connect" : "Reconnect", action: connect)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 440)
        .onChange(of: provider) { _, _ in
            error = nil
            needsAntigravityUpdate = false
        }
        .onDisappear {
            attempt = nil
            signInTask?.cancel()
        }
    }

    private var connecting: Bool { signInTask != nil }

    private var installed: Bool {
        provider == .chatGPT ? CodexUsage.isInstalled(for: draft) : ProviderCLI.isInstalled(provider)
    }

    private var draft: Subscription {
        var value = subscription ?? Subscription(provider: provider, name: "")
        let nickname = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if nickname.isEmpty {
            let names = Set(store.subscriptions.filter { $0.id != value.id }.map(\.name))
            var candidate = provider.name
            var suffix = 1
            while names.contains(candidate) {
                suffix += 1
                candidate = "\(provider.name) \(suffix)"
            }
            value.name = candidate
        } else {
            value.name = nickname
        }
        return value
    }

    private func signInControls(_ signIn: ProviderSignIn) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let deviceCode = signIn.deviceCode {
                Text(deviceCode)
                    .font(.system(size: 20, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                Text("Enter this code on the provider’s sign-in page.")
                    .foregroundStyle(.secondary)
                Button("Copy Code & Open Browser") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(deviceCode, forType: .string)
                    openBrowser(signIn.url)
                }
                .buttonStyle(.borderedProminent)
            } else if let submit = signIn.submitCode, !codeSubmitted {
                Text(provider == .gemini
                     ? "Enter the code or callback URL from the Antigravity page."
                     : "Enter the code shown in your browser.")
                    .foregroundStyle(.secondary)
                HStack {
                    SecureField("Authorization code", text: $code)
                        .focused($codeFocused)
                        .task { codeFocused = true }
                    Button("Paste") {
                        if let copied = NSPasteboard.general.string(forType: .string) {
                            code = copied.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        codeFocused = true
                    }
                    .accessibilityLabel("Paste authorization code")
                }
                Button("Submit Code") {
                    submit(code.trimmingCharacters(in: .whitespacesAndNewlines))
                    code = ""
                    codeSubmitted = true
                }
                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Open Browser Again") { openBrowser(signIn.url) }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(codeSubmitted ? "Completing sign-in…" : "Finish signing in in your browser.")
                }
                .foregroundStyle(.secondary)
                if !codeSubmitted {
                    Button("Open Browser Again") { openBrowser(signIn.url) }
                }
            }
        }
    }

    private func connect() {
        error = nil
        needsAntigravityUpdate = false
        guard installed else {
            error = "Install the provider CLI, then try connecting again."
            return
        }
        let value = store.prepareConnection(draft)
        let id = UUID()
        attempt = id
        let handoff: @Sendable (ProviderSignIn) -> Void = { next in
            Task { @MainActor in
                guard attempt == id else { return }
                let shouldOpen = signIn?.url != next.url && next.deviceCode == nil
                signIn = next
                code = ""
                codeSubmitted = false
                if shouldOpen { openBrowser(next.url) }
            }
        }
        signInTask = Task {
            do {
                if value.provider == .chatGPT {
                    try await CodexUsage.connect(value, handoff: handoff)
                } else {
                    try await ProviderCLI.connect(value, handoff: handoff)
                }
                try Task.checkCancellation()
                try store.save(value)
                dismiss()
            } catch {
                store.discardProfile(value)
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    if case .updateAntigravity? = error as? ProviderCLIError { needsAntigravityUpdate = true }
                }
            }
            if attempt == id { attempt = nil }
            signInTask = nil
            signIn = nil
            code = ""
        }
    }

    private func save(_ value: Subscription) {
        do {
            try store.save(value)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func openBrowser(_ url: URL) {
        if !NSWorkspace.shared.open(url) {
            error = "macOS couldn’t open the sign-in page. Try opening it again."
        }
    }
}

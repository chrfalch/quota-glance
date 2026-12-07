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
                    Text("Add a Claude, Gemini, or ChatGPT account to begin.")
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
            SubscriptionEditor(subscription: route.subscription) { subscription, session in
                try store.save(subscription, newSession: session)
            }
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
            Text("Remove \(subscription.name) and any saved session for it from Quota Glance?")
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
            Button("Edit…") { editor = EditorRoute(subscription: subscription) }
                .accessibilityLabel("Edit \(subscription.name)")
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
    @State private var provider: Provider
    @State private var name: String
    @State private var organization: String
    @State private var googleAccount: String
    @State private var codexExecutable: String
    @State private var codexHome: String
    @State private var browserSession = ""
    @State private var showsHelp: Bool
    @State private var error: String?

    let subscription: Subscription?
    let save: (Subscription, String?) throws -> Void

    init(subscription: Subscription?, save: @escaping (Subscription, String?) throws -> Void) {
        self.subscription = subscription
        self.save = save
        _provider = State(initialValue: subscription?.provider ?? .claude)
        _name = State(initialValue: subscription?.name ?? "")
        _organization = State(initialValue: subscription?.organizationID?.uuidString.lowercased() ?? "")
        _googleAccount = State(initialValue: String(subscription?.googleAccountIndex ?? 0))
        _codexExecutable = State(initialValue: subscription?.codexExecutable ?? "")
        _codexHome = State(initialValue: subscription?.codexHome ?? "")
        _showsHelp = State(initialValue: subscription == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(subscription == nil ? "Add Subscription" : "Edit Subscription")
                .font(.title2.weight(.semibold))

            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if subscription == nil {
                        Picker("Provider", selection: $provider) {
                            ForEach(Provider.allCases) { Text($0.name).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityLabel("Provider")
                    }

                    field("Name", placeholder: "Personal, Work, or Max", text: $name)

                    if provider.needsBrowserSession {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(provider == .claude ? "Claude session key" : "Gemini Cookie header")
                                .font(.subheadline.weight(.semibold))
                            SecureField(
                                subscription == nil ? "Paste from your browser" : "Leave blank to keep the saved session",
                                text: $browserSession
                            )
                            Text("Saved in your Mac’s Keychain.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if provider == .claude {
                            field("Organization ID (optional)", placeholder: "Workspace UUID", text: $organization)
                        } else {
                            field("Google account index", placeholder: "0", text: $googleAccount)
                        }
                    } else {
                        field("Codex executable (optional)", placeholder: "Find Codex automatically", text: $codexExecutable)
                        field("Codex home (optional)", placeholder: "~/.codex", text: $codexHome)
                    }

                    DisclosureGroup("Connection instructions", isExpanded: $showsHelp) {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(connectionInstructions)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Link("Open usage dashboard", destination: dashboard)
                            if provider == .chatGPT {
                                Link("Codex CLI setup", destination: URL(string: "https://developers.openai.com/codex/cli")!)
                            }
                        }
                        .font(.caption)
                        .padding(.top, 5)
                    }
                }
                .padding(1)
            }
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(subscription == nil ? "Add" : "Save", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 465, height: 450)
        .onChange(of: provider) { _, _ in
            browserSession = ""
            error = nil
        }
    }

    private func field(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.subheadline.weight(.semibold))
            TextField(placeholder, text: text)
                .accessibilityLabel(Text(label))
        }
    }

    private var dashboard: URL {
        var draft = Subscription(provider: provider, name: name)
        if let index = Int(googleAccount), index >= 0 { draft.googleAccountIndex = index }
        return draft.dashboard
    }

    private var connectionInstructions: String {
        switch provider {
        case .claude:
            "In Chrome, sign in to the Claude account you want to track. Open the usage dashboard, press ⌥⌘I, select Network, then reload the page. Select the usage request on claude.ai and copy the sessionKey value from its Cookies tab. For a login with several Claude workspaces, copy the UUID between organizations/ and /usage from that request’s URL."
        case .gemini:
            "In Chrome, open your Gemini usage dashboard. Press ⌥⌘I, select Network, then reload. Select the executeQuery request on gemini.google.com and copy the Cookie value under Headers → Request Headers. In the dashboard URL, /u/1 means account index 1, /u/2 means 2, and no /u/ segment means 0."
        case .chatGPT:
            "Install the Codex CLI, then run codex login in Terminal and choose your ChatGPT account. For a second account, run CODEX_HOME=$HOME/.codex-work codex login and enter ~/.codex-work as its Codex home. The square shows Codex quota included with your ChatGPT plan."
        }
    }

    private func commit() {
        var draft = subscription ?? Subscription(provider: provider, name: "")
        draft.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let organization = organization.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = browserSession.trimmingCharacters(in: .whitespacesAndNewlines)
        switch provider {
        case .claude:
            draft.organizationID = UUID(uuidString: organization)
            if !organization.isEmpty, draft.organizationID == nil {
                error = "Enter a Claude organization UUID."
                return
            }
        case .gemini:
            guard let index = Int(googleAccount.trimmingCharacters(in: .whitespacesAndNewlines)), index >= 0 else {
                error = "Enter a Google account index of 0 or higher."
                return
            }
            draft.googleAccountIndex = index
        case .chatGPT:
            draft.codexExecutable = codexExecutable.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.codexHome = codexHome.trimmingCharacters(in: .whitespacesAndNewlines)
            for path in [draft.codexExecutable, draft.codexHome] where !path.isEmpty {
                guard path.hasPrefix("/") || path.hasPrefix("~/") else {
                    error = "Enter an absolute path or a path starting with ~/."
                    return
                }
            }
        }
        do {
            try save(draft, session.isEmpty ? nil : session)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

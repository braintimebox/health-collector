import SwiftUI
import HealthCollectorCore

struct ExportTab: View {
    @ObservedObject var runtime: CollectorRuntime
    var initialRoute: String?
    @State private var pushed: String?

    private let cards: [(String, String, String)] = [
        ("Manual", "square.and.arrow.up", "Run a collection and send it now"),
        ("Automated", "clock.arrow.circlepath", "What iOS actually permits"),
        ("Sync to Mac", "desktopcomputer", "Not implemented"),
        ("Server", "server.rack", "Endpoint, token, test, sync"),
        ("Shortcuts", "bolt.horizontal", "Planned"),
        ("Help", "questionmark.circle", "How it works"),
    ]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(cards, id: \.0) { card in
                    NavigationLink {
                        destination(card.0)
                    } label: {
                        CardTile(title: card.0, symbol: card.1, subtitle: card.2)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()

            StatusStrip(runtime: runtime)
                .padding(.horizontal)
                .padding(.bottom)
        }
        .background(Color(.systemGroupedBackground))
        .navigationDestination(item: $pushed) { title in destination(title) }
        .onAppear {
            if pushed == nil, let initialRoute { pushed = initialRoute }
        }
        .navigationTitle("Export")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    runtime.syncNow(trigger: .manual)
                } label: {
                    Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                }
            }
        }
    }

    @ViewBuilder
    private func destination(_ title: String) -> some View {
        switch title {
        case "Manual": ManualExportView(runtime: runtime)
        case "Automated": AutomatedView(runtime: runtime)
        case "Server": ServerView(runtime: runtime)
        case "Shortcuts": ShortcutsView()
        case "Help": HelpView()
        default: SyncToMacView()
        }
    }
}

struct CardTile: View {
    let title: String
    let symbol: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: symbol).font(.title2)
            Text(title).font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 108, alignment: .topLeading)
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Настоящее состояние очереди, а не «всё хорошо».
struct StatusStrip: View {
    @ObservedObject var runtime: CollectorRuntime

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Collector").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            StatusRow(title: "Queue", value: "\(runtime.state.queueDepth)",
                      tone: runtime.state.queueDepth > 0 ? .warn : .good)
            StatusRow(title: "Oldest pending", value: duration(runtime.state.oldestPending),
                      tone: (runtime.state.oldestPending ?? 0) > 86_400 ? .warn : .neutral)
            StatusRow(title: "Last success", value: relative(runtime.state.lastSuccessAt))
            StatusRow(title: "Last run", value: relative(runtime.state.lastRunAt))
            if let error = runtime.state.lastError {
                StatusRow(title: "Last error", value: error, tone: .bad)
                    .lineLimit(3)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Manual

struct ManualExportView: View {
    @ObservedObject var runtime: CollectorRuntime
    @State private var range: Range = .today
    @State private var sending = false
    @State private var result: String?

    enum Range: String, CaseIterable, Identifiable {
        case today = "Today", week = "7 days", month = "30 days", everything = "All history"
        var id: String { rawValue }

        var period: CollectionPeriod {
            switch self {
            case .today: return .day
            case .week: return .week
            case .month: return .month
            case .everything: return .all
            }
        }
    }

    var body: some View {
        Form {
            Section("Period") {
                Picker("Range", selection: $range) { ForEach(Range.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.inline)
                Text("The period sets the window this run reads. The automatic path keeps its own cursor, and a manual run never moves it — so looking at the last 24 hours cannot skip what the cursor had not reached yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Result") {
                StatusRow(title: "New rows", value: "\(runtime.state.lastRunCollected)")
                StatusRow(title: "Accepted", value: "\(runtime.state.lastRunAccepted)", tone: .good)
                if let error = runtime.state.lastError {
                    StatusRow(title: "Error", value: error, tone: .bad)
                }
            }
            Section {
                Button {
                    sending = true
                    result = nil
                    runtime.exportWindow(period: range.period) { message in
                        result = message
                        sending = false
                    }
                } label: {
                    HStack {
                        Spacer()
                        Text(sending ? "Collecting…" : "Collect and send").bold()
                        Spacer()
                    }
                }
                .disabled(sending)
                if let result {
                    Text(result).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Text("Manual runs go through the same Outbox and the same acknowledgement rules. Nothing here bypasses the queue.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Manual")
    }
}

// MARK: - Automated

struct AutomatedView: View {
    @ObservedObject var runtime: CollectorRuntime
    @State private var enabled = AppSettings.automationEnabled

    var body: some View {
        Form {
            Section {
                Toggle("Automatic collection", isOn: $enabled)
                    // The switch is applied to the runtime immediately; writing the
                    // setting alone would leave the behaviour unchanged until the next
                    // launch, which is exactly what made this toggle decorative.
                    .onChange(of: enabled) { _, value in runtime.setAutomation(value) }
                    .onAppear { enabled = runtime.state.automationEnabled }
                Text("iOS decides when a background wake-up happens. The collector registers an observer and enables background delivery; it does not promise a schedule.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Last run") {
                StatusRow(title: "Run", value: relative(runtime.state.lastRunAt))
                StatusRow(title: "Success", value: relative(runtime.state.lastSuccessAt))
                StatusRow(title: "Trigger", value: runtime.state.triggerLabel)
            }
            Section("Queue") {
                StatusRow(title: "Pending", value: "\(runtime.state.queueDepth)",
                          tone: runtime.state.queueDepth > 0 ? .warn : .good)
                StatusRow(title: "Dead letter", value: "\(runtime.state.deadCount)",
                          tone: runtime.state.deadCount > 0 ? .bad : .good)
                StatusRow(title: "Oldest pending", value: duration(runtime.state.oldestPending))
            }
            Section {
                Text("Background delivery, observer wake-ups and BGTaskScheduler are the only mechanisms available. A force-quit stops transfers until you open the app again — that is an iOS rule, not a setting.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Automated")
    }
}

// MARK: - Server

struct ServerView: View {
    @ObservedObject var runtime: CollectorRuntime
    @State private var url = AppSettings.serverURL
    @State private var token = ""
    @State private var check: String?
    @State private var checking = false
    @State private var saveMessage: String?
    @State private var saveTone: StatusRow.Tone = .neutral
    @State private var tokenState: (String, StatusRow.Tone) = ("checking", .neutral)

    var body: some View {
        Form {
            Section("Endpoint") {
                TextField("https://host:port", text: $url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField(tokenFieldPlaceholder, text: $token)
                Button("Save") { save() }
                if let saveMessage {
                    StatusRow(title: "Saved", value: saveMessage, tone: saveTone)
                }
            }
            Section("Stored token") {
                StatusRow(title: "Keychain", value: tokenState.0, tone: tokenState.1)
                Text("A token is never written to UserDefaults or to the binary. If the Keychain refuses the write, the screen says so instead of reporting success.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Connection") {
                StatusRow(title: "API", value: check ?? "not checked",
                          tone: check == nil ? .neutral : (check == "ok" ? .good : .bad))
                Button(checking ? "Checking…" : "Test connection") {
                    checking = true
                    check = nil
                    runtime.testServer { result in
                        check = result
                        checking = false
                    }
                }
                .disabled(checking || url.isEmpty)
            }
            Section("Sync") {
                StatusRow(title: "Awaiting send", value: "\(runtime.state.queueDepth)")
                StatusRow(title: "Last success", value: relative(runtime.state.lastSuccessAt))
                StatusRow(title: "Last error", value: runtime.state.lastError ?? "none",
                          tone: runtime.state.lastError == nil ? .good : .bad)
                Button("Send now") { runtime.syncNow(trigger: .manual) }
                Text("Uses the existing measurement contract: idempotent by (user, record id), deletes as tombstones, per-record acknowledgement.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Server")
        .onAppear { refreshTokenState() }
    }

    /// "stored" and "unreadable" must not look the same in the prompt: the second
    /// is a fault the user has to fix, and the old boolean made them identical.
    private var tokenFieldPlaceholder: String {
        switch AppSettings.tokenState {
        case .present: return "Token (saved in Keychain)"
        case .absent: return "Token"
        case .unavailable: return "Token (Keychain unreadable — enter it again)"
        }
    }

    /// Saves through the same parser the runtime uses, so the screen cannot accept
    /// an address the transport will refuse — one opinion, not two that drift.
    private func save() {
        switch ServerEndpoint.parse(url) {
        case .success(let endpoint):
            url = endpoint.url.absoluteString
            AppSettings.serverURL = endpoint.url.absoluteString
            saveMessage = "endpoint saved: \(endpoint.host)"
            saveTone = .good
        case .failure(.empty):
            // Clearing is legitimate: it means "send nothing", which the runtime honours.
            AppSettings.serverURL = ""
            saveMessage = "endpoint cleared — nothing will be sent"
            saveTone = .warn
        case .failure(let error):
            // Not saved on purpose: storing an address the transport refuses while the
            // field shows something else is how a typo looks like a working setting.
            saveMessage = "not saved — \(error)"
            saveTone = .bad
        }

        if !token.isEmpty {
            switch AppSettings.setToken(token) {
            case .success:
                token = ""
                saveMessage = (saveMessage ?? "") + "; token stored in Keychain"
            case .failure(let error):
                saveMessage = "\(error)"
                saveTone = .bad
            }
        }
        refreshTokenState()
    }

    private func refreshTokenState() {
        switch AppSettings.readToken() {
        case .success(let value):
            tokenState = value == nil ? ("not set", .warn) : ("stored", .good)
        case .failure(let error):
            tokenState = ("unreadable — \(error)", .bad)
        }
    }
}

// MARK: - Honest placeholders

struct SyncToMacView: View {
    var body: some View {
        List {
            Section {
                Label("Not implemented", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text("Mac sync needs a receiver on the Mac. Today there is no such receiver, and the app will not show a connected state for something that does not exist. The planned path is the same measurement API over the local network.").font(.caption).foregroundStyle(.secondary)
            }
            Section("What it would take") {
                Text("1. A receiver on the Mac exposing the measurement endpoint.")
                Text("2. Discovery: Bonjour, or a fixed address you enter once.")
                Text("3. The same outbox rules — a Mac is just another server.")
            }
            .font(.callout)
        }
        .navigationTitle("Sync to Mac")
    }
}

struct ShortcutsView: View {
    var body: some View {
        List {
            Section {
                Label("Not implemented", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text("App Intents are not written yet. The three planned actions map to existing core calls, so the work is the intent layer, not the logic.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Planned actions") {
                Text("Sync Now — drains the outbox once.")
                Text("Collect Health Data — reads HealthKit into the outbox.")
                Text("Get Collector Status — returns queue depth and last success.")
            }
            .font(.callout)
        }
        .navigationTitle("Shortcuts")
    }
}

struct HelpView: View {
    var body: some View {
        List {
            Section("Permissions") {
                Text("The app asks for read access to the types it collects. iOS cannot tell an app whether read access was granted: a denied type simply looks empty. Full access and denied access are indistinguishable, and limited access is the only state an app can positively identify.")
            }
            Section("How collection works") {
                Text("An anchored query returns samples added since the stored cursor. Rows are written to the local outbox before the cursor moves, so a crash replays a window instead of skipping it.")
            }
            Section("Delivery") {
                Text("The engine sends batches, and settles a row only when the server names its id as accepted. An unreadable answer is treated as unconfirmed and retried later with backoff — never as success.")
            }
            Section("Troubleshooting") {
                Text("Empty days with data in Apple Health usually mean permissions were revoked for the app. A queue that never drains means the endpoint or token is wrong — check Server.")
            }
        }
        .navigationTitle("Help")
    }
}

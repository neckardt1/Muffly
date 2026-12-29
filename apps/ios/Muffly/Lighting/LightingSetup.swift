import SwiftUI
import Network

struct NearbyMini: Identifiable, Equatable {
    let name: String
    let ticket: String
    var manual = false
    var id: String { ticket }

    static func hint(_ txt: [String: String]) -> String? {
        guard txt["v"] == "2", let n = txt["n"].flatMap(Int.init), (1...16).contains(n) else { return nil }
        var ticket = ""
        for i in 0..<n {
            guard let part = txt["t\(i)"], (1...200).contains(part.utf8.count),
                  part.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            ticket += part
        }
        return ticket
    }
}

@MainActor @Observable
private final class MiniDiscovery {
    private var browser: NWBrowser?
    private(set) var found: [NearbyMini] = []
    private(set) var unavailable = false

    func start() {
        stop()
        unavailable = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_muffin-pair._udp", domain: "local."),
                                using: .udp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .waiting, .failed: self.unavailable = true
                case .ready: self.unavailable = false
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                var seen: Set<String> = []
                self.found = results.compactMap { result -> NearbyMini? in
                    guard case .service(let name, _, _, _) = result.endpoint,
                          case .bonjour(let txt) = result.metadata,
                          let ticket = NearbyMini.hint(txt.dictionary),
                          (try? LightingPeer.pairingAddress(ticket)) != nil,
                          seen.insert(ticket).inserted else { return nil }
                    return NearbyMini(name: name, ticket: ticket)
                }.sorted { $0.name < $1.name }
            }
        }
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        found = []
    }
}

struct LightingSetup: View {
    let store: LightingStore
    let owner: UUID?
    @State private var discovery = MiniDiscovery()
    @State private var selected: NearbyMini?
    @State private var manual = ""
    @State private var code = ""
    @State private var reveal = false
    @FocusState private var typing: Bool
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Daily sunrise and sunset", systemImage: "sun.horizon.fill")
                        .font(.headline).foregroundStyle(.primary, .orange)
                    Text("Your Mac mini fades the lights on schedule, even when your iPhone is offline.")
                        .font(.subheadline)
                }
                .padding(.vertical, 4)
            }
            if store.failure == .keychain {
                Section {
                    Text(LightingFailure.keychain.rawValue)
                    Button("Try again") { store.open(owner: owner) }
                }
            } else if !store.phoneID.isEmpty {
                Section {
                    NavigationLink {
                        LightingKeySetup(store: store, owner: owner)
                    } label: {
                        Label("Connect with public keys", systemImage: "qrcode")
                    }
                    .disabled(store.busy)
                } footer: {
                    Text("Requires an updated Mini service and approval by its owner. For local setup with a code, use Nearby Mini below.")
                }
                nearby
                manualEntry
            }
        }
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
        .onChange(of: phase) {
            if phase != .active { reveal = false }
            if phase == .background {
                code = ""
                if selected != nil { cancel() }
                discovery.stop()
            } else if phase == .active {
                discovery.start()
            }
        }
        .sheet(item: $selected) { mini in
            let closed = !mini.manual && !store.busy && !discovery.found.contains(mini)
            NavigationStack {
                Form {
                    Section {
                        Label(mini.name, systemImage: "macmini").font(.headline)
                        HStack {
                            SecureField("10-letter code", text: $code)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .keyboardType(.asciiCapable)
                                .font(.title2.monospaced())
                                .privacySensitive()
                                .focused($typing)
                                .disabled(store.busy || closed)
                                .onChange(of: code) {
                                    if code.isEmpty { reveal = false }
                                }
                            if !code.isEmpty {
                                Button {
                                    reveal.toggle()
                                } label: {
                                    Image(systemName: reveal ? "eye.slash" : "eye")
                                }
                                .accessibilityLabel(reveal ? "Hide code" : "Show code")
                                .buttonStyle(.borderless)
                            }
                        }
                        if reveal {
                            Text(LightingCode(code)?.grouped ?? code)
                                .font(.title2.monospaced()).privacySensitive()
                        }
                    } footer: {
                        if LightingCode(code) == nil {
                            Text("Use 10 letters, A–Z except I and O. Only spaces and hyphens can separate them.")
                                .foregroundStyle(.orange)
                        } else {
                            Text("Enter both groups of five letters from your Mini. The hyphen is optional. Codes expire in 3 minutes.")
                        }
                    }
                    Section {
                        if closed {
                            Label(EnrollmentFailure.expired.rawValue, systemImage: "clock.badge.exclamationmark")
                                .foregroundStyle(.orange)
                        } else if store.busy {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Verifying Mini…")
                            }
                        } else {
                            Button("Pair Mini") {
                                typing = false
                                store.pair(ticket: mini.ticket, code: code, owner: owner)
                                code = ""
                            }
                            .disabled(LightingCode(code)?.isComplete != true)
                        }
                    } footer: {
                        if !closed, let failure = store.pairingFailure {
                            Text(failure.rawValue).foregroundStyle(.orange)
                        }
                    }
                }
                .navigationTitle("Pair with Mini")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { cancel() }
                    }
                }
            }
            .interactiveDismissDisabled()
            .task {
                do { try await Task.sleep(for: .milliseconds(300)) }
                catch { return }
                typing = true
            }
            .onChange(of: closed) {
                if closed { code = ""; typing = false }
            }
        }
    }

    private var nearby: some View {
        Section {
            if discovery.unavailable {
                Text("Allow Local Network access in Settings and check your Wi-Fi.")
                Button("Try again") { discovery.start() }
            } else if discovery.found.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Looking for a Mini…").foregroundStyle(.secondary)
                }
            } else {
                ForEach(discovery.found) { mini in
                    Button { choose(mini) } label: {
                        Label(mini.name, systemImage: "macmini")
                    }
                }
            }
        } header: {
            Text("Nearby")
        } footer: {
            Text("Open pairing on your Mac mini, then choose it here. Both devices need to be on the same local network.")
        }
    }

    private var manualEntry: some View {
        Section {
            DisclosureGroup("Use a Mini ticket") {
                TextField("Paste Mini ticket", text: $manual)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                let ticket = manual.trimmingCharacters(in: .whitespacesAndNewlines)
                if (try? LightingPeer.pairingAddress(ticket)) != nil {
                    Button("Enter pairing code") { choose(NearbyMini(name: "Mac mini", ticket: ticket, manual: true)) }
                } else if !ticket.isEmpty {
                    Text("Use a ticket with a private Mini address and no relay.").font(.footnote)
                }
            }
        } footer: {
            if store.pairingFailure == .canceled {
                Text(EnrollmentFailure.canceled.rawValue)
            } else {
                Text("If your Mini doesn’t appear, use its ticket to locate it. You’ll still need the code.")
            }
        }
    }

    private func choose(_ mini: NearbyMini) {
        store.clearPairingError()
        code = ""
        reveal = false
        selected = mini
    }

    private func cancel() {
        code = ""
        selected = nil
        store.cancelPairing()
    }
}

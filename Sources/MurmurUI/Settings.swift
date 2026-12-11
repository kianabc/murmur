import AppKit
import MurmurCleanup
import MurmurCore
import MurmurStore
import ServiceManagement
import SwiftUI

/// Tabs are addressable so the app can open straight to the one that matters —
/// landing a first-time user on General when they need Permissions is how the
/// setup step gets missed.
public enum SettingsTab: Hashable, Sendable {
    case general, cleanup, corrections, permissions, about
}

// MARK: - Model

@MainActor
public final class SettingsModel: ObservableObject {
    // General
    @Published var hotkey: Hotkey { didSet { onHotkeyChange?(hotkey) } }
    @Published var holdDelay: TimeInterval { didSet { HoldDelayPreference.stored = holdDelay } }
    @Published var insertion: InsertionMode { didSet { InsertionPreference.current = insertion } }
    @Published var micPolicy: MicrophonePolicy {
        didSet {
            guard micPolicy != oldValue else { return }
            MicrophonePreference.current = micPolicy
            onMicPolicyChange?(micPolicy)
        }
    }
    @Published var requireTextField: Bool { didSet { FocusGatePreference.isEnabled = requireTextField } }
    @Published var listeningTick: Bool { didSet { ListeningCue.isEnabled = listeningTick } }

    /// "" is Automatic.
    @Published var microphoneUID: String = MicrophoneChoice.selectedUID ?? "" {
        didSet {
            guard microphoneUID != oldValue else { return }
            MicrophoneChoice.selectedUID = microphoneUID.isEmpty ? nil : microphoneUID
            onMicrophoneChange?()
        }
    }
    @Published var microphones: [AudioInputDevice] = []
    var onMicrophoneChange: (() -> Void)?

    /// What Automatic would use right now, for its label.
    var automaticMicrophoneName: String {
        AudioDevices.candidates(preferredUID: nil, defaultID: AudioDevices.defaultInputID(), devices: microphones)
            .first?.name ?? "none found"
    }

    /// A picked microphone that has been unplugged since.
    var pickedMicrophoneIsMissing: Bool {
        !microphoneUID.isEmpty && !microphones.contains { $0.uid == microphoneUID }
    }

    // Cleanup — the key is written on commit, never from a view update.
    @Published var apiKey = ""
    @Published var hasStoredKey = false
    @Published var keyStatus: KeyStatus = .untested
    @Published var testingKey = false
    @Published var keyTestMessage = ""
    @Published var cleanupEnabled: Bool { didSet { CleanupPreference.isEnabled = cleanupEnabled } }
    @Published var skipShortPhrases: Bool { didSet { ShortPhrasePreference.isEnabled = skipShortPhrases } }
    @Published var skipShortMaxWords: Int { didSet { ShortPhrasePreference.maxWords = skipShortMaxWords } }
    /// Changing provider moves the model to that provider's cheapest, which is
    /// also the sensible default — nobody wants to be dropped onto the priciest
    /// option by switching vendors.
    @Published var cleanupProvider: CleanupProvider {
        didSet {
            guard cleanupProvider != oldValue else { return }
            cleanupModel = cleanupProvider.defaultModel
            apiKey = ""
            hasStoredKey = Keychain.isPresent(cleanupProvider.keychainAccount)
            keyStatus = KeyStatusStore.status(for: cleanupProvider)
            keyTestMessage = ""
        }
    }
    @Published var cleanupModel: CleanupModelSpec { didSet { CleanupPreference.model = cleanupModel } }

    // Corrections
    @Published var entries: [Correction] = []
    @Published var heard = ""
    @Published var meant = ""
    @Published var correctionError: String?
    @Published var lastTranscript = ""

    // Permissions
    @Published var permissionStates: [Permission: PermissionState] = [:]
    @Published var selectedTab: SettingsTab = .general {
        didSet { Log.echo("settings: tab -> \(selectedTab)") }
    }

    // Updates
    @Published var updateStatus = ""
    @Published var availableUpdate: AvailableUpdate?
    @Published var checkingForUpdate = false
    @Published var launchAtLogin = LaunchAtLogin.state
    @Published var launchAtLoginError: String?

    func setLaunchAtLogin(_ on: Bool) {
        do {
            try LaunchAtLogin.set(on)
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        launchAtLogin = LaunchAtLogin.state
    }

    @Published var updateFrequency = UpdatePreference.frequency {
        didSet { UpdatePreference.frequency = updateFrequency }
    }
    @Published var autoCheckUpdates = UpdatePreference.automatic {
        didSet { UpdatePreference.automatic = autoCheckUpdates }
    }

    var appVersion: String { AppVersion.current }

    func checkForUpdates() {
        guard !checkingForUpdate else { return }
        checkingForUpdate = true
        updateStatus = "Checking…"
        Task {
            let checker = UpdateChecker()
            do {
                let found = try await checker.check()
                UpdatePreference.lastChecked = Date()
                await MainActor.run {
                    availableUpdate = found
                    updateStatus = found.map { "Version \($0.version) is available." }
                        ?? "You're up to date."
                    checkingForUpdate = false
                }
            } catch {
                await MainActor.run {
                    updateStatus = error.localizedDescription
                    checkingForUpdate = false
                }
            }
        }
    }

    // Usage
    @Published var last7: UsageSummary = .empty
    @Published var last30: UsageSummary = .empty
    @Published var allTime: UsageSummary = .empty
    @Published var byProvider: [ProviderUsage] = []
    @Published var trackingSince: Date?

    private let store: CorrectionStore
    private let usage: UsageStore?
    private let permissions = Permissions()
    private var promptedAccessibility = false
    var onHotkeyChange: ((Hotkey) -> Void)?
    var onInstallUpdate: ((AvailableUpdate) -> Void)?
    var onShowTour: (() -> Void)?
    /// Switching to always-open should take effect now, not at the next launch.
    var onMicPolicyChange: ((MicrophonePolicy) -> Void)?

    private var usageObserver: NSObjectProtocol?
    private var keyStatusObserver: NSObjectProtocol?

    deinit {
        if let usageObserver { NotificationCenter.default.removeObserver(usageObserver) }
        if let keyStatusObserver { NotificationCenter.default.removeObserver(keyStatusObserver) }
    }

    public init(store: CorrectionStore, usage: UsageStore?, hotkey: Hotkey) {
        self.store = store
        self.usage = usage
        self.hotkey = hotkey
        self.insertion = InsertionPreference.current
        self.micPolicy = MicrophonePreference.current
        self.requireTextField = FocusGatePreference.isEnabled
        self.listeningTick = ListeningCue.isEnabled
        self.holdDelay = HoldDelayPreference.stored
        self.cleanupEnabled = CleanupPreference.isEnabled
        self.skipShortPhrases = ShortPhrasePreference.isEnabled
        self.skipShortMaxWords = ShortPhrasePreference.maxWords
        self.cleanupModel = CleanupPreference.model
        self.cleanupProvider = CleanupPreference.model.provider
        // Never read the stored key back. A Keychain read can raise a modal
        // prompt, and drawing a settings pane is no place for one. We only track
        // *that* a key exists; the value itself is read once, at request time.
        self.hasStoredKey = Keychain.isPresent(CleanupPreference.model.provider.keychainAccount)
        self.keyStatus = KeyStatusStore.status(for: CleanupPreference.model.provider)
        refresh()

        // Without this an already-open window shows stale zeros forever — it
        // only refreshed when a tab appeared.
        usageObserver = NotificationCenter.default.addObserver(
            forName: .murmurUsageRecorded, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }

        // A key can die mid-dictation while this window is open.
        keyStatusObserver = NotificationCenter.default.addObserver(
            forName: .murmurKeyStatusChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshKeyStatus() }
        }
    }

    func refresh() {
        entries = store.all()

        // Something outside this window — the cleanup nudge — can change the
        // selected provider. Assigning the same value is a no-op in didSet, so
        // this is safe to do on every refresh.
        let chosen = CleanupPreference.model
        if chosen.provider != cleanupProvider { cleanupProvider = chosen.provider }
        if chosen != cleanupModel { cleanupModel = chosen }
        cleanupEnabled = CleanupPreference.isEnabled
        launchAtLogin = LaunchAtLogin.state
        // Re-read every time Settings comes forward: docks and headsets come
        // and go while it's closed.
        microphones = AudioDevices.inputs()

        if let usage {
            let cal = Calendar.current
            last7 = usage.summary(since: cal.date(byAdding: .day, value: -7, to: Date()))
            last30 = usage.summary(since: cal.date(byAdding: .day, value: -30, to: Date()))
            allTime = usage.summary(since: nil)
            byProvider = usage.byProvider(since: nil)
            trackingSince = usage.firstRecordedAt()
        }
        var next: [Permission: PermissionState] = [:]
        for permission in Permission.allCases { next[permission] = permissions.state(of: permission) }
        permissionStates = next
    }

    // Cleanup

    /// Writing to the Keychain can block on a system prompt, so it never happens
    /// inside a SwiftUI update — that combination used to deadlock the app.
    func saveKey() {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Keychain.set(trimmed, for: cleanupProvider.keychainAccount)
        KeyStore.invalidate(cleanupProvider)
        hasStoredKey = true
        keyStatus = .untested
        keyTestMessage = ""
        // Drop it from memory — the field shows "saved" from here on.
        apiKey = ""
        // Check it straight away rather than waiting for the next dictation to
        // fail — a mistyped key should be caught while it's still on screen.
        testKey()
    }

    func testKey() {
        guard !testingKey else { return }
        testingKey = true
        keyTestMessage = "Checking…"
        let provider = cleanupProvider
        Task {
            let result = await CleanupService.testKey(for: provider)
            await MainActor.run {
                testingKey = false
                keyTestMessage = result.message
                keyStatus = KeyStatusStore.status(for: provider)
            }
        }
    }

    func refreshKeyStatus() {
        keyStatus = KeyStatusStore.status(for: cleanupProvider)
    }

    func clearKey() {
        Keychain.set(nil, for: cleanupProvider.keychainAccount)
        KeyStore.invalidate(cleanupProvider)
        hasStoredKey = false
        keyStatus = .untested
        keyTestMessage = ""
        apiKey = ""
    }



    // Corrections

    var canAdd: Bool {
        !heard.trimmingCharacters(in: .whitespaces).isEmpty
            && !meant.trimmingCharacters(in: .whitespaces).isEmpty
    }

    func addCorrection() {
        do {
            try store.learn(heard: heard, meant: meant)
            heard = ""; meant = ""; correctionError = nil
            refresh()
        } catch {
            correctionError = error.localizedDescription
        }
    }

    func removeCorrection(_ entry: Correction) {
        try? store.forget(heard: entry.heard, meant: entry.meant, appBundleID: entry.appBundleID)
        refresh()
    }

    // Permissions

    func actionLabel(for permission: Permission) -> String {
        if permission == .accessibility, !promptedAccessibility { return "Grant" }
        return permissionStates[permission] == .undetermined ? "Grant" : "Open Settings"
    }

    func act(on permission: Permission) {
        guard permissionStates[permission] != .granted else { return }
        // Accessibility always reads as denied until granted, so there's no
        // undetermined state to key off — prompt once, then send them onward.
        if permission == .accessibility, !promptedAccessibility {
            promptedAccessibility = true
            permissions.request(permission) { [weak self] _ in self?.refresh() }
            return
        }
        if permissionStates[permission] == .undetermined {
            permissions.request(permission) { [weak self] _ in
                self?.refresh()
                if self?.permissionStates[permission] != .granted {
                    self?.permissions.openSettings(for: permission)
                }
            }
            return
        }
        permissions.openSettings(for: permission)
    }

    /// Permissions the current configuration actually needs.
    var missingRequired: [Permission] {
        var needed: [Permission] = [.microphone, .inputMonitoring]
        if insertion.requiresAccessibility { needed.append(.accessibility) }
        return needed.filter { permissionStates[$0] != .granted }
    }
}

// MARK: - Window

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        TabView(selection: $model.selectedTab) {
            GeneralTab(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            CleanupTab(model: model)
                .tabItem { Label("AI Cleanup", systemImage: "sparkles") }
                .tag(SettingsTab.cleanup)
            CorrectionsTab(model: model)
                .tabItem { Label("Corrections", systemImage: "character.cursor.ibeam") }
                .tag(SettingsTab.corrections)
            PermissionsTab(model: model)
                .tabItem { Label("Permissions", systemImage: "lock.shield") }
                .tag(SettingsTab.permissions)
            AboutTab(model: model)
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(SettingsTab.about)
        }
        .frame(width: 540, height: 580)
        // The tab picker straddles the top edge of the tab content, and that
        // edge is the bottom of the title bar, so the tabs sat jammed against
        // it. A little space above gives them room.
        .padding(.top, 14)
    }
}

// MARK: - Tabs

private struct GeneralTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("Open Murmur when you log in", isOn: Binding(
                    get: { model.launchAtLogin == .on || model.launchAtLogin == .needsApproval },
                    set: { model.setLaunchAtLogin($0) }
                ))
                .disabled(model.launchAtLogin == .unavailable)
            } header: {
                Text("Startup")
            } footer: {
                Group {
                    switch model.launchAtLogin {
                    case .needsApproval:
                        HStack(spacing: 4) {
                            Text("macOS needs you to allow this.")
                            Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                                .buttonStyle(.link)
                        }
                    case .unavailable:
                        Text("Move Murmur to your Applications folder to open it at login.")
                    case .on, .off:
                        Text(model.launchAtLoginError ?? "Murmur lives in your menu bar, so it's ready the moment you need it.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Dictation key", selection: $model.hotkey) {
                    ForEach(Hotkey.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }

                if model.hotkey.isModifier {
                    Picker("Hold before recording", selection: $model.holdDelay) {
                        ForEach(HoldDelayPreference.choices, id: \.self) { choice in
                            Text(choice == 0 ? "No delay" : "\(Int(choice * 1000)) ms").tag(choice)
                        }
                    }
                }
            } header: {
                Text("Hotkey")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(hint)
                    if model.hotkey.isModifier {
                        Text(model.holdDelay == 0
                             ? "With no delay, any shortcut using this key — ⌘⌥, ⌥⌦ — starts a dictation too."
                             // "Costs no words" is only true while the microphone
                             // is already open; on demand there is nothing
                             // buffered from before it, so don't claim otherwise.
                             : "\(model.hotkey.displayName) on its own starts dictating. Held as part of a shortcut, like ⌘\(model.hotkey.displayName.dropFirst(6)) or \(model.hotkey.displayName.dropFirst(6))⌦, it doesn't. "
                               + (model.micPolicy == .alwaysOpen
                                  ? "The delay costs no words — audio from before it is kept."
                                  : "Begin speaking after the delay: with the microphone opening on demand, there's no recording of the moment before it."))
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Picker("Microphone", selection: $model.microphoneUID) {
                    Text("Automatic (\(model.automaticMicrophoneName))").tag("")
                    if !model.microphones.isEmpty { Divider() }
                    ForEach(model.microphones) { mic in
                        Text(mic.isUsable ? mic.name : "\(mic.name) — not available").tag(mic.uid)
                    }
                    if model.pickedMicrophoneIsMissing {
                        Text("Not connected").tag(model.microphoneUID)
                    }
                }
                Picker("Keep the microphone open", selection: $model.micPolicy) {
                    ForEach(MicrophonePolicy.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.radioGroup)

                Toggle("Tick when it starts listening", isOn: $model.listeningTick)
            } header: {
                Text("Microphone")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.pickedMicrophoneIsMissing
                         ? "The microphone you picked isn't connected, so Murmur is using the automatic choice until it's back."
                         : "Automatic uses your Mac's sound input, and falls back to the built-in microphone if that one won't work — a dock's empty audio jack, say.")
                    Text(model.micPolicy.detail)
                    Text("The tick comes the moment Murmur can hear you. AirPods and other Bluetooth headsets take about a second to switch on their microphone, and anything said before the tick isn't recorded.")
                }
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Picker("When finished", selection: $model.insertion) {
                    ForEach(InsertionMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.radioGroup)

                if model.insertion == .typeIntoApp {
                    Toggle("Only start when a text field is focused", isOn: $model.requireTextField)
                }
            } header: {
                Text("Text output")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.insertion.detail)
                    if model.insertion == .typeIntoApp {
                        Text(model.requireTextField
                             ? "Murmur won't start listening when there's nothing to type into, so the dictation is never made. Leave this off and it records anyway, then puts the text on your clipboard if it turns out there was nowhere to put it."
                             : "If there's nowhere to type when you finish, Murmur copies the text so you can click where it goes and press ⌘V. It's also kept under Type Again in the menu bar.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    private var hint: String {
        let base = "Hold \(model.hotkey.displayName) and speak. Double-tap to keep recording; Esc cancels."
        guard model.hotkey.isFunctionRow else { return base }
        return base + " Requires “Use F1, F2, etc. as standard function keys” in Keyboard settings."
    }
}

private struct CleanupTab: View {
    @ObservedObject var model: SettingsModel
    @State private var editingKey = false
    @FocusState private var keyFocused: Bool

    var body: some View {
        Form {
            Section {
                Toggle("Clean up transcripts with AI", isOn: $model.cleanupEnabled)
            } footer: {
                Text("Removes “um”, resolves “3, sorry 4” → “4”, fixes homophones from context, and adds punctuation. Runs after your saved corrections.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if model.cleanupEnabled {
                Section {
                    Toggle("Skip AI cleanup for short phrases", isOn: $model.skipShortPhrases)
                    if model.skipShortPhrases {
                        Picker("Short means", selection: $model.skipShortMaxWords) {
                            ForEach(ShortPhrasePreference.choices, id: \.self) { n in
                                Text("\(n) words or fewer").tag(n)
                            }
                        }
                    }
                } footer: {
                    Text(model.skipShortPhrases
                         ? "A phrase this short has little in it for a model to fix, so it goes straight through — no wait, no cost. Anything longer is still cleaned up."
                         : "Every dictation is sent to the AI, however short.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if model.cleanupEnabled {
                Section {
                    Picker("Provider", selection: $model.cleanupProvider) {
                        ForEach(CleanupProvider.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("Model", selection: $model.cleanupModel) {
                        // Cheapest first, so cost rises as you scroll down.
                        ForEach(model.cleanupProvider.models) { spec in
                            Text("\(spec.displayName)  ·  \(spec.monthlyEstimate)").tag(spec)
                        }
                    }
                } footer: {
                    Text(model.cleanupModel.blurb).font(.caption).foregroundStyle(.secondary)
                }

                Section {
                    LabeledContent("API key") {
                        if model.hasStoredKey && !editingKey {
                            HStack(spacing: 8) {
                                switch model.keyStatus {
                                case .valid:
                                    Label("Working", systemImage: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                case .rejected:
                                    Label("Rejected", systemImage: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.red)
                                case .untested:
                                    Label("Saved", systemImage: "checkmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(model.testingKey ? "Checking…" : "Test") { model.testKey() }
                                    .disabled(model.testingKey)
                                Button("Replace") { editingKey = true; keyFocused = true }
                                Button("Remove") { model.clearKey() }
                            }
                        } else {
                            HStack(spacing: 6) {
                                // Plain field, not SecureField: it has to accept
                                // ⌘V, and nobody types one of these by hand.
                                // Empty title, hint as the prompt. Inside a Form a
                                // field's title is drawn as a separate label, which
                                // left a tiny empty box with "sk-ant-…" printed
                                // beside it instead of inside.
                                TextField("", text: $model.apiKey,
                                          prompt: Text("Paste your key — \(model.cleanupProvider.keyPrefixHint)"))
                                    .labelsHidden()
                                    .multilineTextAlignment(.leading)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(minWidth: 220)
                                    .focused($keyFocused)
                                    .onSubmit(commit)
                                Button("Save", action: commit)
                                    .disabled(model.apiKey.isEmpty)
                            }
                        }
                    }

                    // Straight to the selected provider's key page. Prominent
                    // until a key is saved, then a quiet way to get a new one.
                    LabeledContent("") {
                        if model.hasStoredKey {
                            Button("\(model.cleanupProvider.getKeyTitle) ↗") {
                                NSWorkspace.shared.open(model.cleanupProvider.keyURL)
                            }
                        } else {
                            Button("\(model.cleanupProvider.getKeyTitle) ↗") {
                                NSWorkspace.shared.open(model.cleanupProvider.keyURL)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                } footer: {
                    if case .rejected(let when, let reason) = model.keyStatus {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(model.cleanupProvider.displayName) rejected this key on \(when.formatted(date: .abbreviated, time: .shortened)).")
                                .foregroundStyle(.red)
                            Text(reason).foregroundStyle(.secondary)
                            Text("Dictation still works — it just skips cleanup. Use the button above to get a new key.")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    } else if model.hasStoredKey {
                        Text(model.keyTestMessage.isEmpty
                             ? "Held in your Keychain. Keys are kept per provider, so switching back doesn't lose one."
                             : model.keyTestMessage)
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        // No key yet: the whole route, numbered, with the page
                        // one click away. This is the screen people had to be
                        // walked through in person.
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Without a key, dictation still works — it just skips the cleanup pass. Getting one takes about a minute:")
                            ForEach(Array(model.cleanupProvider.keySteps.enumerated()), id: \.offset) { index, step in
                                HStack(alignment: .top, spacing: 8) {
                                    Text("\(index + 1).").monospacedDigit().frame(width: 16, alignment: .trailing)
                                    Text((try? AttributedString(markdown: step)) ?? AttributedString(step))
                                }
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section {
                    HStack(spacing: 10) {
                        UsageCard(title: "Last 7 days", summary: model.last7)
                        UsageCard(title: "Last 30 days", summary: model.last30)
                        UsageCard(title: "All time", summary: model.allTime, highlighted: true)
                    }
                    .padding(.vertical, 2)
                } header: {
                    HStack {
                        Text("What you've spent")
                        Spacer()
                        Button("Refresh") { model.refresh() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                    if model.byProvider.count > 1 {
                        // Each vendor bills separately, so a combined total
                        // can't be reconciled against either invoice.
                        Divider().padding(.vertical, 2)
                        ForEach(model.byProvider) { entry in
                            LabeledContent(Format.providerName(entry.provider)) {
                                Text(Format.money(entry.summary.costUSD))
                                    .monospacedDigit()
                            }
                            .font(.callout)
                        }
                    }
                } footer: {
                    Text(model.allTime.dictations == 0
                         ? "Nothing yet — figures appear after your first cleaned transcript."
                         : "Counts come from each API's own usage figures. Every request stores the prices in force at the time, so past costs never change when pricing does.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refresh() }
    }

    private func commit() {
        keyFocused = false
        editingKey = false
        DispatchQueue.main.async { model.saveKey() }
    }
}

private struct CorrectionsTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    TextField("Heard", text: $model.heard)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("Should be", text: $model.meant)
                    Button("Add") { model.addCorrection() }
                        .disabled(!model.canAdd)
                }
                .textFieldStyle(.roundedBorder)

                if let error = model.correctionError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Teach a correction")
            } footer: {
                Text("Applied to every transcript before the text is inserted. Corrections are only ever added here — nothing is inferred from your edits.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if !model.lastTranscript.isEmpty {
                Section("Last dictation") {
                    Text(model.lastTranscript)
                        .textSelection(.enabled)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Saved") {
                if model.entries.isEmpty {
                    Text("Nothing taught yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.entries.enumerated()), id: \.offset) { _, entry in
                        HStack(spacing: 8) {
                            Text(entry.heard).font(.body.monospaced())
                            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                            Text(entry.meant).font(.body.monospaced().weight(.medium))
                            Spacer()
                            Button {
                                model.removeCorrection(entry)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct AboutTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: model.appVersion)
                LabeledContent("Requires", value: "macOS 26 or later")
                LabeledContent("Tips") {
                    Button("Show the Four Things Again") { model.onShowTour?() }
                }
            }

            Section {
                Toggle("Check for updates automatically", isOn: $model.autoCheckUpdates)
                if model.autoCheckUpdates {
                    Picker("Frequency", selection: $model.updateFrequency) {
                        ForEach(UpdateFrequency.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                }

                HStack {
                    Button(model.checkingForUpdate ? "Checking…" : "Check now") {
                        model.checkForUpdates()
                    }
                    .disabled(model.checkingForUpdate)

                    if let update = model.availableUpdate {
                        Button("Update to \(update.version.description) and Restart") {
                            model.onInstallUpdate?(update)
                        }
                        .buttonStyle(.borderedProminent)
                        Link("Release notes", destination: update.pageURL)
                    }
                }

                if !model.updateStatus.isEmpty {
                    Text(model.updateStatus).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Updates")
            } footer: {
                Text("Checks GitHub for a newer release daily or weekly, as chosen above. Murmur installs an update only when you ask, and only after checking it was signed by the same developer and notarised by Apple — the same bar macOS applies to running the app at all.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Link("Source and issues", destination: URL(string: "https://github.com/\(UpdateChecker.repository)")!)
                Link("Release notes", destination: URL(string: "https://github.com/\(UpdateChecker.repository)/blob/main/CHANGELOG.md")!)
            }
        }
        .formStyle(.grouped)
    }
}

enum Format {
    static func providerName(_ raw: String) -> String {
        CleanupProvider(rawValue: raw)?.displayName ?? raw
    }

    static func count(_ value: Int) -> String {
        value.formatted(.number.grouping(.automatic))
    }

    /// Token counts run to six figures; "412k" reads at a glance where
    /// "412,338" just becomes noise on a small card.
    static func compact(_ value: Int) -> String {
        switch value {
        case ..<1_000: "\(value)"
        case ..<1_000_000: String(format: "%.1fk", Double(value) / 1_000)
        default: String(format: "%.1fM", Double(value) / 1_000_000)
        }
    }

    static func money(_ value: Double) -> String { Money.format(value) }
}

/// One period's spend. The cost is the headline because it's the number people
/// actually want; tokens are the supporting detail, not the other way round.
private struct UsageCard: View {
    let title: String
    let summary: UsageSummary
    var highlighted: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(Format.money(summary.costUSD))
                .font(.system(size: 21, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(highlighted ? Color.accentColor : Color.primary)

            VStack(alignment: .leading, spacing: 2) {
                detail("\(Format.count(summary.dictations)) dictations")
                detail("\(Format.compact(summary.sentTokens)) sent · \(Format.compact(summary.receivedTokens)) back")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(highlighted ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.09))
        )
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
}

private struct PermissionsTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                ForEach(Permission.allCases, id: \.self) { permission in
                    LabeledContent {
                        HStack(spacing: 8) {
                            let state = model.permissionStates[permission] ?? .undetermined
                            if state == .granted {
                                Label("Granted", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .labelStyle(.titleAndIcon)
                            } else {
                                Button(model.actionLabel(for: permission)) { model.act(on: permission) }
                            }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(permission.title)
                            Text(permission.rationale)
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } header: {
                Text("Required access")
            } footer: {
                Text(model.missingRequired.isEmpty
                     ? "Everything Murmur needs is granted. Hold your dictation key and speak."
                     : "Still needed: \(model.missingRequired.map(\.title).joined(separator: ", ")). Click Grant on each — macOS opens System Settings, you flip the switch, then come back and click Check again.")
                    .font(.caption)
                    .foregroundStyle(model.missingRequired.isEmpty ? Color.secondary : Color.orange)
            }

            Section {
                Button("Check again") { model.refresh() }
            } footer: {
                Text("macOS grants these in System Settings. Come back and check again after toggling one.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Controller

@MainActor
public final class SettingsWindowController {
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    private let store: CorrectionStore
    private let usage: UsageStore?
    private let initialHotkey: Hotkey
    private let onHotkeyChange: (Hotkey) -> Void

    /// Applied immediately, so turning the microphone back on doesn't wait for a
    /// relaunch — and turning it off releases it at once.
    public var onMicPolicyChange: ((MicrophonePolicy) -> Void)?
    public var onInstallUpdate: ((AvailableUpdate) -> Void)?
    public var onShowTour: (() -> Void)?
    public var onMicrophoneChange: (() -> Void)?

    /// Built on first `show()`, never at launch. `SettingsModel.init` reads the
    /// API key from the Keychain, and a Keychain read can raise a modal prompt —
    /// during `applicationDidFinishLaunching` that blocks the main thread and the
    /// app never finishes launching.
    private var _model: SettingsModel?
    private var model: SettingsModel {
        if let _model { return _model }
        let created = SettingsModel(store: store, usage: usage, hotkey: initialHotkey)
        created.onHotkeyChange = onHotkeyChange
        created.onMicPolicyChange = { [weak self] policy in self?.onMicPolicyChange?(policy) }
        created.onInstallUpdate = { [weak self] update in self?.onInstallUpdate?(update) }
        created.onShowTour = { [weak self] in self?.onShowTour?() }
        created.onMicrophoneChange = { [weak self] in self?.onMicrophoneChange?() }
        _model = created
        return created
    }

    public init(
        store: CorrectionStore,
        usage: UsageStore?,
        hotkey: Hotkey,
        onHotkeyChange: @escaping (Hotkey) -> Void
    ) {
        self.store = store
        self.usage = usage
        self.initialHotkey = hotkey
        self.onHotkeyChange = onHotkeyChange
    }

    public func show(lastTranscript: String = "", tab: SettingsTab? = nil) {
        let model = self.model
        model.lastTranscript = lastTranscript
        if let tab {
            model.selectedTab = tab
            Log.echo("settings: opening on \(tab) tab")
        }
        model.refresh()

        // A menu-bar-only app can't take focus, so become a regular app while a
        // window is up and drop back when it closes.
        NSApp.setActivationPolicy(.regular)

        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
        window.title = "Murmur Settings"
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        // The menu bar is reachable from a full-screen app, so the window it
        // opens has to follow you there rather than surfacing in another Space.
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        self.window = window

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Persist a key that was pasted but never committed.
                self?._model?.saveKey()
                _ = NSApp.setActivationPolicy(.accessory)
            }
        }

        // Coming back from System Settings should reflect what was just granted.
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?._model?.refresh() }
        }

        NSApp.activate()
        window.makeKeyAndOrderFront(nil)

        // Re-apply after first layout: TabView honours the binding on change,
        // but not always on the initial render.
        if let tab {
            DispatchQueue.main.async { model.selectedTab = tab }
        }
    }

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }
}

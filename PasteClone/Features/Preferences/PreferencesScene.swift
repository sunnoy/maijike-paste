import AppKit
import KeyboardShortcuts
import SwiftUI
import UniformTypeIdentifiers

/// Pure-local Settings tree (8 tabs).
struct PreferencesScene: View {
    @ObservedObject var excludes: ExcludeRuleStore
    @ObservedObject var privacy: PrivacySettings
    @ObservedObject var watcher: ClipboardWatcher
    var environment: AppEnvironment

    var body: some View {
        TabView {
            GeneralPane()
                .tabItem { Label("General", systemImage: "gear") }
            PasteItemsPane()
                .tabItem { Label("Paste Items", systemImage: "doc.on.clipboard") }
            KeyboardPane()
                .tabItem { Label("Keyboard", systemImage: "command") }
            HistoryPane(environment: environment)
                .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
            PrivacyPane(excludes: excludes, privacy: privacy)
                .tabItem { Label("Privacy", systemImage: "lock") }
            PinboardsPane(environment: environment)
                .tabItem { Label("Pinboards", systemImage: "pin") }
            SiriShortcutsPane()
                .tabItem { Label("Siri & Shortcuts", systemImage: "mic") }
            AboutPane()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 620, height: 480)
    }
}

// MARK: - General

private struct GeneralPane: View {
    @AppStorage("launchAtLogin") private var launchAtLogin: Bool = false
    @AppStorage("runInBackground") private var runInBackground: Bool = true
    @AppStorage("showMenuBarIcon") private var showMenuBar: Bool = true
    @AppStorage("soundEffects") private var soundEffects: Bool = false
    @AppStorage("compactMode") private var compactMode: Bool = false
    @State private var loginItemStatus: LoginItem.Status = LoginItem.status
    @State private var loginItemError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        applyLaunchAtLogin(newValue)
                    }

                if let message = loginItemError ?? loginItemStatus.userMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if loginItemStatus == .requiresApproval {
                                Button("Open Login Items Settings") {
                                    LoginItem.openLoginItemsSettings()
                                }
                                .buttonStyle(.link)
                            }
                        }
                    }
                }

                Toggle("Run in background", isOn: $runInBackground)
                Toggle("Show in Menu Bar", isOn: $showMenuBar)
                Toggle("Sound effects", isOn: $soundEffects)
                Toggle("Compact Mode", isOn: $compactMode)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { refreshLoginItemStatus() }
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        do {
            try LoginItem.setEnabled(enabled)
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
            // 注册失败时回滚开关，避免“看起来开了其实没开”
            launchAtLogin = LoginItem.isEnabled
        }
        refreshLoginItemStatus()
    }

    private func refreshLoginItemStatus() {
        loginItemStatus = LoginItem.status
    }
}

// MARK: - Paste Items

private struct PasteItemsPane: View {
    @AppStorage("pasteDestination") private var destination: String = "active-app"
    @AppStorage("alwaysPlainText") private var alwaysPlainText: Bool = false

    var body: some View {
        Form {
            Section("Paste Items") {
                Picker("Destination", selection: $destination) {
                    Text("To active app").tag("active-app")
                    Text("To clipboard").tag("clipboard")
                }
                .pickerStyle(.inline)

                Text(destination == "active-app"
                     ? "Paste selected items directly to the application you are currently using."
                     : "Copy selected items to the system clipboard to paste manually later.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Always paste as Plain Text", isOn: $alwaysPlainText)

                if destination == "active-app" && !AXTrust.isTrusted {
                    HStack {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        Text("Enable accessibility access")
                        Spacer()
                        Button("Open Settings") {
                            AXTrust.openSystemSettings()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

// MARK: - Keyboard

private struct KeyboardPane: View {
    @State private var showResetConfirm = false

    var body: some View {
        Form {
            Section("Shortcuts") {
                KeyboardShortcuts.Recorder("Activate Paste", name: .showHUD)
                KeyboardShortcuts.Recorder("Activate Paste Stack", name: .pasteStack)
                KeyboardShortcuts.Recorder("Plain Text mode", name: .pastePlain)
                KeyboardShortcuts.Recorder("Show next Pinboard", name: .nextPinboard)
                KeyboardShortcuts.Recorder("Show previous Pinboard", name: .previousPinboard)

                HStack {
                    Spacer()
                    Button("Reset shortcuts to default") {
                        showResetConfirm = true
                    }
                    .confirmationDialog(
                        "Are you sure you want to reset all shortcuts to their default values?",
                        isPresented: $showResetConfirm
                    ) {
                        Button("Reset", role: .destructive) {
                            KeyboardShortcuts.reset(.showHUD, .pasteStack, .pastePlain, .nextPinboard, .previousPinboard)
                        }
                    }
                }
            }
            Section {
                Text("⌘1~9 paste the Nth visible item. ⇧⌘1~9 paste as plain text.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

// MARK: - History

private struct HistoryPane: View {
    var environment: AppEnvironment
    @AppStorage("historyRetentionDays") private var retentionDays: Int = 30
    @AppStorage("historyForever") private var forever: Bool = false
    @State private var ioMessage: String?
    @State private var showResetConfirm = false

    var body: some View {
        Form {
            Section("Keep History") {
                Toggle("Forever", isOn: $forever)
                if !forever {
                    Picker("Retain for", selection: $retentionDays) {
                        Text("7 days").tag(7)
                        Text("14 days").tag(14)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("1 year").tag(365)
                    }
                    .pickerStyle(.menu)
                }
            }

            Section("Backup") {
                HStack {
                    Button("Export Backup…") { exportBackup() }
                    Button("Import Backup…") { importBackup() }
                    Spacer()
                }
                if let ioMessage {
                    Text(ioMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Data") {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Reset Local Data")
                        Text("Delete all local clipboard history, pinboards, search index, and cached files, then restore default pinboards.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset Local Data…", role: .destructive) {
                        showResetConfirm = true
                    }
                    .confirmationDialog(
                        "Reset all local clipboard history and pinboards?",
                        isPresented: $showResetConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Reset Local Data", role: .destructive) {
                            resetLocalData()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This permanently deletes all local items, custom pinboards, and cached blobs. This action cannot be undone.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func exportBackup() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "PasteClone-Backup-\(Date().formatted(.iso8601.year().month().day())).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try ImportExport.export(from: environment.store)
            try data.write(to: url)
            ioMessage = "Exported \(data.count) bytes"
        } catch {
            ioMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    private func importBackup() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let importedCount = try ImportExport.import(data, into: environment.store)
            environment.hudViewModel.reloadPinboards()
            environment.hudViewModel.reload()
            ioMessage = "Imported \(importedCount) items successfully"
        } catch {
            ioMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    private func resetLocalData() {
        do {
            try environment.resetAllLocalData()
            ioMessage = "Local data reset to defaults"
        } catch {
            ioMessage = "Reset failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Privacy

private struct PrivacyPane: View {
    @ObservedObject var excludes: ExcludeRuleStore
    @ObservedObject var privacy: PrivacySettings
    @State private var bundleID = ""

    var body: some View {
        Form {
            Section {
                Toggle("Ignore confidential content", isOn: $privacy.ignoreConfidential)
                Text("Do not save passwords and sensitive data when detected.")
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("Ignore transient content", isOn: $privacy.ignoreTransient)
                Text("Do not save temporary data generated by other apps.")
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("Generate link previews", isOn: $privacy.generateLinkPreviews)
                Text("Download web content for previews; may activate one-time or analytics-sensitive links.")
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("Show during screen sharing", isOn: $privacy.showDuringScreenSharing)
                Text("Allow PasteClone to appear to others when you share your screen.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Ignore Applications") {
                Text("Do not save content copied from the applications below.")
                    .font(.caption).foregroundStyle(.secondary)

                HStack {
                    TextField("Bundle ID", text: $bundleID)
                    Button("Add") {
                        excludes.add(bundleID.trimmingCharacters(in: .whitespacesAndNewlines))
                        bundleID = ""
                    }
                    .disabled(bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if excludes.bundleIDs.isEmpty {
                    Text("No items").font(.caption).foregroundStyle(.tertiary)
                }
                ForEach(Array(excludes.bundleIDs).sorted(), id: \.self) { id in
                    HStack {
                        Text(id)
                        Spacer()
                        Button(role: .destructive) { excludes.remove(id) } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

// MARK: - Pinboards

private struct PinboardsPane: View {
    var environment: AppEnvironment
    @State private var name = ""
    @State private var isNewPrivate = false
    @State private var pinboards: [Pinboard] = []
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("Pinboard name", text: $name)
                    Toggle("Private", isOn: $isNewPrivate)
                        .toggleStyle(.checkbox)
                    Button("Add") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        do {
                            _ = try environment.store.createPinboard(
                                name: trimmed,
                                symbolName: "pin",
                                colorToken: nil,
                                isPrivate: isNewPrivate
                            )
                            environment.hudViewModel.reloadPinboards()
                            refreshPinboards()
                            name = ""
                            isNewPrivate = false
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Section("Pinboards") {
                ForEach(pinboards) { board in
                    HStack(spacing: 10) {
                        Image(systemName: board.symbolName)
                        Text(board.name)
                        if board.isPrivate {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle(
                            "Private",
                            isOn: Binding(
                                get: { board.isPrivate },
                                set: { newValue in
                                    try? environment.store.setPinboardPrivate(id: board.id, isPrivate: newValue)
                                    environment.hudViewModel.reloadPinboards()
                                    environment.hudViewModel.reload()
                                    refreshPinboards()
                                }
                            )
                        )
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .help("Blur card previews for items in this pinboard")
                        Button(role: .destructive) {
                            try? environment.store.deletePinboard(id: board.id)
                            environment.hudViewModel.reloadPinboards()
                            environment.hudViewModel.reload()
                            refreshPinboards()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            refreshPinboards()
        }
        .onChange(of: environment.hudViewModel.pinboards) { _, newValue in
            pinboards = newValue
        }
    }

    private func refreshPinboards() {
        pinboards = environment.store.fetchPinboards()
    }
}

// MARK: - Siri & Shortcuts

private struct SiriShortcutsPane: View {
    var body: some View {
        Form {
            Section("App Intents") {
                Text("PasteClone exposes the following actions to Siri, the Shortcuts app, and Spotlight:")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Create Clipboard Item", value: "Save text to history")
                LabeledContent("Create Pinboard", value: "Create a new pinboard")
                LabeledContent("Get Item at Index", value: "Read a clipboard entry by position")
                LabeledContent("Get Latest Item", value: "Read the most recent clipboard entry")
            }
            Section {
                Button("Open Shortcuts app") {
                    if let url = URL(string: "shortcuts://") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Text("In Shortcuts, search for 'PasteClone' to add these actions to your workflows.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

// MARK: - About

private struct AboutPane: View {
    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "Version \(version) (\(build))"
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.on.clipboard.fill")
                .font(.system(size: 56))
                .foregroundStyle(Color.accentColor)
            Text("PasteClone")
                .font(.title2.weight(.semibold))
            Text("Research-only Paste.app reimplementation")
                .foregroundStyle(.secondary)
            Text(versionText)
                .font(.caption)
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

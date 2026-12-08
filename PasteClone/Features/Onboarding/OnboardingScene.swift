import KeyboardShortcuts
import ServiceManagement
import SwiftData
import SwiftUI

/// Full 8-step macOS onboarding mirroring Paste 6.5.2's `onboarding.macos.*` +
/// `onboarding.content.welcome-aboard.*` flow.
struct OnboardingScene: View {
    @Environment(\.dismiss) private var dismiss
    @State private var step: OnboardingStep = .introduction

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 36)
                .padding(.vertical, 24)

            Divider()
            HStack(spacing: 10) {
                stepIndicator
                Spacer()
                if step.canGoBack {
                    Button("Back") { stepBack() }
                }
                if step.hasSecondaryAction {
                    Button(step.secondaryActionTitle) { secondaryAction() }
                }
                Button(action: stepForward) {
                    Text(step.primaryActionTitle).frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 600, height: 460)
    }

    private var stepIndicator: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingStep.allCases, id: \.self) { s in
                Circle()
                    .fill(s == step ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 6, height: 6)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .introduction:
            IntroductionStep()
        case .clipboardHistory:
            ClipboardHistoryStep()
        case .iCloudSync:
            ICloudSyncStep()
        case .activationShortcut:
            ActivationShortcutStep()
        case .runInBackground:
            RunInBackgroundStep()
        case .pasteboardAccess:
            PasteboardAccessStep()
        case .accessibility:
            AccessibilityStep()
        case .welcomeAboard:
            WelcomeAboardStep()
        }
    }

    private func stepForward() {
        if let next = step.next {
            step = next
        } else {
            OnboardingState.markComplete()
            dismiss()
            NSApp.keyWindow?.close()
        }
    }

    private func stepBack() {
        if let prev = step.previous { step = prev }
    }

    private func secondaryAction() {
        switch step {
        case .pasteboardAccess, .accessibility:
            AXTrust.openSystemSettings()
        default:
            stepForward()
        }
    }
}

// MARK: - Steps

enum OnboardingStep: CaseIterable {
    case introduction
    case clipboardHistory
    case iCloudSync
    case activationShortcut
    case runInBackground
    case pasteboardAccess
    case accessibility
    case welcomeAboard

    var next: OnboardingStep? {
        let all = Self.allCases
        guard let i = all.firstIndex(of: self), i + 1 < all.count else { return nil }
        return all[i + 1]
    }

    var previous: OnboardingStep? {
        let all = Self.allCases
        guard let i = all.firstIndex(of: self), i > 0 else { return nil }
        return all[i - 1]
    }

    var canGoBack: Bool { previous != nil }

    var primaryActionTitle: String {
        switch self {
        case .welcomeAboard: return "Finish"
        case .introduction: return "Get Started"
        default: return "Continue"
        }
    }

    var hasSecondaryAction: Bool {
        switch self {
        case .pasteboardAccess, .accessibility: return true
        default: return false
        }
    }

    var secondaryActionTitle: String {
        switch self {
        case .pasteboardAccess: return "Open System Settings"
        case .accessibility: return "Open System Settings"
        default: return ""
        }
    }
}

// MARK: - Individual step content

private struct IntroductionStep: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.on.clipboard.fill")
                .font(.system(size: 72))
                .foregroundStyle(Color.accentColor)
            Text("A Better Way to Copy and Paste")
                .font(.largeTitle.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("PasteClone is a time machine for your Clipboard that lets you instantly find anything you've ever copied.")
                .font(.body)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
        }
    }
}

private struct ClipboardHistoryStep: View {
    @AppStorage("historyForever") private var forever: Bool = false
    @AppStorage("historyRetentionDays") private var days: Int = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Clipboard history")
                .font(.title.weight(.semibold))
            Text("How long to retain copied content. Unlimited history may increase your disk space usage.")
                .foregroundStyle(.secondary)

            Form {
                Toggle("Keep forever", isOn: $forever)
                if !forever {
                    Picker("Retain for", selection: $days) {
                        Text("7 days").tag(7)
                        Text("14 days").tag(14)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("1 year").tag(365)
                    }
                }
            }
            .formStyle(.grouped)
        }
    }
}

private struct ICloudSyncStep: View {
    @AppStorage("syncEnabled") private var syncEnabled: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("iCloud sync")
                .font(.title.weight(.semibold))
            Text("Securely sync your data across all devices.")
                .foregroundStyle(.secondary)
            Form {
                Toggle("Enable iCloud sync", isOn: $syncEnabled)
            }
            .formStyle(.grouped)
        }
    }
}

private struct ActivationShortcutStep: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Activation shortcut")
                .font(.title.weight(.semibold))
            Text("Instantly access PasteClone in any app.")
                .foregroundStyle(.secondary)
            Form {
                KeyboardShortcuts.Recorder("Activate Paste", name: .showHUD)
                KeyboardShortcuts.Recorder("Activate Paste Stack", name: .pasteStack)
            }
            .formStyle(.grouped)
            Text("⌃⌘Z and ⇧⌘C are the Paste defaults.")
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
    }
}

private struct RunInBackgroundStep: View {
    @AppStorage("launchAtLogin") private var launchAtLogin: Bool = false
    @State private var loginItemMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Run in background")
                .font(.title.weight(.semibold))
            Text("Open at login and always keep running.")
                .foregroundStyle(.secondary)
            Form {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        do {
                            try LoginItem.setEnabled(newValue)
                            loginItemMessage = LoginItem.status.userMessage
                        } catch {
                            loginItemMessage = error.localizedDescription
                            launchAtLogin = LoginItem.isEnabled
                        }
                    }
            }
            .formStyle(.grouped)

            if let loginItemMessage {
                Text(loginItemMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Text("Tip: put PasteClone in /Applications. Apps run from Xcode’s build folder often fail Login Item registration.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
}

private struct PasteboardAccessStep: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.open")
                .font(.system(size: 60))
                .foregroundStyle(.green)
            Text("Allow Pasteboard Access")
                .font(.title.weight(.semibold))
            Text("PasteClone needs access to your clipboard to save what you copy and keep everything in sync automatically.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
        }
    }
}

private struct AccessibilityStep: View {
    @State private var granted = AXTrust.isTrusted

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: granted ? "checkmark.shield.fill" : "hand.raised.fill")
                .font(.system(size: 60))
                .foregroundStyle(granted ? .green : .orange)
            Text(granted ? "Accessibility Access granted" : "Paste to Any App")
                .font(.title.weight(.semibold))
            Text("To have the best experience and paste directly to other applications, allow PasteClone to access the accessibility features of your Mac.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
        }
        .task {
            // Re-check periodically while this step is on screen.
            while !Task.isCancelled {
                granted = AXTrust.isTrusted
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

private struct WelcomeAboardStep: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green)
            Text("Welcome Aboard")
                .font(.title.weight(.semibold))
            Text("We've pinned a few links to help you get the most out of PasteClone.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                Label("Getting Started", systemImage: "book")
                Label("Help and Support", systemImage: "questionmark.circle")
                Label("Stay Tuned", systemImage: "megaphone")
            }
            .padding(.top, 4)
        }
        .onAppear { Self.seedWelcomeLinksIfNeeded() }
    }

    /// One-time seed: drop three help links into the seeded `常用 / useful_links` pinboard
    /// the first time the user reaches this step.
    static func seedWelcomeLinksIfNeeded() {
        let key = "onboarding.seededWelcomeLinks"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let ctx = ModelContext(SharedModelContainer.shared)
        let boards = (try? ctx.fetch(FetchDescriptor<Pinboard>())) ?? []
        let target = boards.first { $0.name == "常用" } ?? boards.first
        for (title, url) in [
            ("Getting Started", "https://pasteapp.io/help/getting-started"),
            ("Help and Support", "https://pasteapp.io/help"),
            ("Stay Tuned", "https://x.com/pasteapp"),
        ] {
            let item = ClipboardItem(
                kinds: [.link, .text],
                preview: title,
                plainText: url,
                webURLString: url,
                contentHash: "seed-\(url)",
                pinboard: target
            )
            ctx.insert(item)
        }
        try? ctx.save()
        UserDefaults.standard.set(true, forKey: key)
    }
}

// MARK: - State

enum OnboardingState {
    private static let key = "onboarding.completedVersion"

    /// Compare only major.minor so patch bumps (bug fixes) do not re-trigger the 8-step wizard.
    static func shouldRun() -> Bool {
        guard let completed = UserDefaults.standard.string(forKey: key), !completed.isEmpty else {
            return true
        }
        return majorMinor(of: completed) != currentMajorMinor
    }

    static func markComplete() {
        UserDefaults.standard.set(currentMajorMinor, forKey: key)
    }

    private static var currentMajorMinor: String {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
        return majorMinor(of: raw)
    }

    private static func majorMinor(of version: String) -> String {
        let parts = version.split(separator: ".").prefix(2)
        if parts.isEmpty { return "0.0" }
        if parts.count == 1 { return "\(parts[0]).0" }
        return "\(parts[0]).\(parts[1])"
    }
}

/// 启动时跟 lastLaunchedVersion 的 major/minor/patch 对比，决定是否弹 What's New
enum WhatsNewState {
    private static let majorKey = "lastLaunchedVersion.major"
    private static let minorKey = "lastLaunchedVersion.minor"
    private static let patchKey = "lastLaunchedVersion.patch"

    /// 返回 true 仅当当前版本的 minor 或 major 比上次启动的更高。
    /// patch 升级（bug fix）默认不弹，避免每次小修都打扰。
    static func shouldShow() -> Bool {
        let current = parse(currentVersion)
        let last = (
            UserDefaults.standard.object(forKey: majorKey) as? Int ?? 0,
            UserDefaults.standard.object(forKey: minorKey) as? Int ?? 0,
            UserDefaults.standard.object(forKey: patchKey) as? Int ?? 0
        )
        // 第一次启动（last 全 0 且 onboarding 未完成）不弹 —— 让 onboarding 处理
        if last == (0, 0, 0) && OnboardingState.shouldRun() { return false }
        return current.major > last.0 || (current.major == last.0 && current.minor > last.1)
    }

    static func markShown() {
        let v = parse(currentVersion)
        let d = UserDefaults.standard
        d.set(v.major, forKey: majorKey)
        d.set(v.minor, forKey: minorKey)
        d.set(v.patch, forKey: patchKey)
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    private static func parse(_ v: String) -> (major: Int, minor: Int, patch: Int) {
        let parts = v.split(separator: ".").compactMap { Int($0) }
        return (parts.count > 0 ? parts[0] : 0,
                parts.count > 1 ? parts[1] : 0,
                parts.count > 2 ? parts[2] : 0)
    }
}

/// Shown when `lastLaunchedVersion` differs from the current bundle version.
struct WhatsNewScene: View {
    @Environment(\.dismiss) private var dismiss
    let version: String

    var body: some View {
        VStack(spacing: 14) {
            Text("What's New").font(.title.weight(.semibold))
            Text("Version \(version)").foregroundStyle(.secondary)
            ScrollView {
                Text(Self.notes)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .frame(width: 480, height: 360)
    }

    private static let notes = """
• Paste Stack with ⇧⌘C
• Pause / Pause for X
• org.nspasteboard.com protocol support
• OCR text inside images (Vision)
• Per-app dominant color tinting calibrated from real Paste data
• Live store-change driven HUD refresh
• Full per-item context menu (Pin / Edit / Rename / Duplicate / Share / Reveal)
• Restructured Settings with Paste-parity panels
• Dual-container iCloud schema via CKSyncEngine
• Real shared pinboards via CKShare
• FTS5 search with vocabulary-based spell suggestions
• 8-step macOS onboarding
"""
}

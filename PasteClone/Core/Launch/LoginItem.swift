import AppKit
import Foundation
import ServiceManagement

/// 用 `SMAppService.mainApp` 注册主应用开机启动（无独立 Helper）。
///
/// 常见失败原因：
/// 1. App 未签名 / 从 Xcode DerivedData 直接跑 → `register()` 抛错或 status=.notFound
/// 2. macOS 13+ 需要用户在「系统设置 → 通用 → 登录项」里批准 → status=.requiresApproval
/// 3. App 被移动路径后旧 Login Item 失效，需重新 register
@MainActor
enum LoginItem {
    enum Status: Equatable {
        case enabled
        case notRegistered
        case requiresApproval
        case notFound
        case unknown

        var isEffectivelyOn: Bool { self == .enabled }

        var userMessage: String? {
            switch self {
            case .enabled, .notRegistered:
                return nil
            case .requiresApproval:
                return "Waiting for approval in System Settings → General → Login Items."
            case .notFound:
                return "Install PasteClone to /Applications (and sign the app) before enabling Open at Login."
            case .unknown:
                return "Login item status is unknown. Try toggling again."
            }
        }
    }

    static var status: Status {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .unknown
        }
    }

    static var isEnabled: Bool { status == .enabled }

    static func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            // 已开启则跳过，避免重复 register 干扰系统状态
            if service.status != .enabled {
                try service.register()
            }
        } else {
            if service.status != .notRegistered {
                try service.unregister()
            }
        }
        NSLog("[PasteClone] LoginItem setEnabled=\(enabled) → \(String(describing: service.status))")
    }

    /// 启动时把 UserDefaults 与系统 Login Item 对齐。
    /// - UserDefaults=on 但系统未注册 → 尝试重新 register
    /// - 系统已 enabled 但 UserDefaults=off → 把开关同步为 on（避免 UI 撒谎）
    static func syncWithUserDefaults() {
        let defaults = UserDefaults.standard
        let wantsOn = defaults.bool(forKey: "launchAtLogin")
        let current = status

        if wantsOn {
            switch current {
            case .enabled:
                break
            case .requiresApproval:
                NSLog("[PasteClone] LoginItem wants on but requiresApproval")
            case .notRegistered, .notFound, .unknown:
                do {
                    try setEnabled(true)
                } catch {
                    NSLog("[PasteClone] LoginItem re-register failed: \(error.localizedDescription)")
                }
            }
        } else if current == .enabled {
            // 系统侧已开、偏好却是关 → 以系统为准把偏好拨回开
            defaults.set(true, forKey: "launchAtLogin")
        }
    }

    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

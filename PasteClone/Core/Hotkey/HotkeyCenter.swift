import AppKit
import Foundation
import KeyboardShortcuts

@MainActor
final class HotkeyCenter {
    private weak var hud: HUDWindowController?
    private let paster: Paster
    private let stack: PasteStack
    private let pasteLatestPlain: () async -> Void
    private let toggleStack: () -> Void
    private let cyclePinboard: (Bool) -> Void

    init(
        hud: HUDWindowController?,
        paster: Paster,
        stack: PasteStack,
        pasteLatestPlain: @escaping () async -> Void,
        toggleStack: @escaping () -> Void,
        cyclePinboard: @escaping (Bool) -> Void
    ) {
        self.hud = hud
        self.paster = paster
        self.stack = stack
        self.pasteLatestPlain = pasteLatestPlain
        self.toggleStack = toggleStack
        self.cyclePinboard = cyclePinboard
    }

    func register() {
        // onKeyDown：按下立刻响应；onKeyUp 要等松手，体感慢半拍
        KeyboardShortcuts.onKeyDown(for: .showHUD) { [weak self] in
            self?.hud?.toggle()
        }
        KeyboardShortcuts.onKeyDown(for: .pastePlain) { [pasteLatestPlain] in
            Task { @MainActor in await pasteLatestPlain() }
        }
        KeyboardShortcuts.onKeyDown(for: .pasteStack) { [toggleStack] in
            toggleStack()
        }
        KeyboardShortcuts.onKeyDown(for: .nextPinboard) { [cyclePinboard] in
            cyclePinboard(true)
        }
        KeyboardShortcuts.onKeyDown(for: .previousPinboard) { [cyclePinboard] in
            cyclePinboard(false)
        }
    }
}

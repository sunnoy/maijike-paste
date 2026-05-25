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
        KeyboardShortcuts.onKeyUp(for: .showHUD) { [weak self] in
            self?.hud?.toggle()
        }
        KeyboardShortcuts.onKeyUp(for: .pastePlain) { [pasteLatestPlain] in
            Task { @MainActor in await pasteLatestPlain() }
        }
        KeyboardShortcuts.onKeyUp(for: .pasteStack) { [toggleStack] in
            toggleStack()
        }
        KeyboardShortcuts.onKeyUp(for: .nextPinboard) { [cyclePinboard] in
            cyclePinboard(true)
        }
        KeyboardShortcuts.onKeyUp(for: .previousPinboard) { [cyclePinboard] in
            cyclePinboard(false)
        }
    }
}

import Foundation
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let showHUD = Self(
        "showHUD",
        default: .init(.v, modifiers: [.control, .command])
    )
    static let pastePlain = Self(
        "pastePlain",
        default: .init(.v, modifiers: [.option, .command])
    )
    static let pasteStack = Self(
        "pasteStack",
        default: .init(.c, modifiers: [.shift, .command])
    )
    static let nextPinboard = Self(
        "nextPinboard",
        default: .init(.rightArrow, modifiers: [.command])
    )
    static let previousPinboard = Self(
        "previousPinboard",
        default: .init(.leftArrow, modifiers: [.command])
    )
}

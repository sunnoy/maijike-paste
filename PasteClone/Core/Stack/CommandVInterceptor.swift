import AppKit
import CoreGraphics
import Foundation

/// Global ⌘V interceptor that lets Paste Stack take over the system's paste behavior.
/// Uses a CGEventTap on the session keyboard stream. Requires Accessibility (AX) trust.
final class CommandVInterceptor {
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private nonisolated(unsafe) var paused: Bool = false
    nonisolated(unsafe) var onCommandV: (() -> Void)?

    @MainActor
    func start() {
        guard tap == nil else { return }
        let mask = (1 << CGEventType.keyDown.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: CommandVInterceptor_tapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return
        }
        self.tap = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    @MainActor
    func stop() {
        if let tap, let runLoopSource {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
    }

    /// Briefly suspend interception while we re-post ⌘V ourselves.
    @MainActor
    func suspend(_ block: () -> Void) {
        paused = true
        block()
        paused = false
    }

    func pauseInterception() {
        paused = true
    }

    func resumeInterception() {
        paused = false
    }

    nonisolated fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard !paused else { return Unmanaged.passUnretained(event) }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let cmd = flags.contains(.maskCommand)
        let plain = !flags.contains(.maskShift)
            && !flags.contains(.maskAlternate)
            && !flags.contains(.maskControl)
        if cmd && plain && keyCode == 0x09 {
            onCommandV?()
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
}

// Plain C function pointer for the CGEventTap callback (no captures, no closures).
private func CommandVInterceptor_tapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let me = Unmanaged<CommandVInterceptor>.fromOpaque(refcon).takeUnretainedValue()
    return me.handle(type: type, event: event)
}

import AppKit
import CoreGraphics
import Foundation
import os

/// Global ⌘V interceptor that lets Paste Stack take over the system's paste behavior.
/// Uses a CGEventTap on the session keyboard stream. Requires Accessibility (AX) trust.
final class CommandVInterceptor: Sendable {
    private struct TapHandle: @unchecked Sendable {
        let port: CFMachPort
        let source: CFRunLoopSource
    }

    private struct VoidCallbackBox: @unchecked Sendable {
        let fn: () -> Void
    }

    private struct State: Sendable {
        var handle: TapHandle?
        var pauseCount: Int = 0
        /// Legacy callback; if it calls `stop()` synchronously (stack empty), the event passes through.
        var onCommandV: VoidCallbackBox?
        /// Preferred callback: returns `true` if the ⌘V event was consumed, or `false` to pass through.
        var onCommandVIntercept: (@Sendable () -> Bool)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var onCommandV: (() -> Void)? {
        get { state.withLock { $0.onCommandV }?.fn }
        set {
            let box = newValue.map(VoidCallbackBox.init)
            state.withLock {
                $0.onCommandV = box
                if box != nil { $0.onCommandVIntercept = nil }
            }
        }
    }

    var onCommandVIntercept: (@Sendable () -> Bool)? {
        get { state.withLock { $0.onCommandVIntercept } }
        set {
            state.withLock {
                $0.onCommandVIntercept = newValue
                if newValue != nil { $0.onCommandV = nil }
            }
        }
    }

    deinit {
        tearDownTap()
    }

    /// Starts the CGEventTap on the main run loop. Returns `false` if tap creation fails
    /// (e.g., Accessibility permission is missing).
    @MainActor
    @discardableResult
    func start() -> Bool {
        if state.withLock({ $0.handle != nil }) {
            return true
        }
        let mask = (1 << CGEventType.keyDown.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: CommandVInterceptor_tapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        let tapHandle = TapHandle(port: port, source: source)
        state.withLock {
            $0.handle = tapHandle
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    @MainActor
    func stop() {
        tearDownTap()
    }

    private func tearDownTap() {
        let tapHandle = state.withLock { s -> TapHandle? in
            let h = s.handle
            s.handle = nil
            return h
        }
        if let tapHandle {
            CGEvent.tapEnable(tap: tapHandle.port, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), tapHandle.source, .commonModes)
            CFMachPortInvalidate(tapHandle.port)
        }
    }

    /// Briefly suspend interception while we re-post ⌘V ourselves.
    @MainActor
    func suspend(_ block: () -> Void) {
        pauseInterception()
        defer { resumeInterception() }
        block()
    }

    func pauseInterception() {
        state.withLock { $0.pauseCount += 1 }
    }

    func resumeInterception() {
        state.withLock {
            if $0.pauseCount > 0 {
                $0.pauseCount -= 1
            }
        }
    }

    nonisolated fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tapHandle = state.withLock({ $0.handle }) {
                CGEvent.tapEnable(tap: tapHandle.port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }
        let (isPaused, intercept, legacy) = state.withLock {
            ($0.pauseCount > 0, $0.onCommandVIntercept, $0.onCommandV)
        }
        guard !isPaused else { return Unmanaged.passUnretained(event) }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let cmd = flags.contains(.maskCommand)
        let plain = !flags.contains(.maskShift)
            && !flags.contains(.maskAlternate)
            && !flags.contains(.maskControl)
        if cmd && plain && keyCode == 0x09 {
            if let intercept {
                return intercept() ? nil : Unmanaged.passUnretained(event)
            }
            if let legacy {
                legacy.fn()
                // If legacy callback stopped the tap synchronously (empty stack), let ⌘V pass through.
                let stillActive = state.withLock { $0.handle != nil }
                return stillActive ? nil : Unmanaged.passUnretained(event)
            }
            return Unmanaged.passUnretained(event)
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

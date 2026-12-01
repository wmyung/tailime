import Foundation

/// Thread-safe generation & in-flight direct-IPC tracker for asynchronous input-source switching.
///
/// Guarantees two invariants across the main thread and the off-main TSM IPC serial queue:
/// 1. Any queued TSM IPC send checks `isCurrent(gen)` before executing so superseded requests abort immediately.
/// 2. While an earlier direct TSM IPC is still in-flight (`hasInFlightDirectSwitch == true`), a newer switch
///    to the *currently reported* language (e.g., EN -> in-flight KO -> EN) is NEVER short-circuited and NEVER
///    downgraded to a relative hotkey toggle — it queues its deterministic absolute target behind the in-flight
///    IPC on the same serial queue so the final OS state strictly matches the latest request.
public final class SwitchGenerationTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var _generation: UInt64 = 0
    private var _inFlightDirectCount: Int = 0

    public init() {}

    @discardableResult
    public func advance() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        _generation &+= 1
        return _generation
    }

    public var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _generation
    }

    public func isCurrent(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _generation == gen
    }

    public func beginInFlightDirectSwitch() {
        lock.lock()
        _inFlightDirectCount += 1
        lock.unlock()
    }

    public func endInFlightDirectSwitch() {
        lock.lock()
        _inFlightDirectCount = max(0, _inFlightDirectCount - 1)
        lock.unlock()
    }

    public var hasInFlightDirectSwitch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _inFlightDirectCount > 0
    }

    /// Returns true ONLY when the currently reported source already matches the target,
    /// no older direct TSM IPC is in-flight, AND no uncompleted synthetic hotkey pulse was just posted
    /// that could still flip the source away from target after returning.
    public func canShortCircuitAlreadyAtTarget(_ alreadyMatches: Bool, hadPostedPulse: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return alreadyMatches && _inFlightDirectCount == 0 && !hadPostedPulse
    }
}

/// Tracks a pending remote in-band carrier session HoldGate generation so that:
/// - `matching: 0` is always a strict no-op (can never clear or flush a newer carrier's HoldGate),
/// - `matching: oldGen` flushes only `oldGen` without clearing a newer `newGen`,
/// - `matching: nil` (used by superseding UDP `.set`/`.expectSet` completions) flushes the active pending gen once.
public struct CarrierHoldGateTracker: Equatable, Sendable {
    public private(set) var pendingGeneration: UInt64 = 0

    public init() {}

    public mutating func record(_ sessionHoldGen: UInt64) {
        if sessionHoldGen != 0 {
            pendingGeneration = sessionHoldGen
        }
    }

    public mutating func consumeGenerationToFlush(matching expected: UInt64? = nil) -> UInt64? {
        if let expected {
            guard expected != 0 else { return nil }
            if pendingGeneration == expected {
                pendingGeneration = 0
            }
            return expected
        }
        guard pendingGeneration != 0 else { return nil }
        let gen = pendingGeneration
        pendingGeneration = 0
        return gen
    }
}

/// Primary execution path selected for deterministic language switching.
public enum InputSwitchExecutionPath: Equatable, Sendable {
    case directTSM
    case hotkeyPulse
}

/// Pure, testable decision logic for TailIME input source switching.
public enum InputSwitchPathPolicy {
    /// Prefers direct per-process TSM Mach IPC (`com.apple.tsm.portname`, message ID 7) whenever
    /// available because macOS `TextInputSwitcher` hotkey pulses (`F18` / `Ctrl+Space`) are slower
    /// (20-35ms vs 4-9ms) and can enter a persistent `target app and typing focus mismatch` state
    /// on Electron/Chromium/ViewBridge apps where global TIS flips but `KIM_Extension` never activates.
    /// Never selects a relative `.hotkeyPulse` toggle when `alreadyAtTarget` is true.
    public static func primaryPath(
        directTSMAvailable: Bool,
        allowHotkeyPulse: Bool,
        hadInFlightDirect: Bool,
        enabledSourceCount: Int,
        hasPreferredPulseHotkey: Bool,
        alreadyAtTarget: Bool = false
    ) -> InputSwitchExecutionPath {
        if directTSMAvailable {
            return .directTSM
        }
        if allowHotkeyPulse && !alreadyAtTarget && !hadInFlightDirect && enabledSourceCount == 2 && hasPreferredPulseHotkey {
            return .hotkeyPulse
        }
        return .directTSM
    }

    /// Returns true only when forcing a direct TSM resync is safe and meaningful
    /// (i.e. `forceDirectWhenAtTarget` is requested AND runtime TSM Mach IPC symbols are available).
    public static func shouldForceDirectResync(
        forceDirectWhenAtTarget: Bool,
        directTSMAvailable: Bool
    ) -> Bool {
        forceDirectWhenAtTarget && directTSMAvailable
    }

    /// Computes the next toggle target language while respecting any in-flight switch target so
    /// rapid double-taps always alternate deterministically instead of issuing duplicate switches.
    public static func nextToggleLanguage(
        pendingTarget: InputLanguage?,
        currentReported: InputLanguage?
    ) -> InputLanguage {
        let effective = pendingTarget ?? currentReported ?? .english
        return (effective == .korean) ? .english : .korean
    }

    /// Returns true when a `kTISNotifySelectedKeyboardInputSourceChanged` notification may resolve
    /// the active pending switch. While a direct per-process TSM IPC request is still in-flight
    /// (`requiresDirectIPCCompletion == true`), global TIS notifications must NOT complete the switch
    /// early because global TIS can already report the target language (or reflect only a partial PID)
    /// before direct TSM finishes activating the focused app's input context.
    public static func shouldCompleteOnSystemNotification(
        requiresDirectIPCCompletion: Bool,
        pendingTarget: InputLanguage?,
        reportedLanguage: InputLanguage
    ) -> Bool {
        guard !requiresDirectIPCCompletion else { return false }
        return pendingTarget == nil || reportedLanguage == pendingTarget
    }
}

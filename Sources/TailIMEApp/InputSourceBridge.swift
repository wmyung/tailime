import AppKit
import Carbon
import CSystemBridge
import Foundation
import os
import TailIMECore

/// Background-only warm-up manager for `com.apple.TextInputSwitcher` (fixes macOS 26+ first-press drop
/// when jetsam terminates TextInputSwitcher while idle). Never blocks the CGEventTap thread.
final class InputSwitcherWaker {
    private let queue = DispatchQueue(label: "com.tailime.inputswitcher-waker", qos: .utility)
    private let lock = NSLock()
    private var _isRunning = false
    private var lastKickstartAt: TimeInterval = 0

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    var isMacOS26OrLater: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        )
    }

    func checkAndWarmAsync(force: Bool = false) {
        queue.async { [weak self] in
            self?.checkAndWarmSync(force: force)
        }
    }

    private func checkAndWarmSync(force: Bool) {
        let running = tailime_mach_service_exists("com.apple.inputswitcher.running")
        lock.lock()
        _isRunning = running
        let now = ProcessInfo.processInfo.systemUptime
        let shouldKick = !running && isMacOS26OrLater
            && tailime_mach_service_exists("com.apple.inputswitcher.startup")
            && (force || now - lastKickstartAt >= 10.0)
        if shouldKick {
            lastKickstartAt = now
        }
        lock.unlock()

        guard shouldKick else { return }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["kickstart", "gui/\(getuid())/com.apple.TextInputSwitcher"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()

        // Poll briefly on background queue so status reflects warm state
        for _ in 0..<40 {
            if tailime_mach_service_exists("com.apple.inputswitcher.running") {
                lock.lock()
                _isRunning = true
                lock.unlock()
                return
            }
            usleep(10_000)
        }
    }
}

/// Runtime-resolved TSM port helper (benchmarked from `laishulu/macism`).
/// Sends message ID 7 directly to the key-focused process's `com.apple.tsm.portname`,
/// avoiding the notorious macOS Carbon TIS bug where CJK sources update the menu bar
/// without updating the focused app's input context.
enum TSMDirectBridge {
    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    private static let ipcQueue = DispatchQueue(label: "com.tailime.tsm-direct", qos: .userInteractive)

    private typealias KeyFocusFn = @convention(c) (
        UnsafeMutablePointer<ProcessSerialNumber>,
        UnsafeMutablePointer<DarwinBoolean>
    ) -> Int32
    private typealias PSNToPIDFn = @convention(c) (
        UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>
    ) -> OSStatus
    private typealias RemotePortFn = @convention(c) (
        CFAllocator?, CFString, pid_t
    ) -> Unmanaged<CFMessagePort>?
    private typealias FlattenFn = @convention(c) (
        TISInputSource, UnsafeMutablePointer<Unmanaged<AnyObject>?>
    ) -> DarwinBoolean

    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        dlsym(rtldDefault, name).map { unsafeBitCast($0, to: T.self) }
    }

    private static func candidateFocusPIDs() -> [pid_t] {
        var pids: [pid_t] = []
        if let keyFocus = sym("CPSGetKeyFocusProcess", KeyFocusFn.self),
           let psnToPID = sym("GetProcessPID", PSNToPIDFn.self) {
            var psn = ProcessSerialNumber()
            var ignored: DarwinBoolean = false
            var pid: pid_t = -1
            if keyFocus(&psn, &ignored) == 0, psnToPID(&psn, &pid) == noErr, pid > 0 {
                pids.append(pid)
            }
        }
        // Fallback / complement: if CPSGetKeyFocusProcess failed or returned a floating helper
        // (e.g. RustDesk --cm) while an Electron/AppKit app is actually frontmost, include frontmostApplication PID!
        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           frontPID > 0,
           !pids.contains(frontPID) {
            pids.append(frontPID)
        }
        return pids
    }

    /// Returns true when the private TSM per-process port symbols resolved successfully at runtime.
    static var isAvailable: Bool {
        sym("CFMessagePortCreatePerProcessRemote", RemotePortFn.self) != nil
            && sym("_CreateFlattenedInputSource", FlattenFn.self) != nil
    }

    /// Returns true when `CPSGetKeyFocusProcess` and `NSWorkspace.shared.frontmostApplication`
    /// report different PIDs (e.g. a floating `RustDesk --cm` connection bar over a frontmost
    /// Electron/Chromium app), which can cause `TextInputSwitcher` to log
    /// `target app and typing focus mismatch` and skip activating `KIM_Extension`.
    static func hasFocusMismatch() -> Bool {
        candidateFocusPIDs().count > 1
    }

    private static func sendSelectRequest(_ data: CFData, toPID pid: pid_t, remotePort: RemotePortFn) -> Bool {
        guard let port = remotePort(nil, "com.apple.tsm.portname" as CFString, pid)?.takeRetainedValue() else {
            return false
        }
        var reply: Unmanaged<CFData>?
        // 20ms send + 40ms receive CFMessagePortSendRequest API timeouts (60ms IPC timeout budget per PID; typical reply 4-9ms).
        let status = CFMessagePortSendRequest(
            port, 7, data, 0.02, 0.04, CFRunLoopMode.defaultMode.rawValue, &reply
        )
        guard status == kCFMessagePortSuccess else { return false }

        if let replyData = reply?.takeRetainedValue(),
           let dict = CFPropertyListCreateWithData(nil, replyData, 0, nil, nil)?.takeRetainedValue() as? [String: Any],
           let error = dict["tsmInputModeReplyToServerErrorKey"] as? Int,
           error != 0 {
            return false
        }
        return true
    }

    enum DirectOutcome: Equatable {
        case succeeded
        case selfFocused
        case failed
    }

    /// Asynchronously asks the currently focused app(s) to switch directly to `source` via `com.apple.tsm.portname`.
    /// All Carbon/AppKit work (`TISInputSource`, `_CreateFlattenedInputSource`, `NSWorkspace`) executes on the
    /// calling main thread, while `CFMessagePortSendRequest` runs off-main on a `.userInteractive` serial queue
    /// with a 20ms send + 40ms receive timeout (<= 60ms total) per PID. `isCurrent` is polled before each per-PID
    /// send so not-yet-started sends for superseded or timed-out switches abort immediately.
    static func selectInFocusedAppAsync(
        _ source: TISInputSource,
        isCurrent: @escaping @Sendable () -> Bool,
        completion: @escaping (DirectOutcome) -> Void
    ) {
        guard let remotePort = sym("CFMessagePortCreatePerProcessRemote", RemotePortFn.self),
              let flatten = sym("_CreateFlattenedInputSource", FlattenFn.self) else {
            completion(.failed)
            return
        }

        let selfPID = getpid()
        let allPIDs = candidateFocusPIDs()
        let remotePIDs = allPIDs.filter { $0 != selfPID }
        if remotePIDs.isEmpty {
            // When TailIME itself is the focused process, skip remote Mach IPC to self and let
            // caller invoke `TISSelectInputSource` directly on the main thread (works in-process).
            completion(allPIDs.contains(selfPID) ? .selfFocused : .failed)
            return
        }

        var flatRef: Unmanaged<AnyObject>?
        guard flatten(source, &flatRef).boolValue,
              let flat = flatRef?.takeRetainedValue() else {
            completion(.failed)
            return
        }

        let request = ["tsmInputSourceSelectedInpSrcKey": flat] as CFDictionary
        guard let cfData = CFPropertyListCreateData(nil, request, .xmlFormat_v1_0, 0, nil)?.takeRetainedValue() else {
            completion(.failed)
            return
        }
        let payload = cfData as Data

        ipcQueue.async {
            let bridged = payload as CFData
            var anySucceeded = false
            for pid in remotePIDs {
                guard isCurrent() else { break }
                if sendSelectRequest(bridged, toPID: pid, remotePort: remotePort) {
                    anySucceeded = true
                }
            }
            DispatchQueue.main.async {
                completion(anySucceeded ? .succeeded : .failed)
            }
        }
    }
}

struct InputSourceInfo: Equatable {
    let id: String
    let localizedName: String
    let language: InputLanguage
    let isKeyboardLayout: Bool
}

/// Ultra-snappy local input source engine.
/// Combines:
/// 1. Direct per-process TSM Mach IPC (`TSMDirectBridge` -> `com.apple.tsm.portname`, message ID 7) as the primary
///    switch path (~4-9ms), bypassing macOS `TextInputSwitcher`'s `target app and typing focus mismatch` bug
/// 2. Deterministic rapid-toggle alternation (`InputSwitchPathPolicy`) and generation/timeout abort guards
/// 3. Automatic `TISSelectInputSource` + `CGEventSource(.privateState)` hotkey pulse safety net for non-TSM apps,
///    plus background `TextInputSwitcher` keep-warm on macOS 26+
/// 4. Safe direct TIS/TSM switching (NEVER firing global hotkey pulses) when a Remote Desktop client is focused!
final class LocalSwitchEngine {
    let syntheticMarker: Int64
    let switcherWaker = InputSwitcherWaker()

    private struct PendingSwitch {
        let gen: UInt64
        let targetLang: InputLanguage?
        var requiresDirectIPCCompletion: Bool
        var postedPulse: Bool
        let completion: ((InputSourceInfo?) -> Void)?
        let onSuperseded: (() -> Void)?
    }

    private var lastPulseAt: TimeInterval = 0
    private let minPulseInterval: TimeInterval = 0.025 // 25ms coalescing guard
    private var hotkeysSnapshot: InputSourceHotkeysSnapshot
    private var lastKoreanSourceID: String?
    private var lastEnglishSourceID: String?
    private var pendingVerificationWork: DispatchWorkItem?
    private var pendingSwitchCompletion: PendingSwitch?
    private let generationTracker = SwitchGenerationTracker()

    var onInputSourceChanged: ((InputSourceInfo) -> Void)?

    init(syntheticMarker: Int64) {
        self.syntheticMarker = syntheticMarker
        self.hotkeysSnapshot = SymbolicHotkeysParser.readSystem()
        refreshSourceMemory()
        switcherWaker.checkAndWarmAsync(force: true)
    }

    var currentHotkeys: InputSourceHotkeysSnapshot {
        hotkeysSnapshot
    }

    func reloadSystemHotkeys() -> InputSourceHotkeysSnapshot {
        hotkeysSnapshot = SymbolicHotkeysParser.readSystem()
        return hotkeysSnapshot
    }

    func startObservingInputSourceNotifications() {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemInputSourceNotification()
        }
    }

    /// Cancels any active verification timer and clears the current pending switch,
    /// invoking its `onSuperseded` callback so callers holding a HoldGate release it immediately.
    private func supersedePendingSwitch() {
        pendingVerificationWork?.cancel()
        pendingVerificationWork = nil
        let previous = pendingSwitchCompletion
        pendingSwitchCompletion = nil
        previous?.onSuperseded?()
    }

    /// Resolves the active pending switch for `gen` at most once, clearing `pendingSwitchCompletion`
    /// and cancelling any scheduled verification timer before calling `completion`.
    private func completePendingSwitch(expectedGeneration gen: UInt64, info: InputSourceInfo?) {
        guard generationTracker.isCurrent(gen),
              let pending = pendingSwitchCompletion,
              pending.gen == gen else {
            return
        }
        pendingSwitchCompletion = nil
        pendingVerificationWork?.cancel()
        pendingVerificationWork = nil
        pending.completion?(info)
    }

    private func handleSystemInputSourceNotification() {
        guard let info = currentInputSource() else { return }
        rememberSource(info)
        if let pending = pendingSwitchCompletion,
           generationTracker.isCurrent(pending.gen),
           InputSwitchPathPolicy.shouldCompleteOnSystemNotification(
               requiresDirectIPCCompletion: pending.requiresDirectIPCCompletion,
               pendingTarget: pending.targetLang,
               reportedLanguage: info.language
           ) {
            completePendingSwitch(expectedGeneration: pending.gen, info: info)
        }
        onInputSourceChanged?(info)
    }

    private func rememberSource(_ info: InputSourceInfo) {
        switch info.language {
        case .korean: lastKoreanSourceID = info.id
        case .english: lastEnglishSourceID = info.id
        case .other: break
        }
    }

    func refreshSourceMemory() {
        if let cur = currentInputSource() {
            rememberSource(cur)
        }
    }

    func currentInputSource() -> InputSourceInfo? {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return describe(src)
    }

    func enabledKeyboardSources() -> [InputSourceInfo] {
        selectableKeyboardTISSources().compactMap(describe)
    }

    /// Toggles between Korean and English using the fastest reliable path for local typing.
    /// Must be invoked on main thread.
    @discardableResult
    func toggleKoreanEnglish(
        allowHotkeyPulse: Bool = true,
        onSuperseded: (() -> Void)? = nil,
        completion: ((InputSourceInfo?) -> Void)? = nil
    ) -> InputLanguage {
        let pendingTarget: InputLanguage?
        if let pending = pendingSwitchCompletion, generationTracker.isCurrent(pending.gen) {
            pendingTarget = pending.targetLang
        } else {
            pendingTarget = nil
        }
        let current = currentInputSource()
        let targetLang = InputSwitchPathPolicy.nextToggleLanguage(
            pendingTarget: pendingTarget,
            currentReported: current?.language
        )
        switchTo(
            language: targetLang,
            allowHotkeyPulse: allowHotkeyPulse,
            onSuperseded: onSuperseded,
            completion: completion
        )
        return targetLang
    }

    /// Preserves macOS's exact native "previous input source" semantics when 3+ input sources are enabled
    /// and the user pressed their native macOS Symbolic Hotkey 60 locally — just firing on keyDown instead of keyUp!
    func pulseNativePreviousSource(
        onSuperseded: (() -> Void)? = nil,
        completion: ((InputSourceInfo?) -> Void)? = nil
    ) {
        let gen = generationTracker.advance()
        supersedePendingSwitch()

        guard let hotkey = hotkeysSnapshot.preferredPulseHotkey else {
            completion?(currentInputSource())
            return
        }
        if !switcherWaker.isRunning {
            switcherWaker.checkAndWarmAsync(force: false)
        }
        pendingSwitchCompletion = PendingSwitch(
            gen: gen,
            targetLang: nil,
            requiresDirectIPCCompletion: false,
            postedPulse: false,
            completion: completion,
            onSuperseded: onSuperseded
        )
        if postSyntheticHotkeyPulse(hotkey) {
            pendingSwitchCompletion?.postedPulse = true
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.completePendingSwitch(expectedGeneration: gen, info: self.currentInputSource())
        }
        pendingVerificationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035, execute: work)
    }

    /// Deterministically switches to an absolute target language (`.korean` or `.english`).
    /// Never double-toggles when already on the target language, and always cancels any stale
    /// delayed verification from an earlier switch BEFORE returning.
    ///
    /// Prefers direct per-process TSM IPC (`TSMDirectBridge` -> `com.apple.tsm.portname`, msg ID 7)
    /// over macOS `TextInputSwitcher` hotkey pulses (`F18` / `Ctrl+Space`) because direct TSM is both
    /// 3-4x faster (4-9ms vs 20-35ms) and immune to macOS `TextInputSwitcher`'s persistent
    /// `target app and typing focus mismatch` bug on Electron/Chromium/ViewBridge apps.
    func switchTo(
        language targetLang: InputLanguage,
        allowHotkeyPulse: Bool = true,
        forceDirectWhenAtTarget: Bool = false,
        onSuperseded: (() -> Void)? = nil,
        completion: ((InputSourceInfo?) -> Void)? = nil
    ) {
        // Capture whether the previous pending switch had already posted an uncancellable synthetic
        // hotkey pulse before invalidating it, so a rapid reverse toggle NEVER short-circuits before
        // that in-flight pulse finishes settling.
        let hadPostedPulse = (pendingSwitchCompletion?.postedPulse == true)

        // Always invalidate any earlier in-flight verification first so rapid toggling never reverts!
        let gen = generationTracker.advance()
        supersedePendingSwitch()

        let current = currentInputSource()
        let hadInFlightDirect = generationTracker.hasInFlightDirectSwitch
        let directAvailable = TSMDirectBridge.isAvailable
        let alreadyAtTarget = (current?.language == targetLang)
        let shouldForceDirect = InputSwitchPathPolicy.shouldForceDirectResync(
            forceDirectWhenAtTarget: forceDirectWhenAtTarget,
            directTSMAvailable: directAvailable
        )
        if let current,
           !shouldForceDirect,
           generationTracker.canShortCircuitAlreadyAtTarget(alreadyAtTarget, hadPostedPulse: hadPostedPulse) {
            completion?(current)
            return
        }

        guard let targetTIS = resolveTargetTISSource(for: targetLang) else {
            completion?(current)
            return
        }

        let enabledList = selectableKeyboardTISSources()
        let primaryPath = InputSwitchPathPolicy.primaryPath(
            directTSMAvailable: directAvailable,
            allowHotkeyPulse: allowHotkeyPulse,
            hadInFlightDirect: hadInFlightDirect || hadPostedPulse,
            enabledSourceCount: enabledList.count,
            hasPreferredPulseHotkey: hotkeysSnapshot.preferredPulseHotkey != nil,
            alreadyAtTarget: alreadyAtTarget
        )

        if primaryPath == .hotkeyPulse, let hotkey = hotkeysSnapshot.preferredPulseHotkey {
            // Fallback path when runtime TSM symbols are unavailable.
            if !switcherWaker.isRunning {
                switcherWaker.checkAndWarmAsync(force: false)
            }
            pendingSwitchCompletion = PendingSwitch(
                gen: gen,
                targetLang: targetLang,
                requiresDirectIPCCompletion: false,
                postedPulse: false,
                completion: completion,
                onSuperseded: onSuperseded
            )
            if postSyntheticHotkeyPulse(hotkey) {
                pendingSwitchCompletion?.postedPulse = true
                let verify = DispatchWorkItem { [weak self] in
                    guard let self, self.generationTracker.isCurrent(gen), self.pendingSwitchCompletion?.gen == gen else { return }
                    let nowInfo = self.currentInputSource()
                    if nowInfo?.language == targetLang {
                        self.completePendingSwitch(expectedGeneration: gen, info: nowInfo)
                        return
                    }
                    _ = TISSelectInputSource(targetTIS)
                    let afterTISWork = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.completePendingSwitch(expectedGeneration: gen, info: self.currentInputSource())
                    }
                    self.pendingVerificationWork = afterTISWork
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.015, execute: afterTISWork)
                }
                pendingVerificationWork = verify
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.150, execute: verify)
                return
            }
            pendingSwitchCompletion = nil
        }

        // Primary deterministic direct TSM path (`com.apple.tsm.portname`, msg ID 7) with
        // `TISSelectInputSource` + optional hotkey pulse safety net if a non-TSM process ignores IPC.
        // `requiresDirectIPCCompletion: true` ensures global TIS notifications never complete this
        // switch before direct per-process TSM IPC finishes (important for multi-PID & forced resync).
        pendingSwitchCompletion = PendingSwitch(
            gen: gen,
            targetLang: targetLang,
            requiresDirectIPCCompletion: true,
            postedPulse: false,
            completion: completion,
            onSuperseded: onSuperseded
        )
        let isKeyboardLayout = (describe(targetTIS)?.isKeyboardLayout == true)
        let canFallbackPulse = allowHotkeyPulse
            && !alreadyAtTarget
            && !hadPostedPulse
            && enabledList.count == 2
            && hotkeysSnapshot.preferredPulseHotkey != nil
        let timedOut = OSAllocatedUnfairLock<Bool>(initialState: false)
        var fallbackStarted = false

        let scheduleFallbackWork: (TimeInterval, @escaping () -> Void) -> Void = { [weak self] delay, block in
            guard let self else { return }
            let work = DispatchWorkItem(block: block)
            self.pendingVerificationWork?.cancel()
            self.pendingVerificationWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        let finishWithFallback: (_ allowPulseFirst: Bool) -> Void = { [weak self] allowPulseFirst in
            guard let self,
                  !fallbackStarted,
                  self.generationTracker.isCurrent(gen),
                  self.pendingSwitchCompletion?.gen == gen else { return }
            fallbackStarted = true
            self.pendingVerificationWork?.cancel()
            self.pendingVerificationWork = nil
            // Direct IPC phase is over (completed or timed out): allow system TIS notifications
            // to resolve this pending switch while keeping `pendingSwitchCompletion` live so
            // rapid toggles (`toggleKoreanEnglish`) still observe `pending.targetLang` during fallback.
            self.pendingSwitchCompletion?.requiresDirectIPCCompletion = false

            let nowInfo = self.currentInputSource()
            if !allowPulseFirst && nowInfo?.language == targetLang {
                self.completePendingSwitch(expectedGeneration: gen, info: nowInfo)
                return
            }

            if allowPulseFirst,
               canFallbackPulse,
               nowInfo?.language != targetLang,
               let hotkey = self.hotkeysSnapshot.preferredPulseHotkey {
                if !self.switcherWaker.isRunning {
                    self.switcherWaker.checkAndWarmAsync(force: false)
                }
                if self.postSyntheticHotkeyPulse(hotkey) {
                    self.pendingSwitchCompletion?.postedPulse = true
                    scheduleFallbackWork(0.050) { [weak self] in
                        guard let self, self.generationTracker.isCurrent(gen), self.pendingSwitchCompletion?.gen == gen else { return }
                        let afterPulse = self.currentInputSource()
                        if afterPulse?.language == targetLang {
                            self.completePendingSwitch(expectedGeneration: gen, info: afterPulse)
                            return
                        }
                        _ = TISSelectInputSource(targetTIS)
                        scheduleFallbackWork(0.015) { [weak self] in
                            guard let self else { return }
                            self.completePendingSwitch(expectedGeneration: gen, info: self.currentInputSource())
                        }
                    }
                    return
                }
            }

            _ = TISSelectInputSource(targetTIS)
            scheduleFallbackWork(0.015) { [weak self] in
                guard let self, self.generationTracker.isCurrent(gen), self.pendingSwitchCompletion?.gen == gen else { return }
                let afterTIS = self.currentInputSource()
                if afterTIS?.language != targetLang,
                   canFallbackPulse,
                   let hotkey = self.hotkeysSnapshot.preferredPulseHotkey {
                    if !self.switcherWaker.isRunning {
                        self.switcherWaker.checkAndWarmAsync(force: false)
                    }
                    if self.postSyntheticHotkeyPulse(hotkey) {
                        self.pendingSwitchCompletion?.postedPulse = true
                        scheduleFallbackWork(0.035) { [weak self] in
                            guard let self else { return }
                            self.completePendingSwitch(expectedGeneration: gen, info: self.currentInputSource())
                        }
                        return
                    }
                }
                self.completePendingSwitch(expectedGeneration: gen, info: afterTIS)
            }
        }

        // When direct TSM fails on a non-TSM external app while switching to a CJK input method (not keyboard layout),
        // defer `TISSelectInputSource` so we can try the hotkey pulse first without prematurely flipping global TIS.
        let deferTISOnFailure = !isKeyboardLayout && canFallbackPulse

        // 140ms direct-IPC wait cap before starting fallback if a busy helper stalls the off-main TSM IPC queue.
        // Marks `timedOut = true` so not-yet-started per-PID sends and late main-thread completion callbacks for `gen`
        // abort cleanly (any already-running `CFMessagePortSendRequest` finishes within its own per-PID timeout).
        let hardCap = DispatchWorkItem {
            timedOut.withLock { $0 = true }
            finishWithFallback(deferTISOnFailure)
        }
        pendingVerificationWork = hardCap
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.140, execute: hardCap)

        selectDirectly(
            targetTIS,
            expectedGeneration: gen,
            deferTISOnFailure: deferTISOnFailure,
            abortedFlag: timedOut
        ) { [weak self] outcome in
            guard let self,
                  self.generationTracker.isCurrent(gen),
                  !timedOut.withLock({ $0 }),
                  self.pendingSwitchCompletion?.gen == gen else { return }

            if outcome == .failed && deferTISOnFailure {
                // Direct TSM failed on a non-TSM app for CJK: fall back to hotkey pulse before touching global TIS.
                finishWithFallback(true)
                return
            }

            // If we superseded an already-posted synthetic hotkey pulse, wait 50ms for that pulse to
            // settle before finalizing so we can deterministically re-apply `targetTIS` if the stale pulse flips it.
            if hadPostedPulse {
                self.pendingVerificationWork?.cancel()
                let settleWork = DispatchWorkItem { [weak self] in
                    guard let self, self.generationTracker.isCurrent(gen), self.pendingSwitchCompletion?.gen == gen else { return }
                    if self.currentInputSource()?.language == targetLang {
                        finishWithFallback(false)
                        return
                    }
                    self.selectDirectly(targetTIS, expectedGeneration: gen) { [weak self] _ in
                        guard let self, self.generationTracker.isCurrent(gen), self.pendingSwitchCompletion?.gen == gen else { return }
                        finishWithFallback(false)
                    }
                }
                self.pendingVerificationWork = settleWork
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.050, execute: settleWork)
                return
            }

            // Direct TSM IPC (or in-process self-focused TIS) has finished: allow TIS notifications to resolve.
            self.pendingSwitchCompletion?.requiresDirectIPCCompletion = false

            if self.currentInputSource()?.language == targetLang {
                // Already landed on targetLang (~4-9ms).
                finishWithFallback(false)
                return
            }
            // Wait briefly for macOS TIS notification before running the TIS/pulse safety net.
            self.pendingVerificationWork?.cancel()
            let directFallback = DispatchWorkItem {
                finishWithFallback(false)
            }
            self.pendingVerificationWork = directFallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025, execute: directFallback)
        }
    }

    /// Switches directly to a specific input source ID (used when restoring a saved local input source).
    func switchToSourceID(_ sourceID: String, allowHotkeyPulse: Bool = false) {
        let hadPostedPulse = (pendingSwitchCompletion?.postedPulse == true)
        let gen = generationTracker.advance()
        supersedePendingSwitch()

        let hadInFlightDirect = generationTracker.hasInFlightDirectSwitch
        let alreadyAtTarget = (currentInputSource()?.id == sourceID)
        if generationTracker.canShortCircuitAlreadyAtTarget(alreadyAtTarget, hadPostedPulse: hadPostedPulse) {
            return
        }
        let list = selectableKeyboardTISSources()
        guard let target = list.first(where: { stringProperty($0, kTISPropertyInputSourceID) == sourceID }) else { return }
        let path = InputSwitchPathPolicy.primaryPath(
            directTSMAvailable: TSMDirectBridge.isAvailable,
            allowHotkeyPulse: allowHotkeyPulse,
            hadInFlightDirect: hadInFlightDirect || hadPostedPulse,
            enabledSourceCount: list.count,
            hasPreferredPulseHotkey: hotkeysSnapshot.preferredPulseHotkey != nil,
            alreadyAtTarget: alreadyAtTarget
        )
        if path == .hotkeyPulse, let hotkey = hotkeysSnapshot.preferredPulseHotkey {
            _ = postSyntheticHotkeyPulse(hotkey)
            return
        }
        selectDirectly(target, expectedGeneration: gen)
    }

    private func selectDirectly(
        _ source: TISInputSource,
        expectedGeneration gen: UInt64,
        deferTISOnFailure: Bool = false,
        abortedFlag: OSAllocatedUnfairLock<Bool>? = nil,
        completion: ((TSMDirectBridge.DirectOutcome) -> Void)? = nil
    ) {
        let isKeyboardLayout = (describe(source)?.isKeyboardLayout == true)
        let tracker = generationTracker
        tracker.beginInFlightDirectSwitch()
        let stillActive: @Sendable () -> Bool = {
            guard tracker.isCurrent(gen) else { return false }
            if let abortedFlag, abortedFlag.withLock({ $0 }) { return false }
            return true
        }
        // First try TSMDirectBridge off-main (macism trick — reliably activates Korean 2-Set in focused app(s))
        TSMDirectBridge.selectInFocusedAppAsync(source, isCurrent: stillActive) { [weak self] outcome in
            tracker.endInFlightDirectSwitch()
            guard self != nil, stillActive() else { return }
            switch outcome {
            case .succeeded:
                if isKeyboardLayout {
                    // Mirror plain keyboard layouts so menu bar stays in sync immediately
                    _ = TISSelectInputSource(source)
                }
            case .selfFocused:
                // TailIME itself is focused: in-process TISSelectInputSource activates directly
                _ = TISSelectInputSource(source)
            case .failed:
                if !deferTISOnFailure || isKeyboardLayout {
                    _ = TISSelectInputSource(source)
                }
            }
            completion?(outcome)
        }
    }

    /// Emits an atomic `keyDown + keyUp` synthetic pulse using a clean `.privateState` event source
    /// so physically held Shift/Cmd/Opt modifiers never leak into the shortcut.
    @discardableResult
    private func postSyntheticHotkeyPulse(_ hotkey: SymbolicHotkeySpec) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPulseAt >= minPulseInterval else { return false }
        lastPulseAt = now

        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(hotkey.keyCode), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(hotkey.keyCode), keyDown: false) else {
            return false
        }

        // Preserve hardware Caps Lock state while enforcing exact hotkey modifier flags on keyDown ONLY.
        // CRITICAL: On keyUp, restore ONLY live physically held modifiers from `.hidSystemState` (NEVER `.maskSecondaryFn`
        // or synthetic unheld modifiers), and post to `.cgSessionEventTap` so macOS WindowServer never latches Globe/Fn
        // or Ctrl/Cmd/Opt/Shift while still preserving real physical holds (e.g. holding Ctrl across Ctrl+Space)!
        let physicalFlags = VirtualKeyCode.currentPhysicalModifierFlags()
        var downFlags = hotkey.syntheticPulseFlags
        if physicalFlags.contains(.maskAlphaShift) {
            downFlags.insert(.maskAlphaShift)
        }

        down.flags = downFlags
        up.flags = physicalFlags
        for ev in [down, up] {
            ev.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
            ev.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
        }

        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    private func resolveTargetTISSource(for language: InputLanguage) -> TISInputSource? {
        let sources = selectableKeyboardTISSources()
        switch language {
        case .korean:
            if let preferred = lastKoreanSourceID,
               let match = sources.first(where: { stringProperty($0, kTISPropertyInputSourceID) == preferred }) {
                return match
            }
            return sources.first { describe($0)?.language == .korean }
        case .english, .other:
            if let preferred = lastEnglishSourceID,
               let match = sources.first(where: { stringProperty($0, kTISPropertyInputSourceID) == preferred }) {
                return match
            }
            if let abc = sources.first(where: { stringProperty($0, kTISPropertyInputSourceID) == "com.apple.keylayout.ABC" }) {
                return abc
            }
            if let us = sources.first(where: { stringProperty($0, kTISPropertyInputSourceID) == "com.apple.keylayout.US" }) {
                return us
            }
            return sources.first { describe($0)?.language == .english }
        }
    }

    private func selectableKeyboardTISSources() -> [TISInputSource] {
        let filter = [
            kTISPropertyInputSourceIsEnabled as String: true,
            kTISPropertyInputSourceIsSelectCapable as String: true,
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
        ] as CFDictionary
        return (TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource]) ?? []
    }

    private func describe(_ source: TISInputSource) -> InputSourceInfo? {
        guard let id = stringProperty(source, kTISPropertyInputSourceID) else { return nil }
        let name = stringProperty(source, kTISPropertyLocalizedName) ?? id
        let type = stringProperty(source, kTISPropertyInputSourceType) ?? ""
        let langs: [String]
        if let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) {
            langs = (Unmanaged<CFArray>.fromOpaque(ptr).takeUnretainedValue() as? [String]) ?? []
        } else {
            langs = []
        }
        return InputSourceInfo(
            id: id,
            localizedName: name,
            language: InputLanguage.classify(sourceID: id, languages: langs),
            isKeyboardLayout: type == (kTISTypeKeyboardLayout as String)
        )
    }

    private func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }
}

import AppKit
import IOKit.pwr_mgt

final class KeepAwakeService {
    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?
    private(set) var deadline: Date?
    var onChange: (() -> Void)?
    private let createAssertion: () throws -> IOPMAssertionID
    private let releaseAssertion: (IOPMAssertionID) -> Void
    private let now: () -> Date
    static let assertionType = kIOPMAssertionTypePreventUserIdleDisplaySleep
    init(createAssertion: @escaping () throws -> IOPMAssertionID = {
        var identifier: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(KeepAwakeService.assertionType as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn), "Pocket Utilities — Keep Awake" as CFString, &identifier)
        guard result == kIOReturnSuccess else { throw UtilityError("macOS could not create a sleep-prevention assertion (\(result)).") }
        return identifier
    }, releaseAssertion: @escaping (IOPMAssertionID) -> Void = { IOPMAssertionRelease($0) }, now: @escaping () -> Date = Date.init) {
        self.createAssertion = createAssertion; self.releaseAssertion = releaseAssertion; self.now = now
    }
    var active: Bool { assertion != 0 }
    func enable(minutes: Int? = nil) throws {
        try enable(until: minutes.map { now().addingTimeInterval(Double($0) * 60) })
    }
    func enable(until end: Date?) throws {
        disable()
        let remaining = end.map { $0.timeIntervalSince(now()) }
        if let remaining, remaining <= 0 { return }
        assertion = try createAssertion()
        deadline = end
        if let remaining {
            let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in self?.disable() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        onChange?()
    }
    func expireIfNeeded() { if let deadline, now() >= deadline { disable() } }
    func disable() {
        timer?.invalidate(); timer = nil; deadline = nil
        if assertion != 0 { releaseAssertion(assertion); assertion = 0 }
        onChange?()
    }
    deinit { if assertion != 0 { releaseAssertion(assertion) }; timer?.invalidate() }
}

final class MouseJigglerService {
    private static let anyInput = CGEventType(rawValue: UInt32.max)!
    private var timer: Timer?
    private var swipeTimer: Timer?
    private var lastMovement: TimeInterval?
    private let settings: SettingsStore
    private let secondsSinceLastEvent: (CGEventSourceStateID, CGEventType) -> TimeInterval
    var active: Bool { timer != nil }
    var sessionAvailable = true {
        didSet { if !sessionAvailable { stopSwipe() } }
    }
    var onChange: (() -> Void)?
    init(settings: SettingsStore,
         secondsSinceLastEvent: @escaping (CGEventSourceStateID, CGEventType) -> TimeInterval = CGEventSource.secondsSinceLastEventType) {
        self.settings = settings
        self.secondsSinceLastEvent = secondsSinceLastEvent
    }
    var isIdle: Bool {
        // All input includes button releases, dragging and modifier changes, not just key-down/mouse-move.
        let elapsed = secondsSinceLastEvent(.combinedSessionState, Self.anyInput)
        return elapsed.isFinite && elapsed >= max(10, settings.value.jigglerInterval)
    }
    func setEnabled(_ enabled: Bool) throws {
        stopSwipe()
        timer?.invalidate(); timer = nil
        if enabled {
            guard AXIsProcessTrusted() else { throw UtilityError("Mouse Jiggler requires Accessibility permission.") }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.jiggle() }
            timer.tolerance = 0.1
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        onChange?()
    }
    func reconfigure() { if active { try? setEnabled(true) } }
    private func jiggle() {
        guard swipeTimer == nil,
              lastMovement.map({ ProcessInfo.processInfo.systemUptime - $0 >= max(10, settings.value.jigglerInterval) }) ?? true,
              sessionAvailable, isIdle, AXIsProcessTrusted(), NSApp.currentSystemPresentationOptions.isEmpty,
              let front = NSWorkspace.shared.frontmostApplication,
              !Set(settings.value.jigglerExclusions.split(whereSeparator: \.isWhitespace).map(String.init)).contains(front.bundleIdentifier ?? "") else { return }
        // Fail closed if we cannot establish that the frontmost app has a normal window.
        // CGWindow metadata avoids reading Accessibility trees for this unrelated utility.
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let info = windows.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == front.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }),
              let bounds = info[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let displays = NSScreen.screens.map { screen in
            CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
        }
        for full in displays {
            if frame.width >= full.width - 4 && frame.height >= full.height - 4 { return }
        }
        guard !hasHeldButtonsOrModifiers, isIdle,
              let position = CGEvent(source: nil)?.location,
              let source = CGEventSource(stateID: .privateState) else { return }
        source.localEventsSuppressionInterval = 0
        if settings.value.subtleJiggler {
            let shifted = CGPoint(x: position.x + (position.x > frame.midX ? -1 : 1), y: position.y)
            // Queue the return immediately so it cannot overwrite a later real movement.
            postMovement(to: shifted, source: source)
            postMovement(to: position, source: source)
        } else if let display = displays.first(where: { $0.contains(position) }) {
            swipe(from: position, on: display, source: source, frontPID: front.processIdentifier)
        }
    }

    private var hasHeldButtonsOrModifiers: Bool {
        for number in 0..<32 {
            if CGEventSource.buttonState(.combinedSessionState, button: CGMouseButton(rawValue: UInt32(number))!) { return true }
        }
        return !CGEventSource.flagsState(.combinedSessionState)
            .intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    }

    static func swipePositions(from start: CGPoint, on display: CGRect) -> [CGPoint] {
        let target = start.x > display.midX ? max(display.minX, start.x - 96) : min(display.maxX - 1, start.x + 96)
        return (1...8).map { step in
            CGPoint(x: start.x + (target - start.x) * CGFloat(step) / 8, y: start.y)
        }
    }

    private func swipe(from position: CGPoint, on display: CGRect, source: CGEventSource, frontPID: pid_t) {
        let start = ProcessInfo.processInfo.systemUptime
        let positions = Self.swipePositions(from: position, on: display)
        var next = 0
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            guard let self else { return }
            let hardwareIdle = self.secondsSinceLastEvent(.hidSystemState, Self.anyInput)
            // Our posted steps can reset the session clock. Use hardware activity to stop a swipe in progress.
            guard next > 0 || self.isIdle,
                  hardwareIdle.isFinite, hardwareIdle >= ProcessInfo.processInfo.systemUptime - start,
                  self.sessionAvailable, AXIsProcessTrusted(), NSApp.currentSystemPresentationOptions.isEmpty,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID,
                  !self.hasHeldButtonsOrModifiers else {
                self.stopSwipe()
                return
            }
            self.postMovement(to: positions[next], source: source)
            next += 1
            if next == positions.count { self.stopSwipe() }
        }
        swipeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func postMovement(to point: CGPoint, source: CGEventSource) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return }
        event.post(tap: .cghidEventTap)
        lastMovement = ProcessInfo.processInfo.systemUptime
    }

    private func stopSwipe() {
        swipeTimer?.invalidate()
        swipeTimer = nil
    }
    deinit { timer?.invalidate(); swipeTimer?.invalidate() }
}

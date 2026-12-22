import AppKit
import CoreGraphics

/// Global left-button + right-button → Command-C gesture.
/// The low-level tap is shared with toast side-button quick triggering.
final class CopyGestureManager {
    static let shared = CopyGestureManager()

    private static let syntheticLeftUpMagic: Int64 = 0x434F_5049_4544_01
    private static let syntheticEchoWindowSeconds: CFAbsoluteTime = 0.10

    private var listenerToken: UUID?
    private var state: CopyGestureStateMachine
    private var lastLeftClickCount: Int64 = 1
    private var syntheticLeftUpPostedAt: CFAbsoluteTime?

    var isRunning: Bool { listenerToken != nil }
    private(set) var lastDiagnostic = ""

    private init() {
        let immediateSystemAppCopy = UserDefaults.standard.bool(
            forKey: CopyGestureStateMachine.immediateSystemAppCopyKey
        )
        if #available(macOS 27.0, *) {
            state = CopyGestureStateMachine(
                isMacOS27OrLater: true,
                immediateSystemAppCopy: immediateSystemAppCopy
            )
        } else {
            state = CopyGestureStateMachine(
                isMacOS27OrLater: false,
                immediateSystemAppCopy: false
            )
        }
    }

    func setImmediateSystemAppCopy(_ enabled: Bool) {
        if #available(macOS 27.0, *) {
            state.setImmediateSystemAppCopy(enabled)
        }
    }

    func start() {
        if #available(macOS 27.0, *) {
            state.setImmediateSystemAppCopy(
                UserDefaults.standard.bool(
                    forKey: CopyGestureStateMachine.immediateSystemAppCopyKey
                )
            )
        }
        guard listenerToken == nil else {
            lastDiagnostic = String(localized: "已运行")
            return
        }
        tryStart(promptForAccessibility: true)
    }

    private func tryStart(promptForAccessibility: Bool) {
        listenerToken = GlobalMouseEventCoordinator.shared.addListener(
            promptForAccessibility: promptForAccessibility
        ) { [weak self] type, event in
            self?.handleEvent(type: type, event: event) ?? false
        }
        lastDiagnostic = GlobalMouseEventCoordinator.shared.lastDiagnostic

        if listenerToken == nil, promptForAccessibility {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.listenerToken == nil else { return }
                self.tryStart(promptForAccessibility: false)
                self.lastDiagnostic = GlobalMouseEventCoordinator.shared.lastDiagnostic
            }
        } else if listenerToken != nil {
            registerStateResetObservers()
        }
    }

    func stop() {
        GlobalMouseEventCoordinator.shared.removeListener(listenerToken)
        listenerToken = nil
        resetState()
        unregisterStateResetObservers()
        NSLog("Copied: gesture — stopped")
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
            break
        default:
            return false
        }

        if type == .leftMouseDown {
            lastLeftClickCount = max(1, event.getIntegerValueField(.mouseEventClickState))
            syntheticLeftUpPostedAt = nil
        }

        if type == .leftMouseUp {
            let userData = event.getIntegerValueField(.eventSourceUserData)
            if userData == Self.syntheticLeftUpMagic {
                syntheticLeftUpPostedAt = nil
                return false
            }
            if let postedAt = syntheticLeftUpPostedAt {
                let dt = CFAbsoluteTimeGetCurrent() - postedAt
                syntheticLeftUpPostedAt = nil
                if dt < Self.syntheticEchoWindowSeconds {
                    return false
                }
            }
        }

        let sourceApp = NSWorkspace.shared.frontmostApplication
        let decision = state.handle(
            type,
            frontmostPID: sourceApp?.processIdentifier,
            frontmostBundleIdentifier: sourceApp?.bundleIdentifier
        )

        if decision.synthesizeLeftUp {
            let location = event.location
            let clickCount = lastLeftClickCount
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.postSyntheticLeftMouseUp(at: location, clickCount: clickCount)
            }
            if let request = decision.request {
                scheduleCommandC(request, delayMs: 25)
            }
        } else if let request = decision.request {
            scheduleCommandC(request, delayMs: 15)
        }

        return decision.consume
    }

    private func postSyntheticLeftMouseUp(at location: CGPoint, clickCount: Int64) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: location,
            mouseButton: .left
        ) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: max(1, clickCount))
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticLeftUpMagic)
        syntheticLeftUpPostedAt = CFAbsoluteTimeGetCurrent()
        event.post(tap: .cghidEventTap)
    }

    private func scheduleCommandC(_ request: CopyGestureStateMachine.Request, delayMs: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
            guard let self, self.isRunning,
                  self.state.consume(
                    request,
                    frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                  ) else { return }
            self.simulateCommandC()
        }
    }

    private func simulateCommandC() {
        NotificationCenter.default.post(name: .copiedCopyRequested, object: nil)
        for descriptor in CopyGestureEventSequence.commandC {
            guard let event = CGEvent(
                keyboardEventSource: nil,
                virtualKey: descriptor.virtualKey,
                keyDown: descriptor.isKeyDown
            ) else { continue }
            event.flags = descriptor.flags
            event.post(tap: .cgSessionEventTap)
        }
    }

    private func registerStateResetObservers() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(resetState),
            name: NSApplication.didResignActiveNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(cancelPendingCopy),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(resetState),
            name: NSNotification.Name("com.apple.screenIsLocked"), object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(resetState),
            name: NSNotification.Name("com.apple.systemWillSleep"), object: nil
        )
    }

    private func unregisterStateResetObservers() {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func cancelPendingCopy() {
        state.cancelPendingCopy()
    }

    @objc private func resetState() {
        syntheticLeftUpPostedAt = nil
        state.reset()
    }
}

import CoreGraphics

struct CopyGestureStateMachine {
    static let immediateSystemAppCopyKey = "copyGestureImmediateSystemAppCopy"

    struct Request: Equatable {
        let generation: Int
        let targetPID: Int32
    }

    struct Decision: Equatable {
        let consume: Bool
        let synthesizeLeftUp: Bool
        let request: Request?
    }

    private let isMacOS27OrLater: Bool
    private var immediateSystemAppCopy: Bool
    private var isLeftPressed = false
    private var gestureFired = false
    private var swallowPhysicalLeftUp = false
    private var swallowPhantomRightDown = false
    private var pendingCopy: Request?
    private var generation = 0

    init(isMacOS27OrLater: Bool, immediateSystemAppCopy: Bool = false) {
        self.isMacOS27OrLater = isMacOS27OrLater
        self.immediateSystemAppCopy = immediateSystemAppCopy
    }

    mutating func setImmediateSystemAppCopy(_ enabled: Bool) {
        guard immediateSystemAppCopy != enabled else { return }
        immediateSystemAppCopy = enabled
        cancelPendingCopy()
    }

    mutating func handle(
        _ type: CGEventType,
        frontmostPID: Int32?,
        frontmostBundleIdentifier: String?
    ) -> Decision {
        switch type {
        case .leftMouseDown:
            reset()
            isLeftPressed = true
            return Decision(consume: false, synthesizeLeftUp: false, request: nil)
        case .leftMouseUp:
            let shouldConsume = swallowPhysicalLeftUp
            swallowPhysicalLeftUp = false
            swallowPhantomRightDown = false
            isLeftPressed = false
            gestureFired = false
            guard let request = pendingCopy else {
                return Decision(consume: shouldConsume, synthesizeLeftUp: false, request: nil)
            }
            pendingCopy = nil
            guard request.targetPID == frontmostPID else {
                cancelPendingCopy()
                return Decision(consume: false, synthesizeLeftUp: false, request: nil)
            }
            return Decision(consume: false, synthesizeLeftUp: false, request: request)
        case .rightMouseDown:
            // After posting a synthetic HID leftMouseUp while the physical right
            // button is still held, WindowServer emits one phantom rightMouseDown
            // right before the physical rightMouseUp. Swallow that single phantom
            // event so no context menu opens, while leaving rightMouseUp untouched.
            if swallowPhantomRightDown {
                swallowPhantomRightDown = false
                return Decision(consume: true, synthesizeLeftUp: false, request: nil)
            }
            guard isLeftPressed, !gestureFired else {
                return Decision(consume: false, synthesizeLeftUp: false, request: nil)
            }
            gestureFired = true
            guard let pid = frontmostPID else {
                return Decision(consume: true, synthesizeLeftUp: false, request: nil)
            }
            let request = Request(generation: generation, targetPID: pid)
            let isMacOS27SystemApp = isMacOS27OrLater
                && frontmostBundleIdentifier?.hasPrefix("com.apple.") == true
            if isMacOS27SystemApp {
                if immediateSystemAppCopy {
                    swallowPhysicalLeftUp = true
                    swallowPhantomRightDown = true
                    return Decision(consume: true, synthesizeLeftUp: true, request: request)
                }
                pendingCopy = request
                return Decision(consume: true, synthesizeLeftUp: false, request: nil)
            }
            return Decision(consume: true, synthesizeLeftUp: false, request: request)
        case .rightMouseUp:
            // Never swallow rightMouseUp: WindowServer relies on it to clear
            // the right-button pressed bit.
            if swallowPhantomRightDown {
                swallowPhantomRightDown = false
                isLeftPressed = false
                gestureFired = false
                return Decision(consume: false, synthesizeLeftUp: false, request: nil)
            }
            if gestureFired {
                if swallowPhysicalLeftUp {
                    isLeftPressed = false
                    gestureFired = false
                }
                return Decision(consume: false, synthesizeLeftUp: false, request: nil)
            }
            guard isLeftPressed else {
                return Decision(consume: false, synthesizeLeftUp: false, request: nil)
            }
            gestureFired = true
            guard let pid = frontmostPID else {
                return Decision(consume: false, synthesizeLeftUp: false, request: nil)
            }
            let request = Request(generation: generation, targetPID: pid)
            let isMacOS27SystemApp = isMacOS27OrLater
                && frontmostBundleIdentifier?.hasPrefix("com.apple.") == true
            if isMacOS27SystemApp {
                if immediateSystemAppCopy {
                    swallowPhysicalLeftUp = true
                    isLeftPressed = false
                    gestureFired = false
                    return Decision(consume: false, synthesizeLeftUp: true, request: request)
                }
                pendingCopy = request
                return Decision(consume: false, synthesizeLeftUp: false, request: nil)
            }
            return Decision(consume: false, synthesizeLeftUp: false, request: request)
        default:
            return Decision(consume: false, synthesizeLeftUp: false, request: nil)
        }
    }

    mutating func consume(_ request: Request, frontmostPID: Int32?) -> Bool {
        guard request.generation == generation else { return false }
        cancelPendingCopy()
        return request.targetPID == frontmostPID
    }

    mutating func cancelPendingCopy() {
        pendingCopy = nil
        generation += 1
    }

    mutating func reset() {
        cancelPendingCopy()
        isLeftPressed = false
        gestureFired = false
        swallowPhysicalLeftUp = false
        swallowPhantomRightDown = false
    }
}

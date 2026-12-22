import CoreGraphics
import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private let sourcePID: Int32 = 101
private let otherPID: Int32 = 202

private extension CopyGestureStateMachine {
    mutating func handle(
        _ type: CGEventType,
        frontmostPID: Int32?
    ) -> Decision {
        handle(type, frontmostPID: frontmostPID, frontmostBundleIdentifier: "com.apple.finder")
    }
}

private func conservativeReleasedRequest(
    _ state: inout CopyGestureStateMachine
) -> CopyGestureStateMachine.Request {
    _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
    _ = state.handle(.rightMouseDown, frontmostPID: sourcePID)
    return state.handle(.leftMouseUp, frontmostPID: sourcePID).request!
}

@main
struct CopyGestureStateMachineTests {
    static func main() {
        // Default conservative mode on macOS 27+ Apple system apps
        defaultConservativeModeWaitsForReleaseAndConsumesOnlyOnce()
        defaultConservativeModeRightUpFallbackWaitsForRelease()
        defaultConservativeModeConsecutiveGesturesUseTheirOwnSourceTiming()
        defaultConservativeModeTimingIsBoundWhenRecognized()
        defaultConservativeModeNextLeftDownAndResetInvalidatePendingAndScheduled()
        defaultConservativeModeApplicationSwitchAndTargetMatch()
        defaultConservativeModeSourceActivationPreservesLeftPress()

        // Opt-in immediate mode on macOS 27+ Apple system apps
        immediateModeSynthesizesLeftUpAndSwallowsPhantomRightDownAndPhysicalLeftUp()
        immediateModeFastPhysicalReleaseBeforeSendStillAllowsCopy()
        immediateModeRightUpFallbackSynthesizesLeftUpWithoutPhantomSwallow()
        immediateModeConsecutiveGesturesUseTheirOwnStrategy()
        immediateModeStrategyIsBoundWhenRecognized()
        immediateModeNextLeftDownResetAndAppSwitch()

        // Mode toggling & shared invariants
        togglingImmediateModeSwitchesBehaviorAndCancelsPendingWork()
        thirdPartyCopiesBeforeLeftReleaseInBothModes()
        olderSystemsNeverWaitOrSynthesizeLeftUp()
        leftReleaseBeforeRightDoesNotTrigger()
        missingTargetDoesNotRequestCopy()

        print("CopyGestureStateMachineTests passed")
    }

    // MARK: - Default Conservative Mode

    private static func defaultConservativeModeWaitsForReleaseAndConsumesOnlyOnce() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true)
        let leftDown = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        expect(!leftDown.consume && !leftDown.synthesizeLeftUp && leftDown.request == nil,
               "left down passes through")
        let rightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(rightDown.consume && !rightDown.synthesizeLeftUp && rightDown.request == nil,
               "default conservative mode swallows right down and waits for left release")
        for event: CGEventType in [.rightMouseDown, .rightMouseUp, .rightMouseUp] {
            let repeated = state.handle(event, frontmostPID: sourcePID)
            expect(!repeated.consume && !repeated.synthesizeLeftUp && repeated.request == nil,
                   "repeated right events cannot schedule another copy")
        }
        let leftUp = state.handle(.leftMouseUp, frontmostPID: sourcePID)
        expect(!leftUp.consume && !leftUp.synthesizeLeftUp,
               "real left up passes through to source app before delayed copy")
        expect(leftUp.request?.targetPID == sourcePID, "left up emits the original target request")
        expect(state.handle(.leftMouseUp, frontmostPID: sourcePID).request == nil,
               "duplicate left up cannot emit another request")
        expect(state.consume(leftUp.request!, frontmostPID: sourcePID), "released request can send")
        expect(!state.consume(leftUp.request!, frontmostPID: sourcePID), "request sends at most once")
    }

    private static func defaultConservativeModeRightUpFallbackWaitsForRelease() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        let fallback = state.handle(.rightMouseUp, frontmostPID: sourcePID)
        expect(!fallback.consume && !fallback.synthesizeLeftUp && fallback.request == nil,
               "conservative right up fallback waits for left release")
        expect(state.handle(.rightMouseUp, frontmostPID: sourcePID).request == nil,
               "repeated fallback remains pending")
        let request = state.handle(.leftMouseUp, frontmostPID: sourcePID).request
        expect(request != nil, "right up fallback emits on left release")
        expect(state.consume(request!, frontmostPID: sourcePID), "fallback sends once")
    }

    private static func defaultConservativeModeConsecutiveGesturesUseTheirOwnSourceTiming() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true)
        let sources: [(String?, Bool)] = [
            ("com.apple.finder", true),
            ("com.google.Chrome", false),
            ("com.apple.TextEdit", true),
            ("com.todoist.mac.Todoist", false),
            ("com.apple.Safari", true),
            (nil, false),
            ("", false),
            ("com.applelike.editor", false)
        ]
        for (bundle, waitsForRelease) in sources {
            _ = state.handle(.leftMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
            let down = state.handle(.rightMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
            expect(down.consume && !down.synthesizeLeftUp, "recognized right down is swallowed without synthetic left up")
            expect((down.request == nil) == waitsForRelease, "source determines timing: \(bundle ?? "nil")")
            if let request = down.request {
                expect(state.consume(request, frontmostPID: sourcePID), "immediate copy sends while left is held")
            }
            let up = state.handle(.leftMouseUp, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
            expect(!up.consume && (up.request != nil) == waitsForRelease,
                   "left up passes through and emits only waiting source copy")
            if let request = up.request {
                expect(state.consume(request, frontmostPID: sourcePID), "system source sends after release")
            }
        }
    }

    private static func defaultConservativeModeTimingIsBoundWhenRecognized() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true)
        _ = state.handle(.leftMouseDown, frontmostPID: otherPID, frontmostBundleIdentifier: "com.apple.finder")
        state.cancelPendingCopy()
        let thirdParty = state.handle(.rightMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: "com.google.Chrome")
        expect(thirdParty.request != nil && !thirdParty.synthesizeLeftUp,
               "source activated before recognition selects its own immediate timing")
        expect(state.consume(thirdParty.request!, frontmostPID: sourcePID), "recognized third party sends immediately")

        _ = state.handle(.leftMouseDown, frontmostPID: otherPID, frontmostBundleIdentifier: "com.google.Chrome")
        state.cancelPendingCopy()
        let system = state.handle(.rightMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: "com.apple.TextEdit")
        expect(system.request == nil && !system.synthesizeLeftUp, "system source selects waiting timing")
        let release = state.handle(.leftMouseUp, frontmostPID: sourcePID, frontmostBundleIdentifier: nil)
        expect(release.request != nil, "later unavailable bundle metadata cannot change recognized waiting timing")
        expect(state.consume(release.request!, frontmostPID: sourcePID), "original target remains bound")
    }

    private static func defaultConservativeModeNextLeftDownAndResetInvalidatePendingAndScheduled() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        _ = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        expect(state.handle(.leftMouseUp, frontmostPID: sourcePID).request == nil,
               "new left down drops prior waiting request")

        let scheduled = conservativeReleasedRequest(&state)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        expect(!state.consume(scheduled, frontmostPID: sourcePID), "new press invalidates delayed send")

        _ = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        state.reset()
        expect(state.handle(.leftMouseUp, frontmostPID: sourcePID).request == nil,
               "reset removes waiting copy")
        expect(state.handle(.rightMouseUp, frontmostPID: sourcePID).request == nil,
               "reset clears left press so a late fallback cannot fire")
        let scheduled2 = conservativeReleasedRequest(&state)
        state.reset()
        expect(!state.consume(scheduled2, frontmostPID: sourcePID), "reset invalidates scheduled copy")
    }

    private static func defaultConservativeModeApplicationSwitchAndTargetMatch() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        _ = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        state.cancelPendingCopy()
        expect(state.handle(.rightMouseUp, frontmostPID: otherPID).request == nil,
               "activation cancellation cannot create a new right up fallback")
        state.cancelPendingCopy()
        expect(state.handle(.leftMouseUp, frontmostPID: sourcePID).request == nil,
               "switching away and back cancels waiting copy")

        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        _ = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(state.handle(.leftMouseUp, frontmostPID: otherPID).request == nil,
               "release in a different app cannot schedule copy")

        let scheduled = conservativeReleasedRequest(&state)
        expect(!state.consume(scheduled, frontmostPID: otherPID), "target is checked immediately before send")
        expect(!state.consume(scheduled, frontmostPID: sourcePID), "target mismatch invalidates request permanently")
    }

    private static func defaultConservativeModeSourceActivationPreservesLeftPress() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true)
        _ = state.handle(.leftMouseDown, frontmostPID: otherPID)
        state.cancelPendingCopy()
        let rightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(rightDown.consume && !rightDown.synthesizeLeftUp,
               "activating the clicked source app preserves initial left down")
        let request = state.handle(.leftMouseUp, frontmostPID: sourcePID).request
        expect(request != nil && state.consume(request!, frontmostPID: sourcePID),
               "selection gesture survives source activation before right down")
    }

    // MARK: - Opt-in Immediate Mode

    private static func immediateModeSynthesizesLeftUpAndSwallowsPhantomRightDownAndPhysicalLeftUp() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true, immediateSystemAppCopy: true)
        let leftDown = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        expect(!leftDown.consume && !leftDown.synthesizeLeftUp && leftDown.request == nil,
               "left down passes through")
        let rightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(rightDown.consume && rightDown.synthesizeLeftUp && rightDown.request != nil,
               "immediate mode swallows right down, synthesizes left up, and schedules copy")
        expect(state.consume(rightDown.request!, frontmostPID: sourcePID),
               "immediate copy sends while physical left is still held")
        expect(!state.consume(rightDown.request!, frontmostPID: sourcePID),
               "request sends at most once")
        let phantomRightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(phantomRightDown.consume && !phantomRightDown.synthesizeLeftUp && phantomRightDown.request == nil,
               "single phantom rightMouseDown after HID synthetic leftUp is swallowed")
        let pairedRightUp = state.handle(.rightMouseUp, frontmostPID: sourcePID)
        expect(!pairedRightUp.consume && !pairedRightUp.synthesizeLeftUp && pairedRightUp.request == nil,
               "right up always passes through so WindowServer clears right-button state")
        let nextNormalRightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(!nextNormalRightDown.consume && nextNormalRightDown.request == nil,
               "subsequent standalone right click passes through normally")
        let physicalLeftUp = state.handle(.leftMouseUp, frontmostPID: sourcePID)
        expect(physicalLeftUp.consume && !physicalLeftUp.synthesizeLeftUp && physicalLeftUp.request == nil,
               "physical left up after synthetic left up is swallowed once")
        let extraLeftUp = state.handle(.leftMouseUp, frontmostPID: sourcePID)
        expect(!extraLeftUp.consume && extraLeftUp.request == nil,
               "duplicate left up is not swallowed")
    }

    private static func immediateModeFastPhysicalReleaseBeforeSendStillAllowsCopy() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true, immediateSystemAppCopy: true)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        let rightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        let physicalLeftUp = state.handle(.leftMouseUp, frontmostPID: sourcePID)
        expect(physicalLeftUp.consume && physicalLeftUp.request == nil,
               "fast physical left up is still swallowed")
        expect(state.consume(rightDown.request!, frontmostPID: sourcePID),
               "scheduled copy still sends after fast physical left release")
    }

    private static func immediateModeRightUpFallbackSynthesizesLeftUpWithoutPhantomSwallow() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true, immediateSystemAppCopy: true)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        let fallback = state.handle(.rightMouseUp, frontmostPID: sourcePID)
        expect(!fallback.consume && fallback.synthesizeLeftUp && fallback.request != nil,
               "when WindowServer drops rightDown, immediate rightUp fallback synthesizes left up and copies immediately")
        expect(state.consume(fallback.request!, frontmostPID: sourcePID), "fallback sends once")
        let nextRightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(!nextRightDown.consume && nextRightDown.request == nil,
               "rightUp fallback does not arm phantom rightDown swallow")
        expect(state.handle(.leftMouseUp, frontmostPID: sourcePID).consume,
               "physical left up after right-up fallback is swallowed once")
    }

    private static func immediateModeConsecutiveGesturesUseTheirOwnStrategy() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true, immediateSystemAppCopy: true)
        let sources: [(String?, Bool)] = [
            ("com.apple.finder", true),
            ("com.google.Chrome", false),
            ("com.apple.TextEdit", true),
            ("com.todoist.mac.Todoist", false),
            ("com.apple.Safari", true),
            (nil, false),
            ("", false),
            ("com.applelike.editor", false)
        ]
        for (bundle, shouldSynthesize) in sources {
            _ = state.handle(.leftMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
            let down = state.handle(.rightMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
            expect(down.consume && down.request != nil, "each recognized right down schedules copy")
            expect(down.synthesizeLeftUp == shouldSynthesize,
                   "source determines synthetic left up: \(bundle ?? "nil")")
            expect(state.consume(down.request!, frontmostPID: sourcePID), "copy sends immediately")
            let rightUp = state.handle(.rightMouseUp, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
            expect(!rightUp.consume, "right up is never swallowed")
            let leftUp = state.handle(.leftMouseUp, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
            expect(leftUp.consume == shouldSynthesize, "physical left up swallowed iff synthesized")
        }
    }

    private static func immediateModeStrategyIsBoundWhenRecognized() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true, immediateSystemAppCopy: true)
        _ = state.handle(.leftMouseDown, frontmostPID: otherPID, frontmostBundleIdentifier: "com.apple.finder")
        state.cancelPendingCopy()
        let thirdParty = state.handle(.rightMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: "com.google.Chrome")
        expect(!thirdParty.synthesizeLeftUp && thirdParty.request != nil,
               "source activated before recognition selects third-party immediate path")
        expect(state.consume(thirdParty.request!, frontmostPID: sourcePID), "third party copies")
        expect(!state.handle(.leftMouseUp, frontmostPID: sourcePID, frontmostBundleIdentifier: nil).consume,
               "third-party left up passes through")

        _ = state.handle(.leftMouseDown, frontmostPID: otherPID, frontmostBundleIdentifier: "com.google.Chrome")
        state.cancelPendingCopy()
        let system = state.handle(.rightMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: "com.apple.TextEdit")
        expect(system.synthesizeLeftUp && system.request != nil,
               "system source activated before recognition synthesizes left up")
        expect(state.consume(system.request!, frontmostPID: sourcePID), "system app copies")
        expect(state.handle(.leftMouseUp, frontmostPID: sourcePID, frontmostBundleIdentifier: nil).consume,
               "later unavailable bundle metadata cannot clear physical left up swallow")
    }

    private static func immediateModeNextLeftDownResetAndAppSwitch() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true, immediateSystemAppCopy: true)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        let scheduled = state.handle(.rightMouseDown, frontmostPID: sourcePID).request!
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        expect(!state.consume(scheduled, frontmostPID: sourcePID), "new press invalidates delayed send")
        expect(!state.handle(.leftMouseUp, frontmostPID: sourcePID).consume,
               "new left press does not inherit previous swallow")

        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        let scheduled2 = state.handle(.rightMouseDown, frontmostPID: sourcePID).request!
        state.reset()
        expect(!state.consume(scheduled2, frontmostPID: sourcePID), "reset invalidates scheduled copy")
        expect(!state.handle(.rightMouseDown, frontmostPID: sourcePID).consume, "reset clears phantom rightDown swallow")
        expect(!state.handle(.leftMouseUp, frontmostPID: sourcePID).consume, "reset clears left up swallow")

        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        let scheduled3 = state.handle(.rightMouseDown, frontmostPID: sourcePID).request!
        state.cancelPendingCopy()
        expect(!state.consume(scheduled3, frontmostPID: sourcePID), "app switch cancels scheduled copy")
        expect(state.handle(.rightMouseDown, frontmostPID: otherPID).consume,
               "phantom right down is still swallowed once after app switch")
        expect(!state.handle(.rightMouseUp, frontmostPID: otherPID).consume,
               "right up passes through after app switch")
        expect(state.handle(.leftMouseUp, frontmostPID: otherPID).consume,
               "trailing physical left up is still swallowed after app switch")
    }

    // MARK: - Mode Toggling & Shared Invariants

    private static func togglingImmediateModeSwitchesBehaviorAndCancelsPendingWork() {
        var state = CopyGestureStateMachine(isMacOS27OrLater: true)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        _ = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        // Turning immediate mode on while a conservative copy is pending cancels the stale pending copy.
        state.setImmediateSystemAppCopy(true)
        expect(state.handle(.leftMouseUp, frontmostPID: sourcePID).request == nil,
               "changing mode cancels prior waiting copy")

        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        let immediate = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(immediate.synthesizeLeftUp && immediate.request != nil,
               "next gesture uses newly enabled immediate mode")
        expect(state.consume(immediate.request!, frontmostPID: sourcePID), "immediate copy sends")
        _ = state.handle(.rightMouseUp, frontmostPID: sourcePID)
        _ = state.handle(.leftMouseUp, frontmostPID: sourcePID)

        state.setImmediateSystemAppCopy(false)
        _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
        let conservative = state.handle(.rightMouseDown, frontmostPID: sourcePID)
        expect(conservative.consume && !conservative.synthesizeLeftUp && conservative.request == nil,
               "disabling immediate mode returns to conservative release-to-copy behavior")
        let release = state.handle(.leftMouseUp, frontmostPID: sourcePID)
        expect(!release.consume && release.request != nil, "conservative mode emits on real left release")
        expect(state.consume(release.request!, frontmostPID: sourcePID), "conservative request sends")
    }

    private static func thirdPartyCopiesBeforeLeftReleaseInBothModes() {
        for immediate in [false, true] {
            var state = CopyGestureStateMachine(
                isMacOS27OrLater: true,
                immediateSystemAppCopy: immediate
            )
            _ = state.handle(.leftMouseDown, frontmostPID: sourcePID,
                             frontmostBundleIdentifier: "com.google.Chrome")
            let rightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID,
                                         frontmostBundleIdentifier: "com.google.Chrome")
            expect(rightDown.consume && !rightDown.synthesizeLeftUp && rightDown.request != nil,
                   "third-party Chrome always copies immediately without synthesizing left up")
            expect(state.consume(rightDown.request!, frontmostPID: sourcePID),
                   "third-party request sends while left is still held")
            expect(!state.handle(.rightMouseUp, frontmostPID: sourcePID,
                                 frontmostBundleIdentifier: "com.google.Chrome").consume,
                   "third-party right up passes through")
            expect(!state.handle(.leftMouseUp, frontmostPID: sourcePID,
                                 frontmostBundleIdentifier: "com.google.Chrome").consume,
                   "third-party physical left up passes through")
        }
    }

    private static func olderSystemsNeverWaitOrSynthesizeLeftUp() {
        for immediate in [false, true] {
            for bundle: String? in ["com.apple.finder", "com.google.Chrome", nil] {
                var state = CopyGestureStateMachine(
                    isMacOS27OrLater: false,
                    immediateSystemAppCopy: immediate
                )
                _ = state.handle(.leftMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
                let rightDown = state.handle(.rightMouseDown, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle)
                expect(rightDown.consume && !rightDown.synthesizeLeftUp && rightDown.request != nil,
                       "older systems never wait or synthesize left up")
                expect(state.consume(rightDown.request!, frontmostPID: sourcePID), "older source copies")
                expect(!state.handle(.leftMouseUp, frontmostPID: sourcePID, frontmostBundleIdentifier: bundle).consume,
                       "older systems pass through left up")
            }
        }
    }

    private static func leftReleaseBeforeRightDoesNotTrigger() {
        for immediate in [false, true] {
            var state = CopyGestureStateMachine(
                isMacOS27OrLater: true,
                immediateSystemAppCopy: immediate
            )
            _ = state.handle(.leftMouseDown, frontmostPID: sourcePID)
            _ = state.handle(.leftMouseUp, frontmostPID: sourcePID)
            for event: CGEventType in [.rightMouseDown, .rightMouseUp] {
                let result = state.handle(event, frontmostPID: sourcePID)
                expect(!result.consume && !result.synthesizeLeftUp && result.request == nil,
                       "right events after left release do not trigger")
            }
        }
    }

    private static func missingTargetDoesNotRequestCopy() {
        for immediate in [false, true] {
            var state = CopyGestureStateMachine(
                isMacOS27OrLater: true,
                immediateSystemAppCopy: immediate
            )
            _ = state.handle(.leftMouseDown, frontmostPID: nil)
            let rightDown = state.handle(.rightMouseDown, frontmostPID: nil)
            expect(rightDown.consume && !rightDown.synthesizeLeftUp && rightDown.request == nil,
                   "unidentified target does not synthesize left up or request copy")
            expect(!state.handle(.leftMouseUp, frontmostPID: sourcePID).consume,
                   "unidentified target does not swallow left up")
            expect(state.handle(.leftMouseUp, frontmostPID: sourcePID).request == nil,
                   "later front app cannot acquire unidentified target's request")
        }
    }
}

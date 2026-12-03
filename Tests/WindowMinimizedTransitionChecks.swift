import AppKit
import ApplicationServices
import DualDockCore

/// The actual transition policy with a virtual clock and native-state sequence.
/// No Accessibility calls, application launches or real window actions occur.
@main
struct WindowMinimizedTransitionChecks {
    static func main() {
        var checks = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { failures.append(message) }
        }
        final class Fixture {
            var time: TimeInterval = 0
            var current = true
            var exists = true
            var pressCount = 0
            var capabilityCount = 0
            var setCount = 0
            var reads = 0
            var states: [Bool?] = []
            var afterRead: (() -> Void)?

            func validate() -> DockWindowActionOutcome? {
                !current ? .superseded : (!exists ? .missing : nil)
            }

            func confirm(_ desired: Bool) -> DockWindowActionOutcome {
                WindowMinimizedTransition.confirm(desired, deadline: 1,
                    isCurrent: { self.current }, exists: { self.exists }, read: {
                        self.reads += 1
                        let value = self.states.isEmpty ? nil : self.states.removeFirst()
                        self.afterRead?()
                        return value
                    }, now: { self.time }, pause: { self.time += 0.1 })
            }

            func run(desired: Bool = true, press: AXError? = .cannotComplete,
                     setter: AXError = .cannotComplete) -> DockWindowActionOutcome {
                let nativePress: (() -> AXError)? = press.map { result in
                    { self.pressCount += 1; return result }
                }
                return WindowMinimizedTransition.perform(press: nativePress, canSet: {
                    self.capabilityCount += 1
                    return .success
                }, set: {
                    self.setCount += 1
                    return setter
                }, validate: validate, confirm: { self.confirm(desired) })
            }
        }

        // App activation and a readable AX focus are both possible while
        // another process still covers this content window.
        let targetFrame = CGRect(x: 100, y: 80, width: 800, height: 600)
        func row(_ id: UInt32, _ pid: Int32, _ frame: CGRect = CGRect(x: 100, y: 80, width: 800, height: 600), layer: Int = 0,
                 alpha: Double = 1, visible: Bool = true) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
             kCGWindowIsOnscreen as String: visible, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        let target = row(310, 40)
        let mainExecutable = URL(fileURLWithPath: "/Applications/Example.app/Contents/MacOS/Example")
        let helper = mainExecutable.deletingLastPathComponent().appendingPathComponent("player")
        func worker(_ executable: URL?, regular: Bool = false, id: String? = nil) -> Bool {
            VerifiedWindowActivation.isIncidentalWorker(regular: regular, bundleID: id, ownerID: "com.example.app",
                executable: executable, ownerExecutable: mainExecutable)
        }
        check(worker(helper), "A background worker reported at the app's bundle URL blocked reopen")
        check(!worker(mainExecutable) && !worker(helper, regular: true) && !worker(nil)
              && !worker(helper, id: "com.example.app"), "A second or unresolved app instance was ignored")
        let covering = row(312, 50)
        let sibling = row(311, 40)
        let separateDisplay = row(313, 50, targetFrame.offsetBy(dx: 2000, dy: 0))
        let utility = row(314, 40, layer: 3)
        let transparent = row(315, 50, alpha: 0)
        let tiny = row(316, 50, CGRect(x: 150, y: 150, width: 20, height: 10))
        let orderedOut = row(317, 40, visible: false)
        func exposed(_ rows: [[String: Any]]) -> Bool {
            VerifiedWindowActivation.isExposed(windowID:310, pid:40, in:rows)
        }
        check(!exposed([covering,target]), "An overlapping foreign window above the target was accepted")
        check(exposed([target,covering]), "A window below the target incorrectly counted as covering it")
        check(exposed([separateDisplay,utility,transparent,tiny,orderedOut,target]),
              "Another display or a non-content surface suppressed a valid target")
        check(!exposed([sibling,target]), "A different active document of the same app was mistaken for the requested window")
        check(!exposed([row(310, 50)]) && !exposed([row(310, 40, alpha: 0)]) &&
              !exposed([row(310, 40, visible: false)]), "Wrong owner, transparent or ordered-out target returned success")
        check(VerifiedWindowActivation.isSoleVisibleContent(windowID:310,pid:40,in:[covering,utility,target,orderedOut]),
              "Helper or ordered-out window prevented safe single-content recovery")
        check(!VerifiedWindowActivation.isSoleVisibleContent(windowID:310,pid:40,in:[target,sibling]) &&
              !VerifiedWindowActivation.isSoleVisibleContent(windowID:310,pid:40,in:[covering]),
              "Reopen was permitted for an ambiguous or absent target")

        let overlay = row(320, 40)
        let confirmed: Set<CGWindowID> = [320]
        func exposedWithCompanion(_ rows: [[String: Any]]) -> Bool {
            VerifiedWindowActivation.isExposed(windowID: 310, pid: 40, in: rows, companions: confirmed)
        }
        check(VerifiedWindowActivation.possibleCompanions(windowID: 310, pid: 40,
                  in: [overlay, sibling, covering, utility, target]) == [311, 320],
              "Only same-process coincident content rows should be nominated")
        check(!exposed([overlay, target]) && exposedWithCompanion([overlay, target]),
              "Only a positively identified companion may be ignored")
        check(!exposedWithCompanion([overlay, sibling, target]), "A second standard window at identical bounds was ignored")
        check(!exposedWithCompanion([covering, overlay, target]), "The real foreground window was ignored")
        check(!exposedWithCompanion([row(320, 50), target]), "A different process reused companion evidence")
        check(!exposedWithCompanion([row(320, 40, targetFrame.offsetBy(dx: 2, dy: 0)), target]),
              "A moved helper reused evidence from an outdated frame")
        check(VerifiedWindowActivation.isSoleVisibleContent(windowID: 310, pid: 40, in: [covering, overlay, target],
                                                           companions: confirmed),
              "A confirmed companion disabled exact single-document recovery")
        check(!VerifiedWindowActivation.isSoleVisibleContent(windowID: 310, pid: 40, in: [overlay, target, sibling],
                                                            companions: confirmed),
              "A genuine second document was hidden from single-document recovery")

        let knownLayers: [CGWindowID: Int] = [69: 0, 113: 3, 115: 0]
        let panelLevel = WindowCompanionInspector.primaryPanelLevel
        let raisedPanel = row(310, 40, layer: panelLevel)
        check(!exposed([raisedPanel]),
              "A normal window's identity cannot be silently reused by a floating panel")
        check(VerifiedWindowActivation.isExposed(windowID: 310, pid: 40, in: [raisedPanel], targetLayer: panelLevel),
              "An independently verified primary panel should be exposable at its actual level")
        check(!VerifiedWindowActivation.isExposed(windowID: 310, pid: 40, in: [row(320, 50, layer: panelLevel), raisedPanel], targetLayer: panelLevel),
              "An overlapping window at the same panel level still obscures the target")
        check(!VerifiedWindowActivation.isExposed(windowID: 310, pid: 40, in: [target], targetLayer: panelLevel),
              "Checking the panel's former level cannot verify a restore across levels")
        check(!WindowInteractionBackend.eligibleContentWindow(id: 113, knownLayers: knownLayers),
              "A floating AXStandardWindow displaced the app's ordered-out content")
        check(WindowInteractionBackend.eligibleContentWindow(id: 69, knownLayers: knownLayers),
              "A normal content window was rejected")
        check(WindowInteractionBackend.eligibleContentWindow(id: 199, knownLayers: knownLayers),
              "A minimized or other-Space AX window absent from CG was rejected")

        let delayedPress = Fixture()
        delayedPress.states = [false, nil, nil, true]
        check(delayedPress.run() == .performed, "timed-out press did not confirm later native minimized state")
        check(delayedPress.pressCount == 1 && delayedPress.capabilityCount == 0 && delayedPress.setCount == 0,
              "uncertain press dispatched a redundant capability query or attribute mutation")
        check(delayedPress.reads == 4 && delayedPress.time >= 0.3,
              "press timeout was reported successful without waiting for native state")

        let noCompletion = Fixture()
        check(noCompletion.run() == .failed, "unconfirmed press timeout was reported successful")
        check(noCompletion.time >= 1 && noCompletion.time < 1.2, "uncertain request did not use a bounded confirmation deadline")
        check(noCompletion.setCount == 0, "unconfirmed press timeout retried the mutation")

        let unsupportedPress = Fixture()
        unsupportedPress.states = [false, nil, true]
        check(unsupportedPress.run(press: .actionUnsupported) == .performed,
              "definitely unsupported press did not confirm uncertain attribute fallback")
        check(unsupportedPress.pressCount == 1 && unsupportedPress.setCount == 1,
              "unsupported press did not issue exactly one attribute fallback")

        let restore = Fixture()
        restore.states = [true, nil, false]
        check(restore.run(desired: false, press: nil) == .performed, "restore setter timeout did not confirm restored state")
        check(restore.pressCount == 0 && restore.setCount == 1 && restore.reads == 3,
              "restore confirmation repeated or omitted its native mutation")

        let cancelled = Fixture()
        cancelled.states = [false]
        cancelled.afterRead = { cancelled.current = false }
        check(cancelled.run() == .superseded, "cancellation during uncertain state confirmation was not respected")
        check(cancelled.setCount == 0 && cancelled.reads == 1, "canceled confirmation dispatched another mutation or read")

        let cancelledDuringFinalRead = Fixture()
        cancelledDuringFinalRead.states = [true]
        cancelledDuringFinalRead.afterRead = { cancelledDuringFinalRead.current = false }
        check(cancelledDuringFinalRead.run(press: .success) == .superseded,
              "cancellation during the final native read was reported as performed")

        let closed = Fixture()
        closed.states = [false]
        closed.afterRead = { closed.exists = false }
        check(closed.run() == .missing, "lost process/window identity did not abort uncertain confirmation")
        check(closed.setCount == 0 && closed.reads == 1, "closed target caused a fallback or another read")

        let closedDuringFinalRead = Fixture()
        closedDuringFinalRead.states = [true]
        closedDuringFinalRead.afterRead = { closedDuringFinalRead.exists = false }
        check(closedDuringFinalRead.run(press: .success) == .missing,
              "identity loss during the final native read was reported as performed")

        let invalidElement = Fixture()
        check(invalidElement.run(press: .invalidUIElement) == .missing, "invalid AX element was treated as an unsupported action")
        check(invalidElement.setCount == 0 && invalidElement.reads == 0, "invalid AX element was mutated again")

        let accepted = Fixture()
        accepted.states = [false, true]
        check(accepted.run(press: .success) == .performed, "successful press no longer confirms native state")
        check(accepted.setCount == 0 && accepted.reads == 2, "successful press used redundant attribute fallback")

        let stoppedBeforeWrite = Fixture()
        var staleWrites = 0
        let stoppedResult = WindowMinimizedTransition.perform(canSet: {
            stoppedBeforeWrite.exists = false
            return .success
        }, set: { staleWrites += 1; return .success }, validate: stoppedBeforeWrite.validate,
            confirm: { stoppedBeforeWrite.confirm(true) })
        check(stoppedResult == .missing && staleWrites == 0,
              "target disappearance during capability query still dispatched attribute mutation")

        let unsupportedAttribute = Fixture()
        check(unsupportedAttribute.run(press: nil, setter: .attributeUnsupported) == .unsupported,
              "definitively unsupported attribute was not reported accurately")

        print("Window minimized transition: \(checks) checks, \(failures.count) failures; injected native results and virtual time only")
        failures.forEach { print("FAIL: \($0)") }
        if !failures.isEmpty { exit(1) }
    }
}

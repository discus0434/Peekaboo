import ApplicationServices
import CoreGraphics
import os
import Testing
@testable import PeekabooAutomationKit

@MainActor
struct MoltInputGuardTests {
    @MainActor
    private final class Focus {
        var id: CGWindowID
        init(_ id: CGWindowID) {
            self.id = id
        }
    }

    @Test
    func `focus may advance only to the pinned window`() throws {
        let first = MoltInputGuard.Window(pid: 7, id: 3, generation: 99, bounds: nil)
        let target = MoltInputGuard.Window(pid: 7, id: 5, generation: 99, bounds: nil)
        let focus = Focus(first.id)
        let session = MoltInputGuard.Session(front: first, target: target, scrollPoint: nil) { expected, _, _ in
            expected.id == focus.id
        }
        try session.validate()
        try session.validate(focusing: 5)
        focus.id = 5
        try session.validate(focusing: 5)
        focus.id = 3
        #expect(throws: MoltInputGuard.Rejected.self) { try session.validate(focusing: 5) }
        focus.id = 5
        #expect(throws: MoltInputGuard.Rejected.self) { try session.validate(focusing: 5) }
    }

    @Test(arguments: ["same", "window", "process", "missing", "focus", "menu", "front"])
    func `guarded AX clicks validate the actual receiver after preparation`(scenario: String) async throws {
        let frame = CGRect(x: 0, y: 0, width: 100, height: 80)
        let target = MoltInputGuard.Window(pid: 7, id: 5, generation: 99, bounds: frame)
        let focus = Focus(target.id)
        let session = MoltInputGuard.Session(front: target, target: target, scrollPoint: nil) { expected, _, _ in
            expected.id == focus.id
        }
        let role = scenario == "focus" ? "AXTextField" : "AXButton"
        func identity(_ pid: Int32, _ window: Int) -> FocusedElementIdentity {
            .init(processIdentifier: pid, windowID: window, role: role, frame: frame)
        }
        let element = ActionInputMockAutomationElement(
            role: role,
            frame: frame,
            actionNames: scenario == "focus" ? [] : ["AXPress", "AXShowMenu"],
            isFocusedSettable: true,
            focusedElementIdentity: identity(7, scenario == "menu" ? 6 : 5))
        let driver = ActionInputDriver(processStartIdentity: { _ in 99 })
        try await MoltInputGuard.$current.withValue(session) {
            try session.validate()
            do {
                if scenario == "menu" {
                    _ = try await driver.tryRightClick(element: element)
                } else {
                    _ = try await driver.tryClickForTesting(element: element) {
                        switch scenario {
                        case "window", "focus": element.focusedElementIdentity = identity(7, 6)
                        case "process": element.focusedElementIdentity = identity(8, 5)
                        case "missing": element.focusedElementIdentity = nil
                        case "front": focus.id = 6
                        default: break
                        }
                    }
                }
                #expect(scenario == "same")
            } catch is MoltInputGuard.Rejected {
                #expect(scenario != "same")
                focus.id = target.id
                #expect(throws: MoltInputGuard.Rejected.self) { try session.validate(at: .zero) }
            }
        }
        #expect(element.attemptedActions == (scenario == "same" ? ["AXPress"] : []))
        #expect(element.setFocusedValues.isEmpty)
        #expect(session.rejected == (scenario != "same"))
    }

    @Test(arguments: ["same", "window", "front", "cancel"])
    func `detached menu rechecks authorization before entering AX`(scenario: String) async throws {
        let target = MoltInputGuard.Window(pid: 7, id: 5, generation: 99, bounds: nil)
        let element = ActionInputMockAutomationElement(role: "AXButton")
        func identity(_ id: Int) -> FocusedElementIdentity {
            .init(processIdentifier: 7, windowID: id, role: "AXButton", frame: .zero)
        }
        element.focusedElementIdentity = identity(5)
        let posts = OSAllocatedUnfairLock(initialState: 0)
        var checks = 0
        var task: Task<Void, any Error>?
        let session = MoltInputGuard.Session(front: target, target: target, scrollPoint: nil) { _, _, _ in
            checks += 1
            if checks == 2 {
                if scenario == "window" {
                    element.focusedElementIdentity = identity(6)
                }
                if scenario == "cancel" {
                    task?.cancel()
                }
                if scenario == "front" {
                    return false
                }
            }
            return true
        }
        // 差し替えるのはブロックする AX 呼び出し。同期モックの performAction は通さない。
        let pending = Task { @MainActor in
            _ = try await MoltInputGuard.$current.withValue(session) {
                try await ActionInputDriver.dispatchShowMenu(on: element) {
                    posts.withLock { $0 += 1 }
                    return .success
                }
            }
        }
        task = pending
        do {
            try await pending.value
            #expect(scenario == "same")
        } catch is CancellationError {
            #expect(scenario == "cancel")
        } catch is MoltInputGuard.Rejected {
            #expect(scenario == "window" || scenario == "front")
        }
        #expect(checks == 2)
        #expect(posts.withLock { $0 } == (scenario == "same" ? 1 : 0))
        #expect(session.rejected == (scenario == "window" || scenario == "front"))
    }

    @Test
    func `switched window refuses key down after preparation`() throws {
        let target = MoltInputGuard.Window(pid: 7, id: 5, generation: 99, bounds: nil)
        let focus = Focus(target.id)
        let session = MoltInputGuard.Session(front: target, target: target, scrollPoint: nil) { expected, _, _ in
            expected.id == focus.id
        }
        var posts = 0
        try MoltInputGuard.$current.withValue(session) {
            try session.validate()
            focus.id = 6
            #expect(throws: MoltInputGuard.Rejected.self) {
                try TypeServiceSpecialKeyMapping.postKey(36, eventPoster: { _ in posts += 1 })
            }
        }
        #expect(posts == 0)
    }
}

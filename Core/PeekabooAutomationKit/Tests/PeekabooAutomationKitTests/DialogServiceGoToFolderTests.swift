import ApplicationServices
@preconcurrency import AXorcist
import CoreGraphics
import Foundation
import struct PeekabooFoundation.DesktopActionFailure
import struct PeekabooFoundation.DesktopActionOutcome
import struct PeekabooFoundation.DesktopActionSequenceAccumulator
import Testing
@testable import PeekabooAutomationKit

@MainActor
struct DialogServiceGoToFolderTests {
    @Test(arguments: ["Service.xpc", "Editor.app", "folder", "folder.ext"])
    func `only file packages select the directory itself as a file`(name: String) throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let item = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let package = name == "Service.xpc" || name == "Editor.app"
        let resolved = DialogService.fileDialogPath(item.path) { path in
            #expect(path == item.path)
            return package
        }
        #expect(resolved.isFile == package)
        #expect(resolved.directoryPath == (package ? parent.path : item.path))
        #expect(DialogService.fileToSelect(path: item.path, filename: nil) == (package ? item.path : nil))
    }

    @MainActor
    private final class Trace {
        var events: [String] = []
    }

    @Test
    func `each keyboard dispatch is bracketed and sheet discovery runs while released`() async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        let trace = Trace()
        let record: FileDialogInput.Boundary = { phase in
            trace.events.append("\(phase.rawValue):\(driver.events.count)")
        }
        try await FileDialogInput.$boundary.withValue(record) {
            _ = try await service.performGoToFolderKeyboardNavigation(
                path: "/tmp/target",
                beforeOpen: { trace.events.append("check panel") },
                beforeInput: { trace.events.append("check field") },
                reassertFocus: {
                    trace.events.append("inspect")
                    return nil
                })
        }
        #expect(trace.events == [
            "input:0", "check panel", "released:1", "inspect",
            "input:1", "check field", "released:2",
            "input:2", "check field", "released:3",
            "input:3", "check field", "released:4",
        ])
    }

    @Test(arguments: ["/tmp/target", "/tmp/other", "", nil] as [String?])
    func `PathTextField checks the resumed value before Return`(observed: String?) async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        let trace = Trace()
        let boundary: FileDialogInput.Boundary = { trace.events.append($0.rawValue) }
        do {
            _ = try await FileDialogInput.$boundary.withValue(boundary) {
                try await service.commitPathTextField(
                    path: "/tmp/target",
                    requireFocus: { trace.events.append("focus") },
                    read: {
                        trace.events.append("read")
                        return observed
                    })
            }
            #expect(observed == "/tmp/target")
        } catch let failure as DesktopActionFailure {
            #expect(observed != "/tmp/target")
            #expect(failure.outcome.dispatchState == .none)
        }
        var expected = ["released", "input", "focus", "read"]
        if observed == "/tmp/target" {
            expected.append("focus")
        }
        #expect(trace.events == expected)
        #expect(driver.events == (observed == "/tmp/target" ? [.tapKey(.return, modifiers: [])] : []))
    }

    @Test
    func `non-split PathTextField allows panels that expose the value only after Return`() async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        _ = try await service.commitPathTextField(path: "/tmp/target", requireFocus: {}, read: {
            Issue.record("Non-split input must not depend on a pre-commit AXValue")
            return nil
        })
        #expect(driver.events == [.tapKey(.return, modifiers: [])])
    }

    @Test
    func `non-split targeted navigation keeps keyboard input without requesting AXValue`() async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        var checks = 0
        _ = try await service.performGoToFolderKeyboardNavigation(
            path: "/tmp/target",
            beforeInput: { checks += 1 },
            pathField: { throw Self.focusLost },
            reassertFocus: { nil })
        #expect(checks == 3)
        #expect(driver.events == [
            .hotkey(keys: ["cmd", "shift", "g"], holdDuration: 0.05),
            .hotkey(keys: ["cmd", "a"], holdDuration: 0.05),
            .type("/tmp/target", delayPerCharacter: 0.005),
            .tapKey(.return, modifiers: []),
        ])
    }

    @Test(arguments: ["/tmp/画像 1", "／tmp/画像 1", nil] as [String?])
    func `only an exact retained path can commit even after the input pause`(observed: String?) async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        let path = "/tmp/画像 1"
        let trace = Trace()
        let field = DialogService.GoToFolderField(write: { value in
            trace.events.append(value)
            return .dispatchedUnverified(
                delivery: .init(mechanism: .accessibilityValue, mode: .background),
                evidence: .deliveryAccepted,
                unitCount: .one)
        }, read: {
            trace.events.append("read")
            return observed
        })
        let boundary: FileDialogInput.Boundary = { trace.events.append($0.rawValue) }
        do {
            try await FileDialogInput.$boundary.withValue(boundary) {
                _ = try await service.performGoToFolderKeyboardNavigation(
                    path: path,
                    beforeInput: { trace.events.append("focus") },
                    pathField: { field },
                    reassertFocus: { nil })
            }
            #expect(observed == path)
        } catch let failure as DesktopActionFailure {
            #expect(observed != path)
            #expect(failure.outcome.retrySafety == .unsafe)
        }
        let open = FailingDialogSyntheticInputDriver.Event.hotkey(keys: ["cmd", "shift", "g"], holdDuration: 0.05)
        #expect(driver.events == (observed == path ? [open, .tapKey(.return, modifiers: [])] : [open]))
        var expected = ["input", "released", "input", "focus", path, "released", "input", "focus", "read"]
        if observed == path {
            expected += ["focus", "released"]
        }
        #expect(trace.events == expected)
    }

    @Test(arguments: [false, true])
    func `Losing focus during an exact path read prevents Return`(sheet: Bool) async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        let path = "/tmp/target"
        let trace = Trace()
        func read() -> String? {
            trace.events.append("lost focus")
            return path
        }
        @MainActor func requireFocus() throws {
            guard trace.events.isEmpty else { throw Self.focusLost }
        }
        do {
            let boundary: FileDialogInput.Boundary = { _ in }
            try await FileDialogInput.$boundary.withValue(boundary) {
                if sheet {
                    let field = DialogService.GoToFolderField(write: { _ in .confirmedNoChange() }, read: { read() })
                    _ = try await service.performGoToFolderKeyboardNavigation(
                        path: path, beforeInput: requireFocus, pathField: { field }, reassertFocus: { nil })
                } else {
                    _ = try await service.commitPathTextField(
                        path: path,
                        requireFocus: { try requireFocus() },
                        read: { read() })
                }
            }
            Issue.record("Expected refusal after focus loss")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.retrySafety == (sheet ? .unsafe : .safe))
        }
        #expect(trace.events == ["lost focus"])
        #expect(driver.events == (sheet ? [.hotkey(keys: ["cmd", "shift", "g"], holdDuration: 0.05)] : []))
    }

    @Test
    func `refusal after the first release keeps previous input unsafe to retry`() async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        let refuseNext: FileDialogInput.Boundary = { phase in
            if phase == .input, !driver.events.isEmpty {
                throw Self.focusLost
            }
        }
        do {
            try await FileDialogInput.$boundary.withValue(refuseNext) {
                _ = try await service.performGoToFolderKeyboardNavigation(path: "/tmp/target") { nil }
            }
            Issue.record("Expected refusal")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.retrySafety == .unsafe)
            #expect(failure.outcome.dispatchState.unitCount?.rawValue == 1)
        }
        #expect(driver.events == [.hotkey(keys: ["cmd", "shift", "g"], holdDuration: 0.05)])
    }

    @Test
    func `missing file focus prevents the opening shortcut`() async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        do {
            _ = try await service.performGoToFolderKeyboardNavigation(
                path: "/tmp/target",
                beforeOpen: { throw Self.focusLost },
                reassertFocus: { nil })
            Issue.record("Expected focus refusal")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.dispatchState == .none)
            #expect(failure.outcome.retrySafety == .safe)
        }
        #expect(driver.events.isEmpty)
    }

    @Test(arguments: [1, 2, 3])
    func `losing the retained navigation field stops the next input without replay`(failedCheck: Int) async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        var checks = 0
        do {
            _ = try await service.performGoToFolderKeyboardNavigation(
                path: "/tmp/target",
                beforeInput: {
                    checks += 1
                    if checks == failedCheck {
                        throw Self.focusLost
                    }
                },
                reassertFocus: { nil })
            Issue.record("Expected retained-field refusal")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.retrySafety == .unsafe)
            #expect(failure.outcome.dispatchState.unitCount?.rawValue == (failedCheck == 3 ? 13 : failedCheck))
        }
        #expect(checks == failedCheck)
        #expect(driver.events.count == failedCheck)
        #expect(!driver.events.contains(.tapKey(.return, modifiers: [])))
    }

    private static var focusLost: DesktopActionFailure {
        .preDispatchRefusal(
            reason: .targetUnavailable,
            message: "Synthetic retained field lost focus.",
            hint: "Observe before retrying.")
    }

    @Test
    func `go to folder stops before typing when opening hotkey fails`() async {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: 1)
        let service = DialogService(syntheticInputDriver: driver)

        do {
            _ = try await service.performGoToFolderKeyboardNavigation(path: "/tmp/target") { nil }
            Issue.record("Expected canonical input failure")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.state == .indeterminate)
            #expect(failure.outcome.delivery == .init(mechanism: .globalEvents, mode: .foreground))
            #expect(failure.outcome.dispatchState == .mayHaveDispatched(unitCount: .one))
        } catch {
            Issue.record(error)
        }

        #expect(driver.events == [
            .hotkey(keys: ["cmd", "shift", "g"], holdDuration: 0.05),
        ])
    }

    @Test
    func `go to folder stops before typing when selection hotkey fails`() async {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: 2)
        let service = DialogService(syntheticInputDriver: driver)

        do {
            _ = try await service.performGoToFolderKeyboardNavigation(path: "/tmp/target") { nil }
            Issue.record("Expected canonical input failure")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.state == .indeterminate)
            #expect(failure.outcome.delivery == .init(mechanism: .globalEvents, mode: .foreground))
            #expect(failure.outcome.dispatchState == .mayHaveDispatched(unitCount: .init(2)))
        } catch {
            Issue.record(error)
        }

        #expect(driver.events == [
            .hotkey(keys: ["cmd", "shift", "g"], holdDuration: 0.05),
            .hotkey(keys: ["cmd", "a"], holdDuration: 0.05),
        ])
    }

    @Test
    func `go to folder accumulates focus and every keyboard dispatch`() async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        let focusOutcome = DesktopActionOutcome.dispatchedUnverified(
            delivery: .init(mechanism: .accessibilityValue, mode: .foreground),
            evidence: .deliveryAccepted,
            unitCount: .one)

        let outcome = try await service.performGoToFolderKeyboardNavigation(path: "/tmp/target") {
            focusOutcome
        }

        #expect(outcome.state == .dispatchedUnverified)
        #expect(outcome.delivery == .init(mechanism: .composite, mode: .foreground))
        #expect(outcome.dispatchState == .dispatched(unitCount: .init(15)))
        #expect(driver.events == [
            .hotkey(keys: ["cmd", "shift", "g"], holdDuration: 0.05),
            .hotkey(keys: ["cmd", "a"], holdDuration: 0.05),
            .type("/tmp/target", delayPerCharacter: 0.005),
            .tapKey(.return, modifiers: []),
        ])
    }

    @Test
    func `missing path field does not claim expansion when no disclosure was pressed`() async throws {
        let driver = FailingDialogSyntheticInputDriver(failingHotkeyCall: nil)
        let service = DialogService(syntheticInputDriver: driver)
        let dialog = Element(AXUIElementCreateApplication(getpid() + 10000))

        let (navigation, _) = try await service.navigateFileDialog(
            path: "/tmp/target",
            filename: nil,
            in: dialog,
            ensureExpanded: false,
            appName: nil)

        #expect(navigation.method == "go_to_folder")
        #expect(
            navigation.targetDisposition ==
                DialogService.FileDialogNavigationResult.TargetDisposition.unchanged)
    }

    @Test
    func `later file-dialog failure preserves completed focus and navigation`() throws {
        var sequence = DesktopActionSequenceAccumulator()
        sequence.record(.outcome(.dispatchedUnverified(
            delivery: .init(mechanism: .accessibilityValue, mode: .foreground),
            evidence: .deliveryAccepted,
            unitCount: .one)))
        sequence.record(.outcome(.dispatchedUnverified(
            delivery: .init(mechanism: .globalEvents, mode: .foreground),
            evidence: .deliveryAccepted,
            unitCount: .init(3))))

        let error = DialogService.preservingFileDialogFailure(
            DialogInputError.hotkeyFailed(9),
            after: sequence,
            target: nil)
        let failure = try #require(error as? DesktopActionFailure)

        #expect(failure.outcome.state == .indeterminate)
        #expect(failure.outcome.delivery == .init(mechanism: .composite, mode: .foreground))
        #expect(failure.outcome.dispatchState == .mayHaveDispatched(unitCount: .init(4)))
        #expect(failure.outcome.retrySafety == .unsafe)
    }
}

private enum DialogInputError: Error, Equatable {
    case hotkeyFailed(Int)
}

@MainActor
private final class FailingDialogSyntheticInputDriver: SyntheticInputDriving {
    enum Event: Equatable {
        case hotkey(keys: [String], holdDuration: TimeInterval)
        case type(String, delayPerCharacter: TimeInterval)
        case tapKey(SpecialKey, modifiers: CGEventFlags)
    }

    private let failingHotkeyCall: Int?
    private var hotkeyCallCount = 0
    private(set) var events: [Event] = []

    init(failingHotkeyCall: Int?) {
        self.failingHotkeyCall = failingHotkeyCall
    }

    func click(at _: CGPoint, button _: MouseButton, count _: Int) throws -> DesktopActionOutcome {
        Self.clickOutcome
    }

    func click(
        at _: CGPoint,
        button _: MouseButton,
        count _: Int,
        targetProcessIdentifier _: pid_t) async throws -> DesktopActionOutcome
    {
        Self.clickOutcome
    }

    func move(to _: CGPoint) throws {}
    func currentLocation() -> CGPoint? {
        nil
    }

    func pressHold(at _: CGPoint, button _: MouseButton, duration _: TimeInterval) async throws {}
    func scroll(deltaX _: Double, deltaY _: Double, at _: CGPoint?) throws {}

    func type(_ text: String, delayPerCharacter: TimeInterval) throws {
        self.events.append(.type(text, delayPerCharacter: delayPerCharacter))
    }

    func tapKey(_ key: SpecialKey, modifiers: CGEventFlags) throws {
        self.events.append(.tapKey(key, modifiers: modifiers))
    }

    func hotkey(keys: [String], holdDuration: TimeInterval) throws {
        self.hotkeyCallCount += 1
        self.events.append(.hotkey(keys: keys, holdDuration: holdDuration))
        if self.hotkeyCallCount == self.failingHotkeyCall {
            throw DialogInputError.hotkeyFailed(self.hotkeyCallCount)
        }
    }

    private static let clickOutcome = DesktopActionOutcome.dispatchedUnverified(
        delivery: .init(mechanism: .globalEvents, mode: .foreground),
        evidence: .deliveryAccepted)
}

import ApplicationServices
@preconcurrency import AXorcist
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

@MainActor
struct DialogButtonResolutionTests {
    @Test
    func `button resolution uses the supplied snapshot`() {
        let service = DialogService()
        let cancelButton = makeButton(offset: 1, title: "Cancel", identifier: "CancelButton")
        let saveButton = makeButton(offset: 2, title: "Save…", identifier: "SaveButton")

        let resolved = service.resolveButton(
            in: [cancelButton, saveButton],
            requestedTitle: "Save",
            allowFallbackToDefaultAction: false)

        #expect(resolved == saveButton)
    }

    @Test
    func `button resolution preserves identifier fallbacks`() {
        let service = DialogService()
        let cancelButton = makeButton(offset: 3, title: "Abort", identifier: "CancelButton")
        let okButton = makeButton(offset: 4, title: "Continue", identifier: "OKButton")
        let buttons = [cancelButton, okButton]

        let defaultResolved = service.resolveButton(
            in: buttons,
            requestedTitle: "default",
            allowFallbackToDefaultAction: false)
        let cancelResolved = service.resolveButton(
            in: buttons,
            requestedTitle: "Dismiss",
            allowFallbackToDefaultAction: false)

        #expect(defaultResolved == okButton)
        #expect(cancelResolved == cancelButton)
    }
}

@MainActor
private func makeButton(offset: pid_t, title: String, identifier: String) -> Element {
    Element(
        AXUIElementCreateApplication(getpid() + offset),
        attributes: [
            "AXTitle": .string(title),
            "AXIdentifier": .string(identifier),
        ],
        children: nil,
        actions: nil)
}

extension DialogButtonResolutionTests {
    @Test
    func `only unsplit dialogs may click coordinates through the pointer fallback`() throws {
        let driver = SelectionInputDriver()
        let service = DialogService(syntheticInputDriver: driver)
        let point = CGPoint(x: 140, y: 112)
        let boundary: FileDialogInput.Boundary = { _ in }
        do {
            _ = try FileDialogInput.$boundary.withValue(boundary) {
                try service.fileDialogGlobalPointerClick(at: point, operation: "click the dialog control")
            }
            Issue.record("Split input accepted a global pointer fallback")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.state == .refused)
            #expect(failure.outcome.refusalReason == .operationUnsupported)
        }
        #expect(driver.clicks == 0)
        _ = try service.fileDialogGlobalPointerClick(at: point, operation: "click the dialog control")
        #expect(driver.clicks == 1)
    }

    @Test(arguments: ["stable", "setup", "read", "reset", "disabled"])
    func `split dispatch bounds every final query and refuses failures`(scenario: String) async throws {
        typealias Fixture = DialogFileDialogSelectionTests
        let button = Fixture.element(role: "AXButton")
        var row = Fixture.element(role: "AXRow", selected: true)
        row.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        let panel = Fixture.panel(children: [button, row])
        let fixture = try SelectionFixture(panel: panel)
        var queries: [String] = []
        var presses = 0
        let identity = DialogAXReadIdentity(element: button.underlyingElement)
        let access = DialogService.ButtonAccess(
            copy: { _, name in
                if name == "AXDefaultButton" {
                    return (identity.element, .success)
                }
                return name == "AXValue" ? ("Open" as CFString, .success) : (nil, .noValue)
            },
            dispatchRead: { target, name, timeout in
                #expect(target == (name == "AXDefaultButton" ? panel : button))
                #expect(timeout == 0.05)
                queries.append(name)
                if name == "AXDefaultButton" {
                    return (button.underlyingElement, .success)
                }
                if name == "AXEnabled" {
                    return (NSNumber(value: scenario != "disabled"), .success)
                }
                if name == "AXTitle", scenario == "setup" {
                    throw AXMessagingTimeoutError.systemFailure(code: AXError.invalidUIElement.rawValue)
                }
                if name == "AXLabel", scenario == "read" {
                    return (nil, .cannotComplete)
                }
                if name == "AXValue", scenario == "reset" {
                    throw AXMessagingTimeoutError.resetFailure(code: AXError.failure.rawValue)
                }
                return name == "AXValue" ? ("Open" as CFString, .success) : (nil, .noValue)
            },
            refresh: { _, _ in },
            focus: { _, _ in },
            press: { _, _, _ in
                presses += 1
                return .confirmedNoChange()
            })
        let boundary: FileDialogInput.Boundary = { _ in }
        do {
            _ = try await FileDialogInput.$boundary.withValue(boundary) {
                try await fixture.service().clickButton(
                    in: panel,
                    buttonText: "Open",
                    allowFallbackToDefaultAction: false,
                    execution: fixture.execution,
                    selectedFile: "/files/alpha.txt",
                    access: access)
            }
            #expect(scenario == "stable")
        } catch is AXMessagingTimeoutError where scenario == "setup" || scenario == "reset" {
        } catch is PeekabooError where scenario == "read" {
        } catch is DesktopActionFailure where scenario == "disabled" {}
        let names = ["AXEnabled", "AXIdentifier", "AXTitle", "AXLabel", "AXValue", "AXDefaultButton"]
        let count = ["disabled": 1, "setup": 3, "read": 4, "reset": 5][scenario] ?? names.count
        #expect(queries == Array(names.prefix(count)))
        #expect(presses == (scenario == "stable" ? 1 : 0))
    }

    @Test
    func `native dispatch skips copy when AX refuses the timeout`() throws {
        let access = DialogService.ButtonAccess(copy: { _, _ in
            Issue.record("Read without an AX timeout")
            return (nil, .cannotComplete)
        })
        let budget = try DialogOperationDeadline.resolve(operationName: "recheck")
        let invalid = Element(AXUIElementCreateApplication(-1))
        #expect(throws: AXMessagingTimeoutError.systemFailure(code: AXError.invalidUIElement.rawValue)) {
            _ = try access.dispatchAttribute(invalid, "AXTitle", budget: budget)
        }
    }

    @Test
    func `final queries share the remaining deadline and skip expired reads`() throws {
        let button = DialogFileDialogSelectionTests.element(role: "AXButton")
        var timeouts: [Float] = []
        let access = DialogService.ButtonAccess(dispatchRead: { _, _, timeout in
            timeouts.append(timeout)
            return (nil, .noValue)
        })
        let budget = try DialogOperationDeadline.bounded(timeoutSeconds: 0.04, operationName: "recheck")
        _ = try access.dispatchAttribute(button, "AXIdentifier", budget: budget)
        _ = try access.dispatchAttribute(button, "AXTitle", budget: budget)
        let expired = DialogOperationDeadline(deadline: .now, timeoutSeconds: 1, operationName: "expired")
        #expect(throws: PeekabooError.self) {
            _ = try access.dispatchAttribute(button, "AXLabel", budget: expired)
        }
        try #require(timeouts.count == 2)
        #expect(timeouts[0] <= 0.04)
        #expect(timeouts[1] > 0)
        #expect(timeouts[1] < timeouts[0])
    }
}

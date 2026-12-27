import ApplicationServices
import struct AXorcist.Attribute
import struct AXorcist.Element
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

@MainActor
@Suite("Split file input requires an Open panel")
struct DialogSplitOpenPanelTests {
    private typealias Fixture = DialogFileDialogSelectionTests

    @Test(arguments: [
        "save", "name", "label", "identifier", "subrole", "title", "unknown", "duplicate", "unreadable",
        "open", "explicit", "resume", "mismatch", "legacy", "missing", "saveOnly", "pair", "browser",
    ])
    func `Panel validation precedes input and dispatch`(scenario: String) async throws {
        let title = switch scenario {
        case "explicit": "選択"
        case "missing": "Continue"
        case "saveOnly", "legacy": "Save"
        default: "Open"
        }
        var open = Fixture.element(role: "AXButton", name: title)
        var cancel = Fixture.element(role: "AXButton", name: "Cancel")
        if scenario == "pair" {
            open.attributes?["AXIdentifier"] = .string("OKButton")
            cancel.attributes?["AXIdentifier"] = .string("CancelButton")
        }
        var row = Fixture.element(role: "AXRow", selected: true)
        row.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        let panel = Self.panel(scenario, children: [open, cancel, row])
        let fixture = try SelectionFixture(panel: panel)
        let service = fixture.service()
        var requests = 0
        var pressed: [Element] = []
        let boundary: FileDialogInput.Boundary = { phase in
            if phase == .input {
                requests += 1
            }
        }
        let access = DialogService.ButtonAccess(
            read: { element, name in
                if scenario == "unreadable", element == open, name == "AXTitle" {
                    return (nil, .cannotComplete)
                }
                if scenario == "resume", requests > 0, element == cancel, name == "AXTitle" {
                    return ("Export" as CFString, .success)
                }
                guard let text = element.attribute(Attribute<String>(name)) else { return (nil, .noValue) }
                return (text as CFString, .success)
            },
            refresh: { _, _ in },
            focus: { _, _ in },
            press: { _, button, _ in
                pressed.append(button)
                return .confirmedNoChange()
            })
        let accepted = ["open", "explicit", "legacy", "pair", "browser"].contains(scenario)
        let requested = ["explicit", "mismatch"].contains(scenario) ? "選択" : "default"
        let button = scenario == "legacy" ? "Save" : requested
        do {
            _ = try await FileDialogInput.$boundary.withValue(scenario == "legacy" ? nil : boundary) {
                try await service.withOpenPanelInput(
                    execution: fixture.execution,
                    requested: requested,
                    access: access)
                {
                    _ = try await service.commitPathTextField(
                        path: "/files", requireFocus: {}, read: { "/files" })
                    try await FileDialogInput.release()
                    return try await service.clickButton(
                        in: panel,
                        buttonText: button,
                        allowFallbackToDefaultAction: true,
                        execution: scenario == "legacy" ? nil : fixture.execution,
                        selectedFile: "/files/alpha.txt",
                        access: access)
                }
            }
            #expect(accepted)
        } catch is DialogError where scenario == "missing" {
        } catch is PeekabooError where scenario == "unreadable" {
        } catch is DesktopActionFailure where !accepted {}
        let expectedRequests = switch scenario {
        case "open", "explicit", "pair", "browser": 2
        case "resume": 1
        default: 0
        }
        #expect(requests == expectedRequests)
        #expect(fixture.keyTaps == (accepted ? 1 : 0))
        #expect(pressed == (accepted ? [open] : []))
    }

    private static func panel(_ scenario: String, children: [Element]) -> Element {
        var controls = children
        switch scenario {
        case "save": controls.append(Fixture.element(role: "AXButton", name: "保存"))
        case "duplicate": controls.append(Fixture.element(role: "AXButton", name: "Choose"))
        case "label": controls.append(Fixture.element(role: "AXStaticText", name: "名前："))
        case "browser":
            var search = Fixture.element(role: "AXTextField")
            search.attributes?["AXSubrole"] = .string("AXSearchField")
            var sidebar = Fixture.element(role: "AXOutline")
            sidebar.attributes?["AXIdentifier"] = .string("sidebar")
            var path = Fixture.element(role: "AXGroup")
            path.attributes?["AXIdentifier"] = .string("PathBar")
            controls += [search, sidebar, path]
        case "name":
            var field = Fixture.element(role: "AXTextField")
            field.attributes?["AXIdentifier"] = .string("saveAsNameTextField")
            controls.append(field)
        default: break
        }
        var panel = Fixture.panel(children: controls)
        if !["unknown", "pair", "browser"].contains(scenario) {
            panel.attributes?["AXSubrole"] = .string(scenario == "subrole" ? "AXSaveDialog" : "AXOpenDialog")
        }
        if scenario == "identifier" {
            panel.attributes?["AXIdentifier"] = .string("NSSavePanel")
        }
        if scenario == "title" {
            panel.attributes?["AXTitle"] = .string("Save As Report")
        }
        return panel
    }
}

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
        "richOpen", "richSave", "richName", "richDuplicate", "richID", "number", "valueFailure",
    ])
    func `Panel validation precedes input and dispatch`(scenario: String) async throws {
        let title = switch scenario {
        case "explicit": "選択"
        case "richOpen": ""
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
        let extra = Fixture.element(role: scenario == "richName" ? "AXStaticText" : "AXButton")
        var controls = [open, cancel, row]
        if ["richSave", "richName", "richDuplicate", "number", "valueFailure"].contains(scenario) {
            controls.append(extra)
        }
        let panel = Self.panel(scenario, children: controls)
        let fixture = try SelectionFixture(panel: panel)
        let service = fixture.service()
        var selecting = true
        var requests = 0
        var pressed: [Element] = []
        let boundary: FileDialogInput.Boundary = { phase in
            if phase == .input {
                requests += 1
            }
        }
        let access = DialogService.ButtonAccess(
            read: { element, name in
                if element == panel, name == "AXDefaultButton" {
                    return scenario == "pair" && selecting ? (nil, .noValue) : (open.underlyingElement, .success)
                }
                if element == extra {
                    return Self.extraAttribute(scenario, name: name)
                }
                if element == open, (scenario == "richOpen" && name == "AXTitle") ||
                    (scenario == "richID" && name == "AXIdentifier")
                {
                    return (NSAttributedString(string: name == "AXTitle" ? "Open" : "OKButton"), .success)
                }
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
        let accepted = ["open", "explicit", "legacy", "pair", "browser", "richOpen", "number"].contains(scenario)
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
                    selecting = false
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
        } catch is PeekabooError where ["unreadable", "richID", "valueFailure"].contains(scenario) {
        } catch is DesktopActionFailure where !accepted {}
        let expectedRequests = switch scenario {
        case "open", "explicit", "pair", "browser", "richOpen", "number": 2
        case "resume": 1
        default: 0
        }
        #expect(requests == expectedRequests)
        #expect(fixture.keyTaps == (accepted ? 1 : 0))
        #expect(pressed == (accepted ? [open] : []))
    }

    private static func extraAttribute(_ scenario: String, name: String) -> DialogHierarchyReader.AttributeRead {
        switch (scenario, name) {
        case ("richSave", "AXLabel"): (NSAttributedString(string: "保存"), .success)
        case ("richName", "AXValue"): (NSAttributedString(string: "名前："), .success)
        case ("richDuplicate", "AXTitle"): (NSAttributedString(string: "Choose"), .success)
        case ("number", "AXValue"): (NSNumber(value: 1), .success)
        case ("valueFailure", "AXValue"): (nil, .cannotComplete)
        default: (nil, .attributeUnsupported)
        }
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
            let location = Fixture.element(role: "AXRow", selected: true)
            var sidebar = Fixture.element(role: "AXOutline", children: [location])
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

extension DialogSplitOpenPanelTests {
    @Test(arguments: [
        "before",
        "expand",
        "afterExpansion",
        "saveSheet",
        "saveField",
        "unknownSheet",
        "replaceSheet",
        "replaceField",
        "beforeReturn",
        "lateSaveField",
        "pathReadTimeout",
        "pathReadFailure",
        "pathReadInvalidType",
    ])
    func `Handle file dialog refuses a foreign sheet before the next mutation`(scenario: String) async throws {
        let disclosure = Fixture.element(role: "AXDisclosureTriangle", name: "Show Details")
        let controls = [
            disclosure,
            Fixture.element(role: "AXButton", name: "Choose"),
            Fixture.element(role: "AXButton", name: "Cancel"),
        ]
        let panel = Self.panel("open", children: controls)
        let fixture = try SelectionFixture(panel: panel)
        let driver = SelectionInputDriver()
        var field = Fixture.element(role: "AXTextField")
        field.attributes?["AXIdentifier"] = .string("PathTextField")
        var replacement = Fixture.element(role: "AXTextField")
        replacement.attributes?["AXIdentifier"] = .string("PathTextField")
        var saveField = Fixture.element(role: "AXTextField")
        saveField.attributes?["AXIdentifier"] = .string("saveAsNameTextField")
        var save = Fixture.element(role: "AXSheet", children: [field])
        save.attributes?["AXSubrole"] = .string("AXSaveDialog")
        save.attributes?["AXIdentifier"] = .string("GoToWindow")
        var go = Fixture.element(role: "AXSheet", children: [field])
        go.attributes?["AXIdentifier"] = .string("GoToWindow")
        var other = Fixture.element(role: "AXSheet", children: [field])
        other.attributes?["AXIdentifier"] = .string("GoToWindow")
        let unknown = Fixture.element(role: "AXSheet", children: [field])
        var inputs = 0
        var pressed: [Element] = []
        var writes: [Element] = []
        var readers = DialogDiscoveryReaders()
        readers.hierarchyNode = { element, _, _ in
            var children = element.children() ?? []
            if element == panel {
                switch scenario {
                case "before": children.append(save)
                case "expand" where inputs >= 1: children.append(save)
                case "afterExpansion" where inputs >= 2: children.append(save)
                case "saveSheet" where !driver.hotkeys.isEmpty: children.append(save)
                case "unknownSheet" where !driver.hotkeys.isEmpty: children.append(unknown)
                case "replaceSheet" where inputs >= 3: children.append(other)
                case "beforeReturn" where inputs >= 4: children.append(save)
                default:
                    if !driver.hotkeys.isEmpty {
                        children.append(go)
                    }
                }
            } else if element == go {
                if scenario == "replaceField", inputs >= 3 {
                    children = [replacement]
                }
                if scenario == "saveField" {
                    children = [saveField]
                }
            }
            return DialogHierarchyNode(evidence: DialogElementClassifier.evidence(for: element), children: children)
        }
        var io = DialogService.PanelIO()
        io.resolve = { _, _ in fixture.execution.resolution }
        io.buttons.read = { element, name in
            if scenario == "lateSaveField", inputs >= 4, element == field, name == "AXIdentifier" {
                return ("saveAsNameTextField" as CFString, .success)
            }
            return Self.readAttribute(element, name, panel: panel, button: controls[1])
        }
        var pathReads = 0
        let readsPath = ["pathReadTimeout", "pathReadFailure", "pathReadInvalidType"].contains(scenario)
        if readsPath {
            io.buttons.dispatchRead = { element, name, timeout in
                guard element == field, name == "AXValue" else { return Self.readAttribute(element, name) }
                pathReads += 1
                #expect(inputs == 4)
                #expect(timeout > 0 && timeout <= 0.05)
                if scenario == "pathReadFailure" {
                    return (nil, .cannotComplete)
                }
                if scenario == "pathReadInvalidType" {
                    return (NSNumber(value: 1), .success)
                }
                let budget = try DialogOperationDeadline.resolve(operationName: "Go to Folder")
                throw budget.timeoutError
            }
        }
        io.buttons.press = { _, button, _ in
            pressed.append(button)
            return .confirmedNoChange()
        }
        io.write = { _, _, target in
            writes.append(target)
            return .confirmedNoChange()
        }
        let service = DialogService(
            syntheticInputDriver: driver,
            discoveryReaders: readers,
            panelIO: io,
            focusService: DialogDiscoveryFocusRecorder())
        let request = try DialogFileExecutionRequest(
            target: fixture.execution.request.target,
            path: "/files",
            ensureExpanded: true)
        let boundary: FileDialogInput.Boundary = {
            if $0 == .input {
                inputs += 1
            }
        }
        do {
            _ = try await FileDialogInput.$boundary.withValue(boundary) { try await service.handleFileDialog(request) }
            Issue.record("Unexpected file dialog dispatch")
        } catch let failure as DesktopActionFailure {
            #expect(!failure.message.contains("retain the requested path"))
        }
        #expect(pathReads == (readsPath ? 1 : 0))
        let expectedInputs = Self.expectedInputs(scenario)
        #expect(inputs == expectedInputs)
        #expect(pressed == (expectedInputs >= 2 ? [disclosure] : []))
        #expect(driver.hotkeys == (expectedInputs >= 2 && scenario != "afterExpansion" ? [["cmd", "shift", "g"]] : []))
        #expect(writes == (expectedInputs == 4 ? [field] : []))
        #expect(driver.keyTaps == 0)
        #expect(driver.typed.isEmpty)
        #expect(driver.clicks == 0)
    }

    private static func expectedInputs(_ scenario: String) -> Int {
        switch scenario {
        case "before": 0
        case "expand": 1
        case "afterExpansion", "unknownSheet", "saveSheet", "saveField": 2
        case "replaceSheet", "replaceField": 3
        case "beforeReturn", "lateSaveField", "pathReadTimeout", "pathReadFailure", "pathReadInvalidType": 4
        default: -1
        }
    }

    private static func readAttribute(
        _ element: Element,
        _ name: String,
        panel: Element,
        button: Element) -> DialogHierarchyReader.AttributeRead
    {
        if element == panel, name == "AXDefaultButton" {
            return (button.underlyingElement, .success)
        }
        return self.readAttribute(element, name)
    }

    private static func readAttribute(_ element: Element, _ name: String) -> DialogHierarchyReader.AttributeRead {
        if name == "AXEnabled" {
            return (kCFBooleanTrue, .success)
        }
        guard let text = element.attribute(Attribute<String>(name)) else { return (nil, .noValue) }
        return (text as CFString, .success)
    }

    @Test(arguments: ["Export Destination", "保存先を選択"])
    func `Open validation ignores search text and does not enumerate file rows`(title: String) async throws {
        var search = Fixture.element(role: "AXTextField")
        search.attributes?["AXSubrole"] = .string("AXSearchField")
        search.attributes?["AXValue"] = .string("Name:")
        let row = Fixture.element(role: "AXRow")
        let table = Fixture.element(role: "AXTable", children: Array(repeating: row, count: 10000))
        let list = Fixture.element(role: "AXList")
        let column = Fixture.element(role: "AXScrollArea", children: [list])
        let browser = Fixture.element(role: "AXBrowser", children: [column])
        let choose = Fixture.element(role: "AXButton", name: "Choose")
        var panel = Self.panel(
            "open",
            children: [
                search,
                table,
                browser,
                choose,
                Fixture.element(role: "AXButton", name: "Cancel"),
            ])
        panel.attributes?["AXTitle"] = .string(title)
        let fixture = try SelectionFixture(panel: panel)
        var readers = DialogDiscoveryReaders()
        var columnReads = 0
        var rowReads = 0
        readers.hierarchyNode = { element, _, _ in
            if element == row || element == list {
                rowReads += 1
            }
            return DialogHierarchyNode(
                evidence: DialogElementClassifier.evidence(for: element),
                children: element.children() ?? [])
        }
        readers.panelIdentifier = { _, _, _ in "ColumnView" }
        readers.panelElements = { _, name, _, _ in name == "AXColumns" ? [column] : [list] }
        readers.columnNode = { element, _, _ in
            columnReads += 1
            return DialogHierarchyNode(evidence: DialogElementClassifier.evidence(for: element), children: [])
        }
        let driver = SelectionInputDriver()
        let service = DialogService(syntheticInputDriver: driver, discoveryReaders: readers)
        let access = DialogService.ButtonAccess(read: { element, name in
            Self.readAttribute(element, name, panel: panel, button: choose)
        })
        let boundary: FileDialogInput.Boundary = { _ in }
        _ = try await FileDialogInput.$boundary.withValue(boundary) {
            try await service.withOpenPanelInput(execution: fixture.execution, requested: "Choose", access: access) {
                try await FileDialogInput.request()
                return DialogActionResult(
                    success: true,
                    action: .handleFileDialog,
                    details: [:],
                    outcome: .confirmedNoChange())
            }
        }
        #expect(columnReads == 2)
        #expect(rowReads == 0)
    }
}

extension DialogSplitOpenPanelTests {
    @Test
    func `A stalled native attribute on resume frees MainActor and expires without input`() async throws {
        let open = Fixture.element(role: "AXButton")
        let cancel = Fixture.element(role: "AXButton")
        let panel = Self.panel("open", children: [open, cancel])
        let fixture = try SelectionFixture(panel: panel)
        let identity = DialogAXReadIdentity(element: open.underlyingElement)
        let resumed = DispatchSemaphore(value: 0)
        @MainActor final class Heartbeat { var observed = false }
        let heartbeat = Heartbeat()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let access = DialogService.ButtonAccess(copy: { element, name in
            if resumed.wait(timeout: .now()) == .success {
                Task { @MainActor in heartbeat.observed = true }
                _ = release.wait(timeout: .now() + 3)
            }
            if name == "AXDefaultButton" {
                return (identity.element, .success)
            }
            if name == "AXTitle" {
                return ((element == identity ? "Open" : "Cancel") as CFString, .success)
            }
            return (nil, .noValue)
        })
        let service = fixture.service()
        let boundary: FileDialogInput.Boundary = { phase in
            if phase == .input {
                resumed.signal()
            }
        }
        let start = ContinuousClock.now
        do {
            _ = try await FileDialogInput.$boundary.withValue(boundary) {
                try await service.withOpenPanelInput(execution: fixture.execution, requested: "Open", access: access) {
                    let budget = try DialogOperationDeadline.bounded(timeoutSeconds: 0.5, operationName: "resume")
                    return try await DialogOperationDeadline.$current.withValue(budget) {
                        _ = try await service.commitPathTextField(path: "/files", requireFocus: {}, read: { "/files" })
                        return DialogActionResult(success: true, action: .handleFileDialog)
                    }
                }
            }
            Issue.record("Stalled read accepted")
        } catch PeekabooError.timeout {}
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(heartbeat.observed)
        #expect(fixture.keyTaps == 0)
    }
}

extension DialogSplitOpenPanelTests {
    @Test(arguments: [
        "writeUnavailable", "changedBeforeWrite", "changedBeforeReturn", "disabled", "committed", "separateName",
    ])
    func `Direct path input binds the field and destination without keyboard fallback or replay`(
        scenario: String) async throws
    {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("folder")
        let link = root.appendingPathComponent("link")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createSymbolicLink(at: link, withDestinationURL: folder)
        try Data().write(to: folder.appendingPathComponent("alpha.txt"))
        let destination = folder.resolvingSymlinksInPath()
        var field = Fixture.element(role: "AXTextField")
        field.attributes?["AXIdentifier"] = .string("PathTextField")
        field.attributes?["AXFocused"] = .bool(true)
        var panel = Self.panel("open", children: [
            field,
            Fixture.element(role: "AXButton", name: "Open"),
            Fixture.element(role: "AXButton", name: "Cancel"),
        ])
        panel.attributes?["AXURL"] = .string(destination.absoluteString)
        let fixture = try SelectionFixture(panel: panel)
        let driver = SelectionInputDriver()
        var inputs = 0
        var writes: [String] = []
        var readers = DialogDiscoveryReaders()
        readers.hierarchyNode = { element, _, _ in
            DialogHierarchyNode(
                evidence: DialogElementClassifier.evidence(for: element), children: element.children() ?? [])
        }
        var io = DialogService.PanelIO()
        io.buttons.read = { element, name in
            if element == field {
                if name == "AXIdentifier", (scenario == "changedBeforeWrite" && inputs >= 2) ||
                    (scenario == "changedBeforeReturn" && inputs >= 3)
                {
                    return ("CommentField" as CFString, .success)
                }
                if name == "AXEnabled", scenario == "disabled", inputs >= 2 {
                    return (kCFBooleanFalse, .success)
                }
                if name == "AXValue", driver.keyTaps == 0 {
                    return (destination.path as CFString, .success)
                }
            }
            return Self.readAttribute(element, name)
        }
        io.write = { _, value, target in
            #expect(target == field)
            writes.append(value)
            if scenario == "writeUnavailable" {
                return nil
            }
            try manager.removeItem(at: link)
            try manager.createSymbolicLink(at: link, withDestinationURL: root)
            return .confirmedNoChange()
        }
        let service = DialogService(
            syntheticInputDriver: driver,
            discoveryReaders: readers,
            panelIO: io,
            focusService: DialogDiscoveryFocusRecorder())
        let boundary: FileDialogInput.Boundary = {
            if $0 == .input {
                inputs += 1
            }
        }
        let separateName = scenario == "separateName"
        let commits = scenario == "committed" || separateName
        do {
            let route = try await FileDialogInput.$boundary.withValue(boundary) {
                try await service.navigateFileDialog(
                    path: separateName ? link.path : link.appendingPathComponent("alpha.txt").path,
                    filename: separateName ? "alpha.txt" : nil,
                    in: panel,
                    ensureExpanded: true,
                    appName: nil,
                    execution: fixture.execution)
            }
            #expect(commits)
            let selected = try #require(route.selectedFile)
            #expect(selected == destination.appendingPathComponent("alpha.txt").path)
            try await FileDialogInput.$boundary.withValue(boundary) {
                let budget = try DialogOperationDeadline.resolve(operationName: "selection")
                let verifier = fixture.service()
                #expect(try await verifier.fileDialogHasSelectedFile(
                    destination.path, in: panel, execution: fixture.execution, budget: budget))
                #expect(try await !verifier.fileDialogHasSelectedFile(
                    selected, in: panel, execution: fixture.execution, budget: budget))
            }
        } catch is DesktopActionFailure where !commits {}
        #expect(inputs == (commits || scenario == "changedBeforeReturn" ? 3 : 2))
        #expect(writes == (["disabled", "changedBeforeWrite"].contains(scenario) ? [] : [destination.path]))
        #expect(driver.keyTaps == (commits ? 1 : 0))
        #expect(driver.typed.isEmpty)
        #expect(driver.hotkeys.isEmpty)
    }
}

extension DialogSplitOpenPanelTests {
    @Test(arguments: ["stable", "import", "missing", "invalid", "error", "resume", "late", "lateError"])
    func `Split Choose must be the actual panel default through dispatch`(scenario: String) async throws {
        let choose = Fixture.element(role: "AXButton", name: "Choose")
        let other = Fixture.element(role: "AXButton", name: "Import")
        var row = Fixture.element(role: "AXRow", selected: true)
        row.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        let panel = Self.panel("open", children: [
            choose, other, Fixture.element(role: "AXButton", name: "Cancel"), row,
        ])
        let fixture = try SelectionFixture(panel: panel)
        let service = fixture.service()
        var resumed = false
        var verified = false
        fixture.onURLRead = { verified = true }
        var pressed: [Element] = []
        let access = DialogService.ButtonAccess(
            read: { element, name in
                guard element == panel, name == "AXDefaultButton" else { return Self.readAttribute(element, name) }
                switch scenario {
                case "missing": return (nil, .noValue)
                case "invalid": return ("Choose" as CFString, .success)
                case "error": return (nil, .cannotComplete)
                case "lateError" where verified: return (nil, .cannotComplete)
                case "import": return (other.underlyingElement, .success)
                case "resume" where resumed: return (other.underlyingElement, .success)
                case "late" where verified: return (other.underlyingElement, .success)
                default: return (choose.underlyingElement, .success)
                }
            },
            refresh: { _, _ in },
            focus: { _, _ in },
            press: { _, button, _ in
                pressed.append(button)
                return .confirmedNoChange()
            })
        let boundary: FileDialogInput.Boundary = {
            if $0 == .input {
                resumed = true
            }
        }
        do {
            _ = try await FileDialogInput.$boundary.withValue(boundary) {
                try await service.withOpenPanelInput(
                    execution: fixture.execution,
                    requested: "default",
                    access: access)
                {
                    try await service.clickButton(
                        in: panel,
                        buttonText: "default",
                        allowFallbackToDefaultAction: true,
                        execution: fixture.execution,
                        selectedFile: "/files/alpha.txt",
                        access: access)
                }
            }
            #expect(scenario == "stable")
        } catch is DesktopActionFailure where scenario != "stable" {}
        #expect(resumed == (["stable", "resume", "late", "lateError"].contains(scenario)))
        #expect(verified == (["stable", "late", "lateError"].contains(scenario)))
        #expect(pressed == (scenario == "stable" ? [choose] : []))
    }
}

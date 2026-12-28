import ApplicationServices
import struct AXorcist.Attribute
import struct AXorcist.Element
import enum AXorcist.MouseButton
import enum AXorcist.SpecialKey
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

@MainActor
@Suite("File dialog file selection")
struct DialogFileDialogSelectionTests {
    @Test(
        arguments: ["AXTitle", "AXLabel", "AXValue", "AXIdentifier"],
        ["stable", "changed", "error", "explicit", "save"])
    func `Split open rechecks the action at dispatch`(source: String, change: String) async throws {
        let open = Self.element(role: "AXButton")
        let cancel = Self.element(role: "AXButton")
        var row = Self.element(role: "AXRow", selected: true)
        row.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        let panel = Self.panel(children: [open, cancel, row])
        let fixture = try SelectionFixture(panel: panel)
        var verifying = false
        fixture.onURLRead = { verifying = true }
        var pressed: [Element] = []
        let access = DialogService.ButtonAccess(
            read: { element, name in
                if element == panel, name == "AXDefaultButton" {
                    return (open.underlyingElement, .success)
                }
                if element == cancel {
                    return name == "AXLabel" ? ("Cancel" as CFString, .success) : (nil, .attributeUnsupported)
                }
                if verifying, change == "save", name == "AXTitle" {
                    return ("Save" as CFString, .success)
                }
                if verifying, name == source {
                    if change == "error" {
                        return (nil, .cannotComplete)
                    }
                    if change == "changed" {
                        let replacement = source == "AXIdentifier" ? "CancelButton" : "Choose"
                        return (replacement as CFString, .success)
                    }
                }
                if name == "AXIdentifier", change != "error", source == "AXIdentifier" {
                    return ("OKButton" as CFString, .success)
                }
                // 読取失敗を非提供として扱うと、下位属性の Open か、元からない識別子で通ってしまう。
                if (name == source && source != "AXIdentifier") ||
                    (name == "AXLabel" && source == "AXIdentifier") ||
                    (change == "error" && name == "AXValue")
                {
                    return ("Open  " as CFString, .success)
                }
                return (nil, .noValue)
            },
            refresh: { _, _ in },
            focus: { _, _ in },
            press: { _, button, _ in
                pressed.append(button)
                return .confirmedNoChange()
            })
        let shouldPress = change == "stable" || change == "explicit"
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            do {
                let result = try await fixture.service().clickButton(
                    in: panel,
                    buttonText: change == "explicit" ? "Open" : "default",
                    allowFallbackToDefaultAction: true,
                    allowGlobalFallback: true,
                    execution: fixture.execution,
                    selectedFile: "/files/alpha.txt",
                    access: access)
                #expect(result.details["button"] == "Open")
                #expect(shouldPress)
            } catch is PeekabooError where change == "error" {
            } catch is DesktopActionFailure where change == "changed" || change == "save" {}
        }
        #expect(verifying)
        #expect(pressed == (shouldPress ? [open] : []))
    }

    @Test(arguments: ["stable", "replacement", "missing", "refreshFailure", "focusDenied"])
    func `Split open revalidates the original button after input resumes`(change: String) async throws {
        let open = Self.button()
        let replacement = Self.button()
        var row = Self.element(role: "AXRow", selected: true)
        row.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        let panel = Self.panel(children: [open, row])
        let fixture = try SelectionFixture(panel: panel)
        let resumedChildren = change == "missing" ? [row] : [replacement, row]
        var resumed = false
        var focused = false
        var pressed: [Element] = []
        let split: FileDialogInput.Boundary = { phase in
            guard phase == .input else { return }
            resumed = true
            if change == "replacement" || change == "missing" {
                fixture.children[panel] = resumedChildren
            }
        }
        let access = DialogService.ButtonAccess(
            read: { _, name in
                // 差し替え前後で表示名も識別子も同じ。元の要素も読み取り可能なままにする。
                switch name {
                case "AXDefaultButton": (open.underlyingElement, .success)
                case "AXTitle": ("Open" as CFString, .success)
                case "AXIdentifier": ("OKButton" as CFString, .success)
                default: (nil, .noValue)
                }
            },
            refresh: { service, _ in
                #expect(resumed)
                if change == "refreshFailure" {
                    throw service.targetUnavailable("Panel unavailable")
                }
            },
            focus: { service, _ in
                #expect(resumed)
                focused = true
                if change == "focusDenied" {
                    throw service.targetUnavailable("Focus denied")
                }
            },
            press: { _, button, _ in
                #expect(focused)
                pressed.append(button)
                return .confirmedNoChange()
            })
        try await FileDialogInput.$boundary.withValue(split) {
            do {
                let result = try await fixture.service().clickButton(
                    in: panel,
                    buttonText: "default",
                    allowFallbackToDefaultAction: true,
                    allowGlobalFallback: true,
                    execution: fixture.execution,
                    selectedFile: "/files/alpha.txt",
                    access: access)
                #expect(change == "stable")
                #expect(result.details["button"] == "Open")
            } catch DialogError.buttonNotFound where change == "missing" {
            } catch is DesktopActionFailure where ["replacement", "refreshFailure", "focusDenied"].contains(change) {}
        }
        #expect(resumed)
        #expect(focused == (change == "stable" || change == "focusDenied"))
        #expect(pressed == (change == "stable" ? [open] : []))
    }

    @Test
    func `Path derivation follows file and directory intent`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("alpha.txt")
        try Data("alpha".utf8).write(to: file)
        let dottedDirectory = directory.appendingPathComponent("folder.ext")
        try FileManager.default.createDirectory(at: dottedDirectory, withIntermediateDirectories: true)
        let cases: [(String?, String?, String?)] = [
            (directory.path, "alpha.txt", file.path),
            (file.path, "other.txt", directory.appendingPathComponent("other.txt").path),
            (file.path, nil, file.path),
            (
                directory.appendingPathComponent("missing.txt").path,
                nil,
                directory.appendingPathComponent("missing.txt").path),
            (directory.path, nil, nil),
            (dottedDirectory.path, nil, nil),
            (dottedDirectory.path, "alpha.txt", dottedDirectory.appendingPathComponent("alpha.txt").path),
            (directory.appendingPathComponent("missing").path, nil, nil),
            (nil, "alpha.txt", nil),
            ("~/missing.txt", nil, ("~/missing.txt" as NSString).expandingTildeInPath),
            (
                "~",
                "alpha.txt",
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("alpha.txt").path),
        ]
        for (path, filename, expected) in cases {
            #expect(DialogService.fileToSelect(path: path, filename: filename) == expected)
        }
    }

    @Test(arguments: ["column", "icon", "list", "table"])
    func `Selected elements prove each view shape`(view: String) async throws {
        let item = Self.item(view: view, name: "ALPHA.TXT", selected: true)
        let panel = Self.panel(children: [item])
        #expect(try await Self.hasSelection(panel))
        let fixture = try SelectionFixture(panel: panel)
        #expect(try await fixture.service().fileDialogHasSelectedFile(
            "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget()))
    }

    @Test(arguments: ["AXSelectedChildren", "AXSelectedRows"])
    func `Container selection attributes prove unflagged descendants`(attribute: String) async throws {
        let item = Self.element(
            role: attribute == "AXSelectedRows" ? "AXRow" : "AXGroup",
            children: [Self.element(role: "AXCell", children: [
                Self.element(role: "AXStaticText", name: "alpha.txt"),
            ])])
        let container = Self.element(role: attribute == "AXSelectedRows" ? "AXOutline" : "AXList")
        let panel = Self.panel(children: [container])
        let fixture = try SelectionFixture(panel: panel)
        fixture.selectedItems[container] = try Self.readSelectedItems(attribute: attribute, item: item)
        #expect(try await fixture.service().fileDialogHasSelectedFile(
            "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget()))
        #expect(!fixture.deadlines.isEmpty)
        #expect(fixture.deadlines.allSatisfy { $0 == fixture.deadlines.first })
    }

    @Test(arguments: ["SideBar", "FileSidebarResults", ""])
    func `Split open excludes only a sidebar outline from reported selections`(identifier: String) async throws {
        let outline = Self.element(role: "AXOutline")
        var target = Self.element(role: "AXRow", selected: true)
        target.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        var extra = Self.element(role: "AXRow")
        let location = identifier == "SideBar" ? "file:///files/" : "file:///files/extra.txt"
        extra.attributes?["AXURL"] = .string(location)
        let panel = Self.panel(children: [outline, target])
        let fixture = try SelectionFixture(panel: panel)
        fixture.panelIdentifiers[outline] = identifier
        fixture.selectedItems[outline] = [extra]
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let matches = try await fixture.service().fileDialogHasSelectedFile(
                "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget())
            #expect(matches == (identifier == "SideBar"))
        }
    }

    @Test
    func `Split open refuses an additional selected row even with a matching name`() async throws {
        let container = Self.element(role: "AXOutline")
        let sidebar = Self.element(role: "AXOutline")
        let panel = Self.panel(children: [sidebar, container])
        let fixture = try SelectionFixture(panel: panel)
        fixture.panelIdentifiers[sidebar] = "sidebar"
        fixture.selectedItems[sidebar] = [Self.element(role: "AXRow", name: "Downloads")]
        var target = Self.element(role: "AXRow", name: "alpha.txt")
        target.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        fixture.selectedItems[container] = [target, Self.element(role: "AXRow", name: "extra.txt")]
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let matches = try await fixture.service().fileDialogHasSelectedFile(
                "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget())
            #expect(!matches)
        }
    }

    @Test(arguments: ["/files/alpha.txt", "/other/alpha.txt", "/files/ALPHA.TXT", ""])
    func `Split open needs the exact selected URL rather than the basename`(path: String) async throws {
        var row = Self.element(role: "AXRow", name: "alpha.txt", selected: true)
        if !path.isEmpty {
            row.attributes?["AXURL"] = .string(URL(fileURLWithPath: path).absoluteString)
        }
        let panel = Self.panel(children: [row])
        let fixture = try SelectionFixture(panel: panel)
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let matches = try await fixture.service().fileDialogHasSelectedFile(
                "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget())
            #expect(matches == (path == "/files/alpha.txt"))
        }
    }

    @Test
    func `Split open retains directory intent through navigation`() async throws {
        let driver = SelectionInputDriver()
        let panel = Self.panel(children: [Self.field(identifier: "Search"), Self.button()])
        let service = DialogService(syntheticInputDriver: driver)
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let route = try await service.navigateFileDialog(
                path: directory, filename: nil, in: panel, ensureExpanded: false, appName: nil)
            #expect(route.selectedFile == directory)
        }
    }

    @Test
    func `Split open verifies the directory reached through a symbolic link`() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = root.appendingPathComponent("target")
        let link = root.appendingPathComponent("link")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        var panel = Self.panel(children: [Self.field(identifier: "Search"), Self.button()])
        panel.attributes?["AXURL"] = .string(target.resolvingSymlinksInPath().absoluteString)
        let fixture = try SelectionFixture(panel: panel)
        let service = fixture.service()
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let route = try await service.navigateFileDialog(
                path: link.path, filename: nil, in: panel, ensureExpanded: false, appName: nil)
            let expected = try #require(route.selectedFile)
            // 移動後のリンクの張り替えで、確認対象まで変わってはいけない。
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(at: link, withDestinationURL: root)
            #expect(try await service.fileDialogHasSelectedFile(
                expected, in: panel, execution: fixture.execution, budget: Self.budget()))
        }
    }

    @Test(arguments: ["folder", "row", "container"], [false, true])
    func `Split open detects URL drift during the final selection scan`(kind: String, change: Bool) async throws {
        let folder = kind == "folder"
        let row = Self.element(role: "AXRow", selected: kind == "row")
        let outline = Self.element(role: "AXOutline")
        let tail = Self.element(role: "AXButton")
        let panel = Self.panel(children: [kind == "row" ? row : outline, tail])
        let fixture = try SelectionFixture(panel: panel)
        if kind == "container" {
            fixture.selectedItems[outline] = [row]
        }
        let path = folder ? "/files" : "/files/alpha.txt"
        var current = path
        var scans = 0
        fixture.selectionURL = { URL(fileURLWithPath: current) }
        fixture.onNode = { element in
            guard element == tail else { return }
            scans += 1
            if scans == 3, change {
                current = folder ? "/other" : "/other/alpha.txt"
            }
        }
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let matches = try await fixture.service().fileDialogHasSelectedFile(
                path, in: panel, execution: fixture.execution, budget: Self.budget())
            #expect(scans == 3)
            #expect(matches == !change)
        }
    }

    @Test(arguments: ["unchanged", "replace", "add", "clear", "selectInFolder"], [1, 2])
    func `Split open rejects selection changes during URL lookup`(change: String, changeAt: Int) async throws {
        let container = Self.element(role: "AXOutline")
        var panel = Self.panel(children: [container])
        panel.attributes?["AXURL"] = .string("file:///files/")
        let fixture = try SelectionFixture(panel: panel)
        var row = Self.element(role: "AXRow", name: "alpha.txt")
        row.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        let original = [row]
        let other = Self.element(role: "AXRow", name: "other.txt")
        let folder = change == "selectInFolder"
        fixture.selectedItems[container] = folder ? [] : original
        var urlReads = 0
        fixture.onURLRead = {
            urlReads += 1
            guard urlReads == changeAt else { return }
            switch change {
            case "replace", "selectInFolder": fixture.selectedItems[container] = [other]
            case "add": fixture.selectedItems[container] = original + [other]
            case "clear": fixture.selectedItems[container] = []
            default: break
            }
        }
        defer { fixture.onURLRead = nil }
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let matches = try await fixture.service().fileDialogHasSelectedFile(
                folder ? "/files" : "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget())
            #expect(urlReads >= changeAt)
            #expect(matches == (change == "unchanged"))
        }
    }

    @Test(arguments: ["AXSelectedRows", "AXSelectedChildren", "AXSelected"], [1, 2, 3])
    func `Split open never infers an empty folder selection from failed reads`(
        attribute: String, failures: Int) async throws
    {
        var panel = Self.panel(children: [])
        panel.attributes?["AXURL"] = .string("file:///files/")
        let fixture = try SelectionFixture(panel: panel)
        fixture.selectionRead = { _, pass, name in
            if name == attribute, (failures & pass) != 0 {
                return (nil, .cannotComplete)
            }
            return (nil, .attributeUnsupported)
        }
        let split: FileDialogInput.Boundary = { _ in }
        await FileDialogInput.$boundary.withValue(split) {
            await #expect(throws: PeekabooError.self) {
                _ = try await fixture.service().fileDialogHasSelectedFile(
                    "/files", in: panel, execution: fixture.execution, budget: Self.budget())
            }
        }
    }

    @Test
    func `Split open refuses a hidden additional selection when both scans are incomplete`() async throws {
        var row = Self.element(role: "AXRow", selected: true)
        row.attributes?["AXURL"] = .string("file:///files/alpha.txt")
        let extra = Self.element(role: "AXRow", selected: true)
        let panel = Self.panel(children: [row, extra])
        let fixture = try SelectionFixture(panel: panel)
        let target = row
        fixture.selectionRead = { element, _, name in
            guard name == "AXSelected" else { return (nil, .attributeUnsupported) }
            if element == target {
                return (kCFBooleanTrue, .success)
            }
            if element == extra {
                return (nil, .cannotComplete)
            }
            return (nil, .attributeUnsupported)
        }
        let split: FileDialogInput.Boundary = { _ in }
        await FileDialogInput.$boundary.withValue(split) {
            await #expect(throws: PeekabooError.self) {
                _ = try await fixture.service().fileDialogHasSelectedFile(
                    "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget())
            }
        }
    }

    @Test(arguments: ["file:///files/alpha.txt", "file:///other/alpha.txt", ""])
    func `Split open rechecks the URL even when the selected AX row is reused`(last: String) async throws {
        let row = Self.element(role: "AXRow", selected: true)
        let panel = Self.panel(children: [row])
        let fixture = try SelectionFixture(panel: panel)
        var first = true
        fixture.selectionURL = {
            defer { first = false }
            return first ? URL(fileURLWithPath: "/files/alpha.txt") : (last.isEmpty ? nil : URL(string: last))
        }
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let matches = try await fixture.service().fileDialogHasSelectedFile(
                "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget())
            #expect(matches == (last == "file:///files/alpha.txt"))
        }
    }

    @Test(arguments: ["file:///files/", "file:///other/files/", "", "https://example.org/files"])
    func `Split open rechecks the folder after the last empty scan`(last: String) async throws {
        let panel = Self.panel(children: [])
        let fixture = try SelectionFixture(panel: panel)
        var count = 0
        fixture.selectionURL = {
            count += 1
            return count == 1 ? URL(fileURLWithPath: "/files") : (last.isEmpty ? nil : URL(string: last))
        }
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let matches = try await fixture.service().fileDialogHasSelectedFile(
                "/files", in: panel, execution: fixture.execution, budget: Self.budget())
            #expect(matches == (last == "file:///files/"))
        }
    }

    @Test(arguments: ["/files", "/other/files", ""])
    func `Split open checks the current directory when no row is selected`(location: String) async throws {
        var panel = Self.panel(children: [])
        if !location.isEmpty {
            panel.attributes?["AXURL"] = .string(URL(fileURLWithPath: location).absoluteString)
        }
        let fixture = try SelectionFixture(panel: panel)
        let split: FileDialogInput.Boundary = { _ in }
        try await FileDialogInput.$boundary.withValue(split) {
            let matches = try await fixture.service().fileDialogHasSelectedFile(
                "/files", in: panel, execution: fixture.execution, budget: Self.budget())
            #expect(matches == (location == "/files"))
        }
    }

    @Test(arguments: ["Macintosh HD", "files", "other.txt"])
    func `Unrelated selected sidebar folder or file is refused`(name: String) async throws {
        let panel = Self.panel(children: [Self.item(view: "list", name: name, selected: true)])
        #expect(try await !Self.hasSelection(panel))
    }

    @Test
    func `A bare stem counts only when the panel displays the file that way`() async throws {
        #expect(DialogService.fileDialogSelectionNames(path: "/files/alpha.txt") { _ in "Alpha" } ==
            ["alpha.txt", "alpha"])
        #expect(DialogService.fileDialogSelectionNames(path: "/files/alpha.txt") { _ in "alpha.txt" } == ["alpha.txt"])
        #expect(try await !Self.hasSelection(Self.panel(children: [
            Self.item(view: "column", name: "alpha", selected: true),
        ])))
    }

    @Test
    func `A container reporting another selection is not walked row by row`() async throws {
        let target = Self.item(view: "column", name: "alpha.txt", selected: true)
        let container = Self.element(role: "AXList", children: [target])
        let other = Self.element(role: "AXGroup", children: [Self.element(role: "AXStaticText", name: "beta.txt")])
        let panel = Self.panel(children: [container])
        let fixture = try SelectionFixture(panel: panel)
        fixture.selectedItems[container] = try Self.readSelectedItems(attribute: "AXSelectedChildren", item: other)
        #expect(try await !fixture.service().fileDialogHasSelectedFile(
            "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget()))
    }

    @Test
    func `Unselected matching file and enabled button do not prove selection`() async throws {
        let panel = Self.panel(children: [
            Self.item(view: "column", name: "alpha.txt", selected: false), Self.button(),
        ])
        #expect(try await !Self.hasSelection(panel))
    }

    @Test(arguments: [false, true])
    func `Nested structural dialogs and foreign roots cannot prove selection`(bounded: Bool) async throws {
        let selected = Self.item(view: "column", name: "alpha.txt", selected: true)
        let panel = Self.panel(children: [
            Self.element(role: "AXSheet", children: [selected]),
            Self.element(role: "AXApplication", children: [selected]),
            Self.element(role: "AXWindow", children: [selected]),
        ])
        if bounded {
            let fixture = try SelectionFixture(panel: panel)
            #expect(try await !fixture.service().fileDialogHasSelectedFile(
                "/files/alpha.txt", in: panel, execution: fixture.execution, budget: Self.budget()))
        } else {
            #expect(try await !Self.hasSelection(panel))
        }
    }

    @Test
    func `Selected item name search has a bounded descendant depth`() async throws {
        var item = Self.element(role: "AXStaticText", name: "alpha.txt")
        for _ in 0..<5 {
            item = Self.element(role: "AXGroup", children: [item])
        }
        var attributes = item.attributes ?? [:]
        attributes["AXSelected"] = .bool(true)
        item.attributes = attributes
        #expect(try await !Self.hasSelection(Self.panel(children: [item])))
    }

    @Test
    func `Legacy traversal stops at its node cap`() async throws {
        let children = (0..<4100).map { _ in Self.element(role: "AXGroup") } + [
            Self.item(view: "icon", name: "alpha.txt", selected: true),
        ]
        await #expect(throws: PeekabooError.self) {
            try await Self.hasSelection(Self.panel(children: children))
        }
    }

    @Test
    func `Open route types full path and refuses unverified confirmation`() async throws {
        let driver = SelectionInputDriver()
        let search = Self.field(identifier: "Search")
        let path = Self.field(identifier: "PathTextField")
        let panel = Self.panel(children: [search, path, Self.button()])
        let service = DialogService(syntheticInputDriver: driver)
        let route = try await service.navigateFileDialog(
            path: "/files",
            filename: "alpha.txt",
            in: panel,
            ensureExpanded: false,
            appName: nil,
            fileIsMissing: { _ in false })
        #expect(route.selectedFile == "/files/alpha.txt")
        #expect(route.navigation.method == "go_to_folder_file_selection")
        #expect(driver.typed == ["/files/alpha.txt"])
        #expect(driver.hotkeys == [["cmd", "shift", "g"], ["cmd", "a"]])
        #expect((search.value() as? String)?.isEmpty == true)
        #expect((path.value() as? String)?.isEmpty == true)
        do {
            _ = try await service.confirmFileDialog(in: panel, buttonText: "Open", selectedFile: route.selectedFile)
            Issue.record("Expected selection verification refusal")
        } catch let error as DialogError {
            guard case .fileSelectionNotVerified(path: "/files/alpha.txt") = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            var sequence = DesktopActionSequenceAccumulator()
            if let outcome = route.navigation.outcome {
                sequence.record(.outcome(outcome))
            }
            let failure = try #require(DialogService.preservingFileDialogFailure(
                error, after: sequence, target: nil) as? DesktopActionFailure)
            #expect(failure.outcome.state == .indeterminate)
            #expect(failure.outcome.retrySafety == .unsafe)
        }
        #expect(driver.clicks == 0)
    }

    @Test
    func `Save panel retains directory navigation and native filename entry`() async throws {
        let driver = SelectionInputDriver()
        let save = Self.field(identifier: "saveAsNameTextField")
        let panel = Self.panel(children: [save, Self.field(identifier: "Search")])
        let service = DialogService(syntheticInputDriver: driver)
        let route = try await service.navigateFileDialog(
            path: "/files/old.txt", filename: "alpha.txt", in: panel, ensureExpanded: false, appName: nil)
        #expect(route.selectedFile == nil)
        #expect(route.navigation.method == "go_to_folder")
        #expect(driver.typed == ["/files"])
        _ = try await service.updateFilename("alpha.txt", in: panel)
        #expect(driver.typed == ["/files", "alpha.txt"])
    }

    @Test
    func `A missing file is refused before any Go to Folder input`() async throws {
        let driver = SelectionInputDriver()
        let panel = Self.panel(children: [Self.field(identifier: "Search"), Self.button()])
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt").path
        do {
            _ = try await DialogService(syntheticInputDriver: driver).navigateFileDialog(
                path: missing, filename: nil, in: panel, ensureExpanded: false, appName: nil)
            Issue.record("Expected a missing-file refusal")
        } catch let DialogError.fileSelectionTargetMissing(path) {
            #expect(path == missing)
        }
        #expect(driver.typed.isEmpty)
        #expect(driver.hotkeys.isEmpty)
    }

    @Test
    func `Only a confirmed absence counts as missing`() {
        #expect(DialogService.fileDialogFileIsMissing("/nonexistent-\(UUID().uuidString)"))
        #expect(!DialogService.fileDialogFileIsMissing(FileManager.default.temporaryDirectory.path))
    }

    @Test
    func `Verified Open selection passes verification`() async throws {
        let panel = Self.panel(children: [Self.item(view: "icon", name: "alpha.txt", selected: true)])
        try await DialogService().verifyFileSelection("/files/alpha.txt", in: panel)
    }

    @Test(arguments: ["AXValue", "AXTitle", "AXDescription"])
    func `Each supported name attribute can independently prove selection`(attribute: String) async throws {
        var selected = Self.element(role: "AXImage", selected: true)
        for name in ["AXValue", "AXTitle", "AXDescription"] {
            selected.attributes?[name] = .string(name == attribute ? "alpha.txt" : "")
        }
        #expect(try await Self.hasSelection(Self.panel(children: [selected])))
    }

    @Test
    func `Selection polling observes a delayed bounded selection`() async throws {
        let item = Self.item(view: "icon", name: "alpha.txt", selected: false)
        let panel = Self.panel(children: [item])
        let fixture = try SelectionFixture(panel: panel)
        fixture.selectAfterReads = 3
        fixture.selectedItems[panel] = [item]
        try await fixture.service().verifyFileSelection("/files/alpha.txt", in: panel, execution: fixture.execution)
        #expect(fixture.reads >= 3)
    }

    private static func hasSelection(_ panel: Element) async throws -> Bool {
        try await DialogService().fileDialogHasSelectedFile("/files/alpha.txt", in: panel, budget: self.budget())
    }

    private static func budget() throws -> DialogOperationDeadline {
        try .bounded(timeoutSeconds: 5, operationName: "selection test")
    }

    private static func readSelectedItems(attribute: String, item: Element) throws -> [Element] {
        let raw = try DialogFileSelectionReader.readAttributes(budget: Self.budget()) { name in
            name == attribute ? ([item.underlyingElement] as CFArray, .success) : (nil, .noValue)
        }
        return raw.selectedItems.map { _ in item }
    }

    static func panel(children: [Element]) -> Element {
        self.element(role: "AXSheet", children: children)
    }

    private static var nextElementIdentifier: Int32 = -1_000_000

    static func element(
        role: String, name: String = "", selected: Bool = false, children: [Element] = []) -> Element
    {
        self.nextElementIdentifier -= 1
        return Element(
            AXUIElementCreateApplication(self.nextElementIdentifier),
            attributes: [
                "AXRole": .string(role), "AXSubrole": .string(""), "AXIdentifier": .string(""),
                "AXRoleDescription": .string(""), "AXTitle": .string(name), "AXValue": .string(name),
                "AXDescription": .string(name), "AXSelected": .bool(selected), "AXEnabled": .bool(true),
            ],
            children: children,
            actions: [])
    }

    private static func item(view: String, name: String, selected: Bool) -> Element {
        switch view {
        case "column":
            self.element(role: "AXBrowser", children: [self.element(role: "AXScrollArea", children: [
                self.element(role: "AXList", children: [self.element(role: "AXGroup", children: [
                    self.element(role: "AXTextField", name: name, selected: selected),
                ])]),
            ])])
        case "icon":
            self.element(role: "AXList", children: [self.element(role: "AXGroup", children: [
                self.element(role: "AXImage", name: name, selected: selected),
            ])])
        default:
            self.element(role: view == "table" ? "AXTable" : "AXOutline", children: [
                self.element(role: "AXRow", selected: selected, children: [
                    self.element(role: "AXCell", children: [self.element(role: "AXStaticText", name: name)]),
                ]),
            ])
        }
    }

    private static func field(identifier: String) -> Element {
        var field = Self.element(role: "AXTextField")
        field.attributes?["AXIdentifier"] = .string(identifier)
        field.attributes?["AXFocused"] = .bool(true)
        return field
    }

    private static func button() -> Element {
        var button = Self.element(role: "AXButton", name: "Open")
        button.attributes?["AXPosition"] = .dictionary(["x": .double(100), "y": .double(100)])
        button.attributes?["AXSize"] = .dictionary(["width": .double(80), "height": .double(24)])
        return button
    }
}

@MainActor
final class SelectionFixture {
    private let driver = SelectionInputDriver()
    var keyTaps: Int {
        self.driver.keyTaps
    }

    let execution: DialogService.FileExecution
    var children: [Element: [Element]] = [:]
    var panelIdentifiers: [Element: String] = [:]
    var selectedItems: [Element: [Element]] = [:]
    var deadlines: [ContinuousClock.Instant] = []
    var selectionURL: (@MainActor () -> URL?)?
    var onNode: (@MainActor (Element) -> Void)?
    var onURLRead: (@MainActor () -> Void)?
    var selectionRead: ((Element, Int, String) -> DialogHierarchyReader.AttributeRead)?
    var selectAfterReads = 0
    var reads = 0

    init(panel: Element) throws {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let target = try UIAutomationTarget.ExactWindow(identity: WindowMutationIdentity(
            windowID: 700,
            ownerProcessIdentifier: 42,
            ownerProcessStartIdentity: 9001,
            capturedBounds: bounds), bounds: bounds)
        let window = ServiceWindowInfo(
            windowID: 700, title: "Fixture", bounds: bounds, index: 0, mutationIdentity: target.identity)
        let proof = try WindowSelectorResolutionProof.make(
            selection: .title("Fixture"),
            candidates: [window],
            selected: window,
            processIdentity: target.identity.processIdentity)
        let evidence = try ResolvedDialogTargetEvidence(
            target: target,
            application: ServiceApplicationInfo(
                processIdentifier: 42,
                processStartIdentity: 9001,
                bundleIdentifier: "dev.peekaboo.fixture",
                name: "Fixture"),
            window: window,
            windowResolutionProof: proof)
        self.execution = try DialogService.FileExecution(
            request: DialogFileExecutionRequest(target: DialogTargetSelector(processIdentifier: 42, windowID: 700)),
            resolution: .init(
                element: panel,
                dialogIdentifier: "open-panel",
                foundVia: "fixture",
                target: target,
                window: DialogFileDialogSelectionTests.element(role: "AXWindow"),
                resolvedTarget: evidence))
    }

    func service() -> DialogService {
        var readers = DialogDiscoveryReaders()
        readers.hierarchyNode = { element, owner, budget in
            self.onNode?(element)
            #expect(owner == self.execution.target.identity.processIdentity)
            self.deadlines.append(budget.deadline)
            return DialogHierarchyNode(
                evidence: DialogElementClassifier.evidence(for: element),
                children: self.children[element] ?? element.children() ?? [])
        }
        readers.panelIdentifier = { element, _, _ in
            self.panelIdentifiers[element] ?? element.attribute(Attribute<String>("AXIdentifier")) ?? ""
        }
        readers.selectionURL = { element, _, _ in
            if let selectionURL = self.selectionURL {
                return selectionURL()
            }
            let url = element.attribute(Attribute<String>("AXURL")).flatMap { URL(string: $0) }
            self.onURLRead?()
            return url
        }
        readers.fileSelection = { element, owner, budget in
            #expect(owner == self.execution.target.identity.processIdentity)
            self.deadlines.append(budget.deadline)
            self.reads += 1
            if let read = self.selectionRead {
                let raw = try DialogFileSelectionReader.readAttributes(budget: budget) { read(element, self.reads, $0) }
                return DialogFileSelectionMetadata(
                    isSelected: raw.isSelected,
                    names: raw.names,
                    selectedItems: raw.selectedItems.map { Element($0.element) })
            }
            let metadata = DialogFileSelectionMetadata.readDirect(element)
            return DialogFileSelectionMetadata(
                isSelected: metadata.isSelected,
                names: metadata.names,
                selectedItems: self.reads >= self.selectAfterReads ? self.selectedItems[element] ?? [] : [])
        }
        let readSelection = readers.fileSelection
        let readURL = readers.selectionURL
        readers.selectionEvidence = { element, owner, budget in
            let url = try await readURL(element, owner, budget)
            return try await (readSelection(element, owner, budget), url)
        }
        return DialogService(syntheticInputDriver: self.driver, discoveryReaders: readers)
    }
}

@MainActor
final class SelectionInputDriver: SyntheticInputDriving {
    var typed: [String] = []
    var hotkeys: [[String]] = []
    var clicks = 0

    func click(at _: CGPoint, button _: MouseButton, count _: Int) throws -> DesktopActionOutcome {
        self.clicks += 1
        return .dispatchedUnverified(
            delivery: .init(mechanism: .globalEvents, mode: .foreground),
            evidence: .deliveryAccepted)
    }

    func click(
        at point: CGPoint,
        button: MouseButton,
        count: Int,
        targetProcessIdentifier _: pid_t) async throws -> DesktopActionOutcome
    {
        try self.click(at: point, button: button, count: count)
    }

    func move(to _: CGPoint) throws {}
    func currentLocation() -> CGPoint? {
        nil
    }

    func pressHold(at _: CGPoint, button _: MouseButton, duration _: TimeInterval) async throws {}
    func scroll(deltaX _: Double, deltaY _: Double, at _: CGPoint?) throws {}
    func type(_ text: String, delayPerCharacter _: TimeInterval) throws {
        self.typed.append(text)
    }

    var keyTaps = 0
    func tapKey(_: SpecialKey, modifiers _: CGEventFlags) throws {
        self.keyTaps += 1
    }

    func hotkey(keys: [String], holdDuration _: TimeInterval) throws {
        self.hotkeys.append(keys)
    }
}

import ApplicationServices
import AXorcist
import Foundation
import PeekabooFoundation

extension DialogService {
    struct PanelAttributes: Sendable {
        let identifier: String?
        let label: String
        let detail: String
        let enabled: Bool?

        static func copy(_ identity: DialogAXReadIdentity, _ name: String) -> DialogHierarchyReader.AttributeRead {
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(identity.element, name as CFString, &value)
            return (value, error)
        }

        init(role: String, read: (String) throws -> DialogHierarchyReader.AttributeRead) throws {
            func text(_ name: String) throws -> String? {
                let (value, error) = try read(name)
                // 表示属性だけは AXorcist と同じく装飾付き文字列も読む。識別子は通常の文字列に限る。
                if error == .success, name != "AXIdentifier", let attributed = value as? NSAttributedString {
                    return attributed.string
                }
                // 別のボタンの数値状態は表示名ではない。通信失敗や未知の型は引き続き拒否する。
                if error == .success, name == "AXValue", value is NSNumber {
                    return nil
                }
                return try DialogHierarchyReader.attributeValue(value, error: error)
            }

            self.identifier = try text("AXIdentifier")
            if ["AXTextField", "AXTextArea"].contains(role) {
                let (value, error) = try read("AXEnabled")
                self.enabled = try DialogHierarchyReader.attributeValue(value, error: error)
            } else {
                self.enabled = nil
            }
            // 編集可能な値は利用者の入力であり、保存用のラベルではない。
            if ["AXButton", "AXStaticText"].contains(role) {
                let raw = try text("AXTitle").flatMap { $0.isEmpty ? nil : $0 }
                    ?? text("AXLabel").flatMap { $0.isEmpty ? nil : $0 }
                    ?? text("AXValue")
                self.label = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            } else if ["AXTextField", "AXTextArea", "AXDisclosureTriangle"].contains(role) {
                self.label = try text("AXTitle").flatMap { $0.isEmpty ? nil : $0 } ?? text("AXLabel") ?? ""
            } else {
                self.label = ""
            }
            self.detail = role == "AXDisclosureTriangle" ? try text("AXDescription") ?? "" : ""
        }
    }
}

@MainActor
extension DialogService {
    func withOpenPanelInput(
        execution: FileExecution?,
        requested: String,
        access: ButtonAccess = ButtonAccess(),
        operation: @MainActor () async throws -> DialogActionResult) async throws -> DialogActionResult
    {
        guard let boundary = FileDialogInput.boundary else { return try await operation() }
        guard let execution else { throw self.targetUnavailable("Open panel target is missing.") }
        // 通常のファイル操作は保存も扱う。分割操作だけは展開前と各入力の再開時に同じパネルを検査する。
        try await self.requireOpenPanel(execution, requested: requested, access: access)
        let checked: FileDialogInput.Boundary = { phase in
            try await boundary(phase)
            if phase == .input {
                try await self.requireOpenPanel(execution, requested: requested, access: access)
            }
        }
        return try await FileDialogInput.$boundary.withValue(checked) { try await operation() }
    }

    struct PanelIO {
        var resolve: @MainActor (DialogService, DialogTargetSelector) async throws -> FileDialogElementResolution = {
            try await $0.resolveFileDialogElementResolution(target: $1, revalidate: false)
        }

        var buttons = ButtonAccess()
        var write: @MainActor (DialogService, String, Element) throws -> DesktopActionOutcome? = {
            try $0.setFileDialogValue($1, field: $2)
        }
    }

    struct Disclosure {
        let element: Element
        let title: String
        let detail: String

        /// AXorcist の要素比較は MainActor に限られるため、非隔離の Equatable 合成を使わない。
        @MainActor
        func matches(_ other: Disclosure) -> Bool {
            self.element == other.element && self.title == other.title && self.detail == other.detail
        }
    }

    struct PanelScan {
        var buttons: [(Element, PanelAttributes)] = []
        var fields: [Element] = []
        var pathFields: [Element] = []
        var pathFieldEnabled = false
        var disclosure: Disclosure?
        var sheet: Element?
        var sheetFields: [Element] = []
        var fieldEnabled = false
        var identified = false
        var search = false
        var sidebar = false
        var pathBar = false
    }

    private func requireOpenPanel(_ execution: FileExecution, requested: String, access: ButtonAccess) async throws {
        let budget = try DialogOperationDeadline.resolve(operationName: "open panel validation")
        let scan = try await self.scanPanel(execution, access: access, budget: budget)
        if let expected = execution.navigationSheet {
            guard scan.sheet == expected.dialog, scan.sheetFields == [expected.field],
                  scan.fieldEnabled
            else { throw self.targetUnavailable("Go to Folder sheet or field changed before input.") }
        } else if scan.sheet != nil {
            throw self.targetUnavailable("Unexpected sheet over the Open panel.")
        }
        let (_, action) = try await self.openButton(
            in: scan.buttons,
            requested: requested,
            preparingPanel: true,
            execution: execution,
            access: access,
            budget: budget)
        let cancels = scan.buttons.filter { ["Cancel", "キャンセル"].contains($0.1.label) }
        let nativePair = action.identifier == "OKButton" && cancels.first?.1.identifier?.lowercased() == "cancelbutton"
        guard cancels.count == 1, scan.identified || nativePair || (scan.search && scan.sidebar && scan.pathBar) else {
            throw self.targetUnavailable("Cannot identify an Open panel.")
        }
        try budget.check()
        execution.disclosure = scan.disclosure
    }

    /// 選択行の検証とは別にパネルの操作部だけを読む。子シートは親の確認ボタンを借りられない。
    static func isPanelContent(_ role: String) -> Bool {
        ["AXTable", "AXOutline", "AXRow", "AXList", "AXGrid"].contains(role)
    }

    /// 部分一致でファイル一覧まで除外すると、追加選択を見落としてしまう。
    static func isSidebarOutline(role: String, identifier: String) -> Bool {
        role == "AXOutline" && identifier.lowercased() == "sidebar"
    }

    func scanPanel(
        _ execution: FileExecution,
        access: ButtonAccess,
        budget: DialogOperationDeadline) async throws -> PanelScan
    {
        let root = execution.resolution.element
        let owner = execution.target.identity.processIdentity
        let native = DialogNativePanel(root: root)
        var scan = PanelScan()
        var visited: Set<Element> = []
        var stack: [(Element, Element?, Bool)] = [(root, nil, false)]
        while let (element, parent, child) = stack.popLast() {
            try budget.check()
            guard visited.insert(element).inserted else { continue }
            let reader = native.isColumnContent(element, parent: parent) ? self.discoveryReaders.columnNode : self
                .discoveryReaders.hierarchyNode
            let node = try await reader(element, owner, budget)
            let evidence = node.evidence
            if ["AXBrowser", "AXScrollArea"].contains(evidence.role) {
                try await native.record(
                    element,
                    parent: parent,
                    node: node,
                    readers: self.discoveryReaders,
                    owner: owner,
                    budget: budget)
            }
            let attributes = try await access.attributes(
                element,
                role: evidence.role,
                execution: execution,
                budget: budget)
            try budget.check()
            let identifier = attributes.identifier ?? evidence.identifier
            try self.rejectSaveControl(evidence, identifier: identifier.lowercased(), label: attributes.label)
            let dialog = element != root && DialogElementClassifier.isStructuralDialog(evidence)
            if dialog {
                guard scan.sheet == nil, evidence.role == "AXSheet", identifier == "GoToWindow" else {
                    throw self.targetUnavailable("Unexpected dialog over the Open panel.")
                }
                scan.sheet = element
            } else if element != root, ["AXApplication", "AXWindow"].contains(evidence.role) {
                continue
            } else if child {
                if ["AXTextField", "AXTextArea"].contains(evidence.role) {
                    // 同じ AX 要素のまま移動欄が保存欄に変わる場合も、各再開時に拒否する。
                    guard identifier == "PathTextField",
                          !["AXSecureTextField", "AXSearchField"].contains(evidence.subrole)
                    else {
                        throw self.targetUnavailable("Unexpected field in Go to Folder.")
                    }
                    scan.sheetFields.append(element)
                    scan.fieldEnabled = attributes.enabled == true
                }
            } else {
                try self.recordControl(element, root: root, evidence: evidence, attributes: attributes, scan: &scan)
            }
            if Self.isPanelContent(evidence.role) {
                continue
            }
            stack.append(contentsOf: node.children.reversed().map { ($0, element, child || dialog) })
        }
        try budget.check()
        return scan
    }

    private func rejectSaveControl(_ evidence: DialogElementEvidence, identifier: String, label: String) throws {
        guard evidence.subrole != "AXSaveDialog", !identifier.contains("nssavepanel"),
              !identifier.contains("save-panel"), identifier != "saveasnametextfield"
        else { throw self.targetUnavailable("Save panel or filename field detected.") }
        if evidence.role == "AXButton",
           ["保存", "書き出す", "save", "export", "save as"].contains(self.normalizedDialogButtonTitle(label))
        {
            throw self.targetUnavailable("Save action in file panel.")
        }
        if ["AXStaticText", "AXTextField", "AXTextArea"].contains(evidence.role),
           let last = label.last, [":", "："].contains(last),
           ["名前", "name", "save as"].contains(label.dropLast().trimmingCharacters(in: .whitespaces).lowercased())
        {
            throw self.targetUnavailable("Save name label detected.")
        }
    }

    private func recordControl(
        _ element: Element,
        root: Element,
        evidence: DialogElementEvidence,
        attributes: PanelAttributes,
        scan: inout PanelScan) throws
    {
        let identifier = (attributes.identifier ?? evidence.identifier).lowercased()
        if element == root {
            let title = self.normalizedDialogButtonTitle(evidence.title)
            // Open の窓題は選択目的（Export Destination、保存先を選択）にもなる。
            let customOpen = evidence.subrole == "AXOpenDialog" && !["save", "save as", "export", "保存", "書き出す"]
                .contains(title)
            guard !title.hasPrefix("save as "),
                  customOpen ||
                  (!title.hasPrefix("save") && !title.hasPrefix("export") && !title.contains("保存") && !title
                      .contains("書き出"))
            else {
                throw self.targetUnavailable("Save panel title detected.")
            }
            scan.identified = evidence.subrole == "AXOpenDialog" || identifier.contains("nsopenpanel") || identifier
                .contains("open-panel")
        }
        if evidence.subrole == "AXSearchField" {
            scan.search = true
        }
        if Self.isSidebarOutline(role: evidence.role, identifier: identifier) {
            scan.sidebar = true
        }
        if identifier.contains("pathbar") || identifier.contains("path-bar") {
            scan.pathBar = true
        }
        if evidence.role == "AXButton" {
            scan.buttons.append((element, attributes))
        }
        if ["AXTextField", "AXTextArea"].contains(evidence.role) {
            if (attributes.identifier ?? evidence.identifier) == "PathTextField" {
                scan.pathFields.append(element)
                scan.pathFieldEnabled = attributes.enabled == true &&
                    !["AXSecureTextField", "AXSearchField"].contains(evidence.subrole)
            }
            scan.fields.append(element)
        }
        if scan.disclosure == nil,
           evidence.role == "AXDisclosureTriangle" || identifier.contains("disclosure") || identifier
               .contains("showdetails") || identifier.contains("hidedetails") || attributes.label.lowercased()
               .contains("show details")
        {
            scan.disclosure = Disclosure(
                element: element,
                title: attributes.label.lowercased(),
                detail: attributes.detail.lowercased())
        }
    }
}

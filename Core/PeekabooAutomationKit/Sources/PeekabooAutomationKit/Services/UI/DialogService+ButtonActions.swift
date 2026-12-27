import ApplicationServices
import AXorcist
import CoreGraphics
import Foundation
import PeekabooFoundation

@MainActor
extension DialogService {
    func isSaveLikeAction(_ actionButton: String) -> Bool {
        let normalized = actionButton.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.contains("save") || normalized.contains("export")
    }

    func normalizedDialogButtonTitle(_ title: String) -> String {
        title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .lowercased()
    }

    struct ButtonAccess {
        var read: @MainActor (Element, String) -> DialogHierarchyReader.AttributeRead = { element, name in
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element.underlyingElement, name as CFString, &value)
            return (value, error)
        }

        @MainActor
        func text(_ element: Element, _ name: String) throws -> String? {
            let (value, error) = self.read(element, name)
            return try DialogHierarchyReader.attributeValue(value, error: error)
        }

        @MainActor
        func label(_ element: Element) throws -> String {
            // Molt の openPanel と同じ表示優先順。通信失敗は非提供と違い、下位属性で補わない。
            let raw = try self.text(element, "AXTitle").flatMap { $0.isEmpty ? nil : $0 }
                ?? self.text(element, "AXLabel").flatMap { $0.isEmpty ? nil : $0 }
                ?? self.text(element, "AXValue")
            return raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        var refresh: @MainActor (DialogService, FileExecution) async throws -> Void = { service, execution in
            _ = try await service.refreshFileExecution(execution)
        }

        var focus: @MainActor (DialogService, FileExecution?) throws -> Void = { service, execution in
            try service.requireFileExecutionFocus(execution)
        }

        var press: @MainActor (DialogService, Element, Bool) throws
            -> DesktopActionOutcome = { service, button, fallback in
                try service.pressOrClick(button, allowGlobalFallback: fallback)
            }
    }

    private struct OpenButton: Equatable {
        let title: String
        let identifier: String?

        @MainActor
        init?(_ button: Element, access: ButtonAccess) throws {
            let title = try access.label(button)
            guard ["開く", "Open", "選択", "Choose"].contains(title) else { return nil }
            self.title = title
            self.identifier = try access.text(button, "AXIdentifier")
        }
    }

    private func openButton(
        in buttons: [Element],
        requested: String,
        access: ButtonAccess) throws -> (Element, OpenButton)
    {
        // 省略も default で届く。AXTitle のない Cancel を位置で選ばず、確認ボタンを一意に絞る。
        var match: (Element, OpenButton)?
        for button in buttons {
            guard let action = try OpenButton(button, access: access) else { continue }
            guard match == nil, requested == "default" || requested == action.title else {
                throw self.targetUnavailable("Open panel action is ambiguous or changed.")
            }
            match = (button, action)
        }
        guard let match else { throw DialogError.buttonNotFound(requested) }
        return match
    }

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

    private func requireOpenPanel(_ execution: FileExecution, requested: String, access: ButtonAccess) async throws {
        let panel = execution.resolution.element
        let budget = try DialogOperationDeadline.resolve(operationName: "open panel validation")
        var buttons: [Element] = []
        var cancelIDs: [String] = []
        var identified = false
        var search = false
        var sidebar = false
        var pathBar = false
        _ = try await self.visitFileDialogTree(from: panel, execution: execution, budget: budget) { element, node in
            let evidence = node.evidence
            // 階層リーダーは通常のコントロールの識別子とタイトルを省く。
            let identifier = try (access.text(element, "AXIdentifier") ?? evidence.identifier).lowercased()
            guard evidence.subrole != "AXSaveDialog", !identifier.contains("nssavepanel"),
                  !identifier.contains("save-panel"), identifier != "saveasnametextfield"
            else {
                throw self.targetUnavailable("Save panel or filename field detected.")
            }
            if element == panel {
                let title = self.normalizedDialogButtonTitle(evidence.title)
                guard !title.hasPrefix("save"), !title.hasPrefix("export"),
                      !title.contains("保存"), !title.contains("書き出")
                else {
                    throw self.targetUnavailable("Save panel title detected.")
                }
                identified = evidence.subrole == "AXOpenDialog" || identifier.contains("nsopenpanel") ||
                    identifier.contains("open-panel")
            }
            if evidence.subrole == "AXSearchField" {
                search = true
            }
            if evidence.role == "AXOutline", identifier.contains("sidebar") {
                sidebar = true
            }
            if identifier.contains("pathbar") || identifier.contains("path-bar") {
                pathBar = true
            }
            if evidence.role == "AXButton" {
                let label = try access.label(element)
                guard !["保存", "書き出す", "save", "export", "save as"].contains(self.normalizedDialogButtonTitle(label))
                else { throw self.targetUnavailable("Save action in file panel.") }
                if ["Cancel", "キャンセル"].contains(label) {
                    cancelIDs.append(identifier)
                }
                buttons.append(element)
            } else if ["AXStaticText", "AXTextField", "AXTextArea"].contains(evidence.role) {
                let label = try access.label(element).lowercased()
                if let last = label.last, [":", "："].contains(last),
                   ["名前", "name", "save as"].contains(label.dropLast().trimmingCharacters(in: .whitespaces))
                {
                    throw self.targetUnavailable("Save name label detected.")
                }
            }
            return .descend
        }
        let (_, action) = try self.openButton(in: buttons, requested: requested, access: access)
        let nativePair = action.identifier == "OKButton" && cancelIDs == ["cancelbutton"]
        guard cancelIDs.count == 1, identified || nativePair || (search && sidebar && pathBar) else {
            throw self.targetUnavailable("Cannot identify an Open panel.")
        }
    }

    func clickButton(
        in dialog: Element,
        buttonText: String,
        allowFallbackToDefaultAction: Bool,
        allowGlobalFallback: Bool = false,
        execution: FileExecution? = nil,
        selectedFile: String? = nil,
        access: ButtonAccess = ButtonAccess()) async throws -> DialogActionResult
    {
        let buttons = try await self.fileDialogControls(in: dialog, execution: execution, role: "AXButton")
        self.logger.debug("Found \(buttons.count) buttons in dialog")

        let targetButton: Element
        let resolvedButtonTitle: String
        let resolvedButtonIdentifier: String?
        let expected: OpenButton?

        if FileDialogInput.boundary != nil {
            guard let execution, let selectedFile else {
                throw self.targetUnavailable("Open panel selection is missing.")
            }
            let (target, initial) = try self.openButton(in: buttons, requested: buttonText, access: access)
            targetButton = target
            expected = initial
            resolvedButtonTitle = initial.title
            resolvedButtonIdentifier = initial.identifier
            // 探索や選択反映の待機は済んでいる。表示確認の間に選択やボタンが変われば押さない。
            try await FileDialogInput.request()
            try await access.refresh(self, execution)
            let current = try await self.fileDialogControls(in: dialog, execution: execution, role: "AXButton")
            let (button, action) = try self.openButton(in: current, requested: buttonText, access: access)
            guard Self.sameElement(button, targetButton), action == initial
            else { throw self.targetUnavailable("Open panel button changed before dispatch.") }
            let budget = try DialogOperationDeadline.resolve(operationName: "file selection recheck")
            guard try await self.fileDialogHasSelectedFile(
                selectedFile, in: dialog, execution: execution, budget: budget)
            else { throw DialogError.fileSelectionNotVerified(path: selectedFile) }
        } else {
            guard let target = self.resolveButton(
                in: buttons, requestedTitle: buttonText, allowFallbackToDefaultAction: allowFallbackToDefaultAction)
            else { throw DialogError.buttonNotFound(buttonText) }
            targetButton = target
            expected = nil
            resolvedButtonTitle = targetButton.title() ?? buttonText
            resolvedButtonIdentifier = targetButton.attribute(Attribute<String>("AXIdentifier"))
        }

        self.logger.debug("Clicking button: \(resolvedButtonTitle)")
        try access.focus(self, execution)
        if execution != nil, targetButton.isEnabled() != true {
            throw self.targetUnavailable("The selected file-dialog button is no longer enabled.")
        }
        // 選択の再走査中にも同じ AX 要素の役割が変わり得る。ここから押下まで await しない。
        if let expected, try OpenButton(targetButton, access: access) != expected {
            throw self.targetUnavailable("Open panel button changed during selection verification.")
        }
        let outcome = try access.press(self, targetButton, allowGlobalFallback)

        var clickDetails: [String: String] = [
            "button": resolvedButtonTitle,
            "window": dialog.title() ?? "Dialog",
        ]
        if let resolvedButtonIdentifier, !resolvedButtonIdentifier.isEmpty {
            clickDetails["button_identifier"] = resolvedButtonIdentifier
        }

        let result = DialogActionResult(
            success: true,
            action: .clickButton,
            details: clickDetails,
            outcome: outcome)

        self.logger.info("\(AgentDisplayTokens.Status.success) Successfully clicked button: \(resolvedButtonTitle)")
        return result
    }

    func resolveButton(
        in buttons: [Element],
        requestedTitle: String,
        allowFallbackToDefaultAction: Bool) -> Element?
    {
        let identifierAttribute = Attribute<String>("AXIdentifier")
        let normalizedRequested = self.normalizedDialogButtonTitle(requestedTitle)

        if normalizedRequested != "default",
           let match = buttons.first(where: { btn in
               guard let title = btn.title() else { return false }
               return self.dialogButtonTitleMatches(title, requested: requestedTitle)
           })
        {
            return match
        }

        if normalizedRequested == "default",
           let okButton = buttons.first(where: { $0.attribute(identifierAttribute) == "OKButton" })
        {
            return okButton
        }

        if self.isSaveLikeAction(requestedTitle),
           let okButton = buttons.first(where: { $0.attribute(identifierAttribute) == "OKButton" })
        {
            return okButton
        }

        if normalizedRequested == "cancel" || normalizedRequested == "close" || normalizedRequested == "dismiss",
           let cancelButton = buttons.first(where: { $0.attribute(identifierAttribute) == "CancelButton" })
        {
            return cancelButton
        }

        guard allowFallbackToDefaultAction else { return nil }
        if normalizedRequested != "default" {
            guard self.isSaveLikeAction(requestedTitle) else { return nil }
        }

        if let defaultButton = buttons.first(where: { btn in
            (btn.attribute(Attribute<Bool>("AXDefault")) ?? false) && (btn.isEnabled() ?? true)
        }) {
            return defaultButton
        }

        let enabledNonCancel = buttons.filter { btn in
            (btn.isEnabled() ?? true) && !self.isCancelLikeButtonTitle(btn.title())
        }

        if enabledNonCancel.count == 1 {
            return enabledNonCancel[0]
        }

        // Prefer the visually rightmost enabled non-cancel button (common in NSOpenPanel/NSSavePanel).
        let positioned = enabledNonCancel.compactMap { button -> (element: Element, x: CGFloat)? in
            guard let position = button.position() else { return nil }
            return (element: button, x: position.x)
        }
        return positioned.max(by: { $0.x < $1.x })?.element
    }

    private func dialogButtonTitleMatches(_ candidate: String, requested: String) -> Bool {
        if candidate == requested {
            return true
        }
        if candidate.contains(requested) {
            return true
        }

        let normalizedCandidate = self.normalizedDialogButtonTitle(candidate)
        let normalizedRequested = self.normalizedDialogButtonTitle(requested)

        if normalizedCandidate == normalizedRequested {
            return true
        }
        if normalizedCandidate.contains(normalizedRequested) {
            return true
        }

        return false
    }

    private func isCancelLikeButtonTitle(_ title: String?) -> Bool {
        guard let title else { return false }
        let normalized = self.normalizedDialogButtonTitle(title)
        return normalized == "cancel" || normalized == "close" || normalized == "dismiss"
    }
}

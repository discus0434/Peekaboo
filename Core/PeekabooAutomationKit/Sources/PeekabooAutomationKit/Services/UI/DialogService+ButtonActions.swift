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
        var copy: @Sendable (DialogAXReadIdentity, String) -> DialogHierarchyReader.AttributeRead = PanelAttributes.copy
        var read: (@MainActor (Element, String) -> DialogHierarchyReader.AttributeRead)?
        var dispatchRead: (@MainActor (Element, String, Float) throws -> DialogHierarchyReader.AttributeRead)?

        @MainActor
        func dispatchAttribute(_ button: Element, _ name: String, budget: DialogOperationDeadline) throws
            -> DialogHierarchyReader.AttributeRead
        {
            try budget.check()
            // 探索と同じ 50ms を上限に、同期 AX 通信ごとに残り時間を取り直す。
            let timeout = min(0.05, Float(budget.remainingSeconds))
            guard timeout > 0 else { throw budget.timeoutError }
            if let dispatchRead {
                return try dispatchRead(button, name, timeout)
            }
            if let read {
                if name == "AXEnabled" {
                    // 注入された読取ではキャッシュだけを使い、実機への照会に戻らない。
                    guard case let .bool(enabled)? = button.attributes?[name] else { return (nil, .noValue) }
                    return (NSNumber(value: enabled), .success)
                }
                return read(button, name)
            }
            return try button.withMessagingTimeout(timeout) { bounded in
                self.copy(DialogAXReadIdentity(element: bounded.underlyingElement), name)
            }
        }

        @MainActor
        func attributes(
            _ element: Element,
            role: String,
            execution: FileExecution,
            budget: DialogOperationDeadline) async throws -> PanelAttributes
        {
            try budget.check()
            if let read {
                return try PanelAttributes(role: role) { read(element, $0) }
            }
            let identity = DialogAXReadIdentity(element: element.underlyingElement)
            let copy = self.copy
            return try await DialogAXReadRunner.run(owner: execution.target.identity.processIdentity, budget: budget) {
                try PanelAttributes(role: role) { name in
                    try budget.check()
                    return copy(identity, name)
                }
            }
        }

        /// Import などが既定でも、補助の Choose だけが許可名に一致することがある。
        nonisolated static func matchesDefault(
            _ result: DialogHierarchyReader.AttributeRead,
            button: DialogAXReadIdentity,
            nativeOKButton: Bool) -> Bool
        {
            // NSOpenPanel は選択後も既定値が空になる。通信失敗や別の既定値は標準 ID で上書きしない。
            if nativeOKButton, result.error == .noValue {
                return true
            }
            guard result.error == .success, let value = result.value,
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
            return CFEqual(value, button.element)
        }

        @MainActor
        func isDefaultButton(
            _ button: Element,
            nativeOKButton: Bool,
            execution: FileExecution,
            budget: DialogOperationDeadline) async throws
            -> Bool
        {
            let panel = execution.resolution.element
            let candidate = DialogAXReadIdentity(element: button.underlyingElement)
            try budget.check()
            if let read {
                return Self.matchesDefault(
                    read(panel, "AXDefaultButton"),
                    button: candidate,
                    nativeOKButton: nativeOKButton)
            }
            let root = DialogAXReadIdentity(element: panel.underlyingElement)
            let copy = self.copy
            return try await DialogAXReadRunner.run(owner: execution.target.identity.processIdentity, budget: budget) {
                Self.matchesDefault(
                    copy(root, "AXDefaultButton"),
                    button: candidate,
                    nativeOKButton: nativeOKButton)
            }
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

    struct OpenButton: Equatable {
        let title: String
        let identifier: String?

        init?(_ attributes: PanelAttributes) {
            guard ["開く", "Open", "選択", "Choose"].contains(attributes.label) else { return nil }
            self.title = attributes.label
            self.identifier = attributes.identifier
        }
    }

    func openButton(
        in buttons: [(Element, PanelAttributes)],
        requested: String,
        execution: FileExecution,
        access: ButtonAccess,
        budget: DialogOperationDeadline) async throws -> (Element, OpenButton)
    {
        var match: (Element, OpenButton)?
        for (button, attributes) in buttons {
            guard let action = OpenButton(attributes) else { continue }
            guard match == nil, requested == "default" || requested == action.title else {
                throw self.targetUnavailable("Open panel action is ambiguous or changed.")
            }
            match = (button, action)
        }
        guard let match else { throw DialogError.buttonNotFound(requested) }
        let nativeOK = match.1.identifier == "OKButton"
        if nativeOK, buttons.filter({ $0.1.identifier == "OKButton" }).count != 1 {
            throw self.targetUnavailable("Open panel has multiple confirmation buttons.")
        }
        guard try await access.isDefaultButton(
            match.0,
            nativeOKButton: nativeOK,
            execution: execution,
            budget: budget)
        else {
            throw self.targetUnavailable("Cannot verify the Open panel default button.")
        }
        return match
    }

    private func readOpenButton(
        in buttons: [Element],
        requested: String,
        execution: FileExecution,
        access: ButtonAccess) async throws -> (Element, OpenButton)
    {
        let budget = try DialogOperationDeadline.resolve(operationName: "open button")
        var candidates: [(Element, PanelAttributes)] = []
        for button in buttons {
            let attributes = try await access.attributes(button, role: "AXButton", execution: execution, budget: budget)
            candidates.append((button, attributes))
        }
        return try await self.openButton(
            in: candidates, requested: requested, execution: execution, access: access, budget: budget)
    }

    func clickButton(
        in dialog: Element,
        buttonText: String,
        allowFallbackToDefaultAction: Bool,
        allowGlobalFallback: Bool = false,
        execution: FileExecution? = nil,
        selectedFile: String? = nil,
        access suppliedAccess: ButtonAccess? = nil) async throws -> DialogActionResult
    {
        let access = suppliedAccess ?? self.panelIO.buttons
        let buttons = try await self.fileDialogControls(in: dialog, execution: execution, role: "AXButton")
        self.logger.debug("Found \(buttons.count) buttons in dialog")

        let targetButton: Element
        let resolvedButtonTitle: String
        let resolvedButtonIdentifier: String?
        let expected: (action: OpenButton, budget: DialogOperationDeadline)?

        if FileDialogInput.boundary != nil {
            guard let execution, let selectedFile else {
                throw self.targetUnavailable("Open panel selection is missing.")
            }
            let (target, initial) = try await self.readOpenButton(
                in: buttons, requested: buttonText, execution: execution, access: access)
            targetButton = target
            resolvedButtonTitle = initial.title
            resolvedButtonIdentifier = initial.identifier
            // 探索や選択反映の待機は済んでいる。表示確認の間に選択やボタンが変われば押さない。
            try await FileDialogInput.request()
            try await access.refresh(self, execution)
            let current = try await self.fileDialogControls(in: dialog, execution: execution, role: "AXButton")
            let (button, action) = try await self.readOpenButton(
                in: current, requested: buttonText, execution: execution, access: access)
            guard Self.sameElement(button, targetButton), action == initial
            else { throw self.targetUnavailable("Open panel button changed before dispatch.") }
            let budget = try DialogOperationDeadline.resolve(operationName: "file selection recheck")
            expected = (initial, budget)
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
        // 選択の再走査中にも同じ AX 要素の役割が変わり得る。ここから押下まで await しない。
        if let expected {
            func read(_ name: String) throws -> DialogHierarchyReader.AttributeRead {
                try access.dispatchAttribute(targetButton, name, budget: expected.budget)
            }
            let (value, error) = try read("AXEnabled")
            let enabled: Bool? = try DialogHierarchyReader.attributeValue(value, error: error)
            guard enabled == true else {
                throw self.targetUnavailable("The selected file-dialog button is no longer enabled.")
            }
            let attributes = try PanelAttributes(role: "AXButton", read: read)
            guard OpenButton(attributes) == expected.action else {
                throw self.targetUnavailable("Open panel button changed during selection verification.")
            }
            // 選択 URL を読み直す間に既定だけ変わることもある。押下前は同期・残時間内で照合する。
            let current = try access.dispatchAttribute(dialog, "AXDefaultButton", budget: expected.budget)
            guard ButtonAccess.matchesDefault(
                current,
                button: .init(element: targetButton.underlyingElement),
                nativeOKButton: attributes.identifier == "OKButton")
            else {
                throw self.targetUnavailable("Open panel default button changed before dispatch.")
            }
            try access.focus(self, execution)
            try expected.budget.check()
        } else if execution != nil, targetButton.isEnabled() != true {
            throw self.targetUnavailable("The selected file-dialog button is no longer enabled.")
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

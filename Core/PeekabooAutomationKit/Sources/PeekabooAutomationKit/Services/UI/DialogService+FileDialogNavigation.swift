import AppKit
import AXorcist
import Foundation
import PeekabooFoundation

@MainActor
extension DialogService {
    struct FileDialogNavigationResult {
        enum TargetDisposition: Equatable {
            case unchanged
            case refreshAfterExpansion
        }

        let method: String
        let outcome: DesktopActionOutcome?
        let targetDisposition: TargetDisposition
    }

    struct FileDialogPath {
        let expandedPath: String
        let directoryPath: String
        let isFile: Bool
    }

    static func fileDialogPath(
        _ path: String,
        isFilePackage: (String) -> Bool = { NSWorkspace.shared.isFilePackage(atPath: $0) }) -> FileDialogPath
    {
        let expandedPath = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expandedPath)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: expandedPath, isDirectory: &isDirectory)
        // NSOpenPanel は .app や .xpc をディレクトリではなく選択対象として扱う。
        let isFile = exists ? !isDirectory.boolValue || isFilePackage(expandedPath) : !url.pathExtension.isEmpty
        return FileDialogPath(
            expandedPath: expandedPath,
            directoryPath: isFile ? url.deletingLastPathComponent().path : expandedPath,
            isFile: isFile)
    }

    static func fileToSelect(path: String?, filename: String?) -> String? {
        guard let path else { return nil }
        let resolved = self.fileDialogPath(path)
        if let filename {
            let directory = resolved.isFile ? resolved.directoryPath : resolved.expandedPath
            return URL(fileURLWithPath: directory).appendingPathComponent(filename).path
        }
        return resolved.isFile ? resolved.expandedPath : nil
    }

    /// Only ENOENT counts: a path this process may not read can still be selectable in the panel's own process.
    nonisolated static func fileDialogFileIsMissing(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) != 0 && errno == ENOENT
    }

    func navigateFileDialog(
        path: String,
        filename: String?,
        in dialog: Element,
        ensureExpanded: Bool,
        appName: String?,
        execution: FileExecution? = nil,
        fileIsMissing: (String) -> Bool = DialogService.fileDialogFileIsMissing) async throws
        -> (navigation: FileDialogNavigationResult, selectedFile: String?)
    {
        if let file = Self.fileToSelect(path: path, filename: filename),
           try await Self.fileDialogFilenameField(in: self.fileDialogControls(
               in: dialog, execution: execution, role: "AXTextField")) == nil
        {
            // ファイル自体がリンクでも選ぶのは元の名前。親だけを移動前に固定する。
            let url = URL(fileURLWithPath: file)
            let selectedFile = FileDialogInput.boundary == nil ? file : url.deletingLastPathComponent()
                .standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
            // Go to Folder stays open on a path that does not exist, so refuse before any input.
            guard !fileIsMissing(selectedFile) else {
                throw DialogError.fileSelectionTargetMissing(path: selectedFile)
            }
            let outcome = try await self.navigateViaGoToFolder(
                path: selectedFile, dialog: dialog, appName: appName, execution: execution)
            return (FileDialogNavigationResult(
                method: "go_to_folder_file_selection", outcome: outcome, targetDisposition: .unchanged), selectedFile)
        }
        // 入力前にリンクを一度だけ解決する。待機中にリンク先が変わっても、確定対象は
        // 実際に移動に使った場所に固定する。ファイル指定なら親フォルダの一致では足りない。
        let target = Self.fileDialogPath(path)
        let requestedDirectory = URL(fileURLWithPath: target.directoryPath).standardizedFileURL
            .resolvingSymlinksInPath().path
        let navigation = try await self.navigateToDirectory(
            requestedDirectory: requestedDirectory,
            in: dialog,
            ensureExpanded: ensureExpanded,
            appName: appName,
            execution: execution)
        guard FileDialogInput.boundary != nil else { return (navigation, nil) }
        // 別指定のファイル名も検証対象。親だけを返すと未選択でも現在地の一致で確定できてしまう。
        guard target.isFile || filename != nil else { return (navigation, requestedDirectory) }
        let name = filename ?? URL(fileURLWithPath: target.expandedPath).lastPathComponent
        return (navigation, URL(fileURLWithPath: requestedDirectory).appendingPathComponent(name).path)
    }

    func ensureDialogFocus(dialog: Element, appName: String?) async throws -> DesktopActionOutcome? {
        var sequence = DesktopActionSequenceAccumulator()
        do {
            if let appName, let running = self.runningApplication(matching: appName),
               NSWorkspace.shared.frontmostApplication?.processIdentifier != running.processIdentifier
            {
                try Task.checkCancellation()
                if running.activate(options: [.activateAllWindows]) {
                    sequence.record(.outcome(.dispatchedUnverified(
                        delivery: .init(mechanism: .nativeFramework, mode: .foreground),
                        evidence: .deliveryAccepted,
                        unitCount: .one)))
                }
                try await Task.sleep(for: .milliseconds(150))
            }

            if let clickOutcome = try self.clickDialogCenterIfPossible(dialog) {
                sequence.record(.outcome(clickOutcome))
            }
            return sequence.successResolution().outcome
        } catch {
            throw Self.preservingFileDialogFailure(error, after: sequence, target: nil)
        }
    }

    func ensureFileDialogExpandedIfNeeded(
        dialog: Element,
        execution: FileExecution? = nil) async throws -> DesktopActionOutcome?
    {
        let identifierAttribute = Attribute<String>("AXIdentifier")

        func findDisclosureCandidate(in element: Element) -> Element? {
            DialogTraversal.firstUniqueDepthFirst(
                from: element,
                matching: { current in
                    if current.role() == "AXDisclosureTriangle" {
                        return true
                    }

                    let identifier = current.attribute(identifierAttribute) ?? ""
                    if identifier.localizedCaseInsensitiveContains("DISCLOSURE_TRIANGLE") ||
                        identifier.localizedCaseInsensitiveContains("DISCLOSURE") ||
                        identifier.localizedCaseInsensitiveContains("ShowDetails") ||
                        identifier.localizedCaseInsensitiveContains("HideDetails")
                    {
                        return true
                    }

                    let title = (current.title() ?? "").lowercased()
                    if title.contains("show details") || title.contains("hide details") {
                        return true
                    }

                    let description = (current.attribute(Attribute<String>("AXDescription")) ?? "").lowercased()
                    return description.contains("show details") || description.contains("hide details")
                },
                children: { self.sheetFirstTraversalChildren(for: $0) })
        }

        let candidate: Disclosure
        if FileDialogInput.boundary != nil, let execution {
            guard let current = execution.disclosure else { return nil }
            candidate = current
        } else {
            guard let current = findDisclosureCandidate(in: dialog) else { return nil }
            candidate = Disclosure(
                element: current,
                title: (current.title() ?? "").lowercased(),
                detail: (current.attribute(Attribute<String>("AXDescription")) ?? "").lowercased())
        }
        let title = candidate.title
        let description = candidate.detail
        let shouldClick = title.contains("show details") ||
            description.contains("show details") ||
            (title.isEmpty && description.isEmpty)
        guard shouldClick else { return nil }

        var sequence = DesktopActionSequenceAccumulator()
        do {
            try await FileDialogInput.request()
            try self.requireFileExecutionFocus(execution)
            if FileDialogInput.boundary != nil, execution?.disclosure?.matches(candidate) != true {
                throw self.targetUnavailable("File panel disclosure changed before dispatch.")
            }
            try sequence.record(.outcome(self.panelIO.buttons.press(self, candidate.element, true)))
            try await FileDialogInput.release()
            try await Task.sleep(for: .milliseconds(250))
            return sequence.successResolution().outcome
        } catch {
            throw Self.preservingFileDialogFailure(error, after: sequence, target: nil)
        }
    }

    private func navigateToDirectory(
        requestedDirectory: String,
        in dialog: Element,
        ensureExpanded: Bool,
        appName: String?,
        execution: FileExecution?) async throws -> FileDialogNavigationResult
    {
        var sequence = DesktopActionSequenceAccumulator()
        do {
            var dialog = dialog
            let identifierAttribute = Attribute<String>("AXIdentifier")
            let pathFieldIdentifier = "PathTextField"

            func findPathField(in element: Element) async throws -> Element? {
                if FileDialogInput.boundary != nil, let execution {
                    let budget = try DialogOperationDeadline.resolve(operationName: "panel path field")
                    let scan = try await self.scanPanel(execution, access: self.panelIO.buttons, budget: budget)
                    guard scan.sheet == nil else { throw self.targetUnavailable("Unexpected sheet over path field.") }
                    guard !scan.pathFields.isEmpty else { return nil }
                    guard scan.pathFields.count == 1, scan.pathFieldEnabled else {
                        throw self.targetUnavailable("Ambiguous or unavailable panel path field.")
                    }
                    return scan.pathFields.first
                }
                return try await self.fileDialogControls(in: element, execution: execution, role: "AXTextField")
                    .first(where: { field in
                        field.attribute(identifierAttribute) == pathFieldIdentifier
                    })
            }

            var pathField = try await findPathField(in: dialog)

            if ensureExpanded, execution == nil {
                if let outcome = try await self.ensureFileDialogExpandedIfNeeded(dialog: dialog) {
                    sequence.record(.outcome(outcome))
                }
                pathField = try await findPathField(in: dialog)
            }

            if let outcome = try await self.ensureFileDialogFocus(
                dialog: dialog, appName: appName, execution: execution)
            {
                sequence.record(.outcome(outcome))
            }

            var autoExpandedForNavigation = false
            if pathField == nil, !ensureExpanded {
                // When NSSavePanel/NSSOpenPanel is collapsed, Cmd+Shift+G (Go to Folder) is often ignored and the
                // PathTextField isn't in the AX tree. Best effort: expand once before falling back to Go to Folder.
                if let outcome = try await self.ensureFileDialogExpandedIfNeeded(dialog: dialog, execution: execution) {
                    sequence.record(.outcome(outcome))
                    autoExpandedForNavigation = true
                    if let execution {
                        dialog = try await self.refreshFileExecution(execution, allowExpansion: true).element
                    }
                    pathField = try await findPathField(in: dialog)
                }
            }

            guard let pathField else {
                if let outcome = try await self.navigateViaGoToFolder(
                    path: requestedDirectory,
                    dialog: dialog,
                    appName: appName,
                    execution: execution)
                {
                    sequence.record(.outcome(outcome))
                }
                return FileDialogNavigationResult(
                    method: autoExpandedForNavigation ? "go_to_folder+auto_expand" : "go_to_folder",
                    outcome: sequence.successResolution().outcome,
                    targetDisposition: autoExpandedForNavigation ? .refreshAfterExpansion : .unchanged)
            }

            var method = "path_textfield"

            // 同一要素でも解放中に検索欄などに変わるため、各入力の直前に用途ごと照合する。
            func requirePathField() async throws {
                guard FileDialogInput.boundary != nil else { return }
                guard let current = try await findPathField(in: dialog), Self.sameElement(current, pathField) else {
                    throw self.targetUnavailable("File panel path field changed before dispatch.")
                }
            }
            try await FileDialogInput.request()
            try await requirePathField()
            try self.requireFileExecutionFocus(execution)
            try sequence.record(.outcome(self.focusTextField(pathField)))
            try await FileDialogInput.release()
            try await FileDialogInput.request()
            if FileDialogInput.boundary != nil {
                try await requirePathField()
                try self.requireFileExecutionFocus(execution, field: pathField)
            }
            if let outcome = try self.panelIO.write(self, requestedDirectory, pathField) {
                sequence.record(.outcome(outcome))
                // Some NSSavePanel implementations don't update AXValue immediately; commit via Return below.
                method = "path_textfield_axvalue"
            } else if FileDialogInput.boundary != nil {
                // キー入力中の失焦で残りの文字が別の欄に流れるため、分割時は一括代入だけ許す。
                throw self.targetUnavailable("Panel path field cannot accept an exact path assignment.")
            } else {
                try await FileDialogInput.release()
                try await FileDialogInput.request()
                try self.requireFileExecutionFocus(execution, field: pathField)
                try sequence.record(.outcome(self.fileDialogGlobalInput(operation: "select the path field") {
                    try self.syntheticInputDriver.hotkey(keys: ["cmd", "a"], holdDuration: 0.05)
                }))
                try await FileDialogInput.release()
                try await Task.sleep(for: .milliseconds(75))
                try await FileDialogInput.request()
                try self.requireFileExecutionFocus(execution, field: pathField)
                try sequence.record(.outcome(self.typeTextValue(requestedDirectory, delay: 5000)))
                method = "path_textfield_typed"
            }
            let commit = try await self.commitPathTextField(
                path: requestedDirectory,
                requireField: { try await requirePathField() },
                requireFocus: { try self.requireFileExecutionFocus(execution, field: pathField) },
                read: { try self.panelPathValue(pathField) })
            sequence.record(.outcome(commit))
            try await FileDialogInput.release()
            try await Task.sleep(for: .milliseconds(250))

            // 分割時は Return 後に欄が消えても再送せず、確定前の選択 URL・現在地照合に任せる。
            if FileDialogInput.boundary != nil {
                return FileDialogNavigationResult(
                    method: method,
                    outcome: sequence.successResolution().outcome,
                    targetDisposition: autoExpandedForNavigation ? .refreshAfterExpansion : .unchanged)
            }
            let rawValue = pathField.value() as? String
            if let rawValue, !rawValue.isEmpty {
                let actualDirectory = URL(fileURLWithPath: rawValue)
                    .standardizedFileURL
                    .resolvingSymlinksInPath()
                    .path
                if actualDirectory != requestedDirectory {
                    self.logger.debug("PathTextField mismatch; Go to Folder.")
                    self.logger.debug("requested: \(requestedDirectory), actual: \(actualDirectory)")
                    if let outcome = try await self.navigateViaGoToFolder(
                        path: requestedDirectory,
                        dialog: dialog,
                        appName: appName,
                        execution: execution)
                    {
                        sequence.record(.outcome(outcome))
                    }
                    method += "+fallback_go_to_folder"
                }
            } else {
                self.logger.debug("PathTextField did not expose an AXValue; falling back to Go to Folder")
                if let outcome = try await self.navigateViaGoToFolder(
                    path: requestedDirectory,
                    dialog: dialog,
                    appName: appName,
                    execution: execution)
                {
                    sequence.record(.outcome(outcome))
                }
                method += "+fallback_go_to_folder"
            }

            return FileDialogNavigationResult(
                method: method,
                outcome: sequence.successResolution().outcome,
                targetDisposition: autoExpandedForNavigation ? .refreshAfterExpansion : .unchanged)
        } catch {
            throw Self.preservingFileDialogFailure(error, after: sequence, target: nil)
        }
    }

    private func panelPathValue(_ field: Element) throws -> String? {
        let budget = try DialogOperationDeadline.resolve(operationName: "panel path value")
        let (value, error) = try self.panelIO.buttons.dispatchAttribute(field, "AXValue", budget: budget)
        // 同期 AX 通信中に期限を過ぎた場合、値が一致しても Return を送らない。
        try budget.check()
        return try DialogHierarchyReader.attributeValue(value, error: error)
    }

    func commitPathTextField(
        path: String,
        requireField: @MainActor () async throws -> Void = {},
        requireFocus: @MainActor () throws -> Void,
        read: () throws -> String?) async throws -> DesktopActionOutcome
    {
        try await FileDialogInput.release()
        try await FileDialogInput.request()
        try await requireField()
        try requireFocus()
        // 解放中は同じ欄のまま編集できる。非分割では Return 後にしか値を公開しないパネルも許容する。
        if FileDialogInput.boundary != nil {
            guard try read() == path else {
                throw self.targetUnavailable("PathTextField did not retain the requested path.")
            }
            // AXValue の応答待ちに入力先が変わり得る。再走査を挟まず窓・パネル・欄を再照合する。
            try requireFocus()
            try DialogOperationDeadline.current?.check()
        }
        return try self.fileDialogGlobalInput(operation: "commit the path field") {
            try self.syntheticInputDriver.tapKey(.return, modifiers: [])
        }
    }

    private func clickDialogCenterIfPossible(_ dialog: Element) throws -> DesktopActionOutcome? {
        guard let position = dialog.position(),
              let size = dialog.size(),
              size.width > 0,
              size.height > 0
        else {
            return nil
        }

        let point = CGPoint(x: position.x + size.width / 2.0, y: position.y + size.height / 2.0)
        return try self.fileDialogGlobalPointerClick(at: point, operation: "focus the file dialog")
    }

    private func navigateViaGoToFolder(
        path: String,
        dialog: Element,
        appName: String?,
        execution: FileExecution?) async throws -> DesktopActionOutcome?
    {
        var sequence = DesktopActionSequenceAccumulator()
        do {
            if let outcome = try await self.ensureFileDialogFocus(
                dialog: dialog, appName: appName, execution: execution)
            {
                sequence.record(.outcome(outcome))
            }
            self.logger.debug("Navigating via Go to Folder (Cmd+Shift+G): \(path)")

            var navigationSheet: FileNavigationSheet?
            defer { execution?.navigationSheet = nil }
            let keyboardOutcome = try await self.performGoToFolderKeyboardNavigation(
                path: path,
                beforeOpen: { try self.requireFileExecutionFocus(execution) },
                beforeInput: {
                    if let execution {
                        guard let navigationSheet else {
                            throw self.targetUnavailable("Go to Folder has no retained input target.")
                        }
                        try self.requireFileNavigationSheet(navigationSheet, execution: execution)
                    }
                },
                pathField: {
                    guard execution != nil else { return nil }
                    guard let field = navigationSheet?.field, !field.isSecureTextField() else {
                        throw self.targetUnavailable("Go to Folder has no retained path field.")
                    }
                    return GoToFolderField(write: { value in
                        guard let outcome = try self.panelIO.write(self, value, field) else {
                            throw self.targetUnavailable("Go to Folder cannot accept an exact path assignment.")
                        }
                        return outcome
                    }, read: {
                        try self.panelPathValue(field)
                    })
                },
                reassertFocus: {
                    if let execution {
                        navigationSheet = try await self.resolveFileNavigationSheet(execution)
                        execution.navigationSheet = navigationSheet
                        return nil
                    }
                    return try await self.ensureDialogFocus(dialog: dialog, appName: appName)
                })
            sequence.record(.outcome(keyboardOutcome))
            try await Task.sleep(for: .milliseconds(450))
            if let execution, let navigationSheet {
                try await self.waitForFileNavigationSheetToClose(navigationSheet, execution: execution)
                try self.requireFileExecutionFocus(execution)
            }
            return sequence.successResolution().outcome
        } catch {
            throw Self.preservingFileDialogFailure(error, after: sequence, target: nil)
        }
    }

    func waitForFileNavigationSheetToClose(
        _ sheet: FileNavigationSheet,
        execution: FileExecution,
        timeout: Duration = .seconds(3),
        pollInterval: Duration = .milliseconds(50),
        presence: (Element, Element) -> DialogPresence = { DialogService.rawElementPresence($0, in: $1) }) async throws
    {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        // macOS also detaches the Go to Folder sheet asynchronously after committing the path.
        while true {
            try Task.checkCancellation()
            if FileDialogInput.boundary != nil {
                let budget = try DialogOperationDeadline.resolve(operationName: "Go to Folder dismissal")
                let scan = try await self.scanPanel(execution, access: self.panelIO.buttons, budget: budget)
                if scan.sheet == nil {
                    return
                }
                guard scan.sheet == sheet.dialog else { throw self.targetUnavailable("Go to Folder was replaced.") }
            } else if presence(sheet.dialog, execution.resolution.element) == .absent {
                return
            }
            let now = ContinuousClock.now
            guard now < deadline else { break }
            try await Task.sleep(for: min(pollInterval, now.duration(to: deadline)))
            guard ContinuousClock.now < deadline else { break }
        }
        throw self.targetUnavailable("Go to Folder did not close after committing the requested path.")
    }

    struct GoToFolderField {
        let write: @MainActor (String) throws -> DesktopActionOutcome
        let read: @MainActor () throws -> String?
    }

    func performGoToFolderKeyboardNavigation(
        path: String,
        beforeOpen: () throws -> Void = {},
        beforeInput: () throws -> Void = {},
        pathField: () throws -> GoToFolderField? = { nil },
        reassertFocus: () async throws -> DesktopActionOutcome?) async throws -> DesktopActionOutcome
    {
        var sequence = DesktopActionSequenceAccumulator()
        do {
            try await FileDialogInput.request()
            try beforeOpen()
            try sequence.record(.outcome(self.fileDialogGlobalInput(operation: "open Go to Folder") {
                try self.syntheticInputDriver.hotkey(keys: ["cmd", "shift", "g"], holdDuration: 0.05)
            }))
            try await FileDialogInput.release()
            try await Task.sleep(for: .milliseconds(250))
            if let outcome = try await reassertFocus() {
                sequence.record(.outcome(outcome))
            }
            try await FileDialogInput.request()
            try beforeInput()
            // 対象指定だけでは分割操作とは限らない。非分割では AXValue が書けない欄もキーで操作する。
            let field = FileDialogInput.boundary == nil ? nil : try pathField()
            if let field {
                // キー送出では先頭の「/」が別の文字になる実例がある。保持した欄に一括で書き、
                // 失敗時もキーボードで再送しない。欄を保持しない従来の操作は別経路のままにする。
                try sequence.record(.outcome(field.write(path)))
            } else {
                try sequence.record(.outcome(self.fileDialogGlobalInput(operation: "select Go to Folder text") {
                    try self.syntheticInputDriver.hotkey(keys: ["cmd", "a"], holdDuration: 0.05)
                }))
                try await FileDialogInput.release()
                try await Task.sleep(for: .milliseconds(75))
                try await FileDialogInput.request()
                try beforeInput()
                try sequence.record(.outcome(self.typeTextValue(path, delay: 5000)))
            }
            try await FileDialogInput.release()
            try await FileDialogInput.request()
            try beforeInput()
            // 解放中に利用者が編集できる。再開後に実際の値を読み直してから確定する。
            if let field {
                guard try field.read() == path else {
                    throw self.targetUnavailable("Go to Folder did not retain the requested path.")
                }
                // 値が一致しても読取中にシートが失焦していれば Return は別の相手に届く。
                try beforeInput()
                try DialogOperationDeadline.current?.check()
            }
            try sequence.record(.outcome(self.fileDialogGlobalInput(operation: "commit Go to Folder") {
                try self.syntheticInputDriver.tapKey(.return, modifiers: [])
            }))
            try await FileDialogInput.release()
            guard let outcome = sequence.successResolution().outcome else {
                throw DesktopActionFailure.indeterminate(
                    evidence: .completionUnknown,
                    message: "Go to Folder completed without a canonical input outcome.",
                    hint: "Observe the file dialog before retrying.")
            }
            return outcome
        } catch {
            throw Self.preservingFileDialogFailure(error, after: sequence, target: nil)
        }
    }
}

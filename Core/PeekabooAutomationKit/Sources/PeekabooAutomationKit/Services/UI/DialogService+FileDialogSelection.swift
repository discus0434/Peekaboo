import AXorcist
import Foundation
import PeekabooFoundation

@MainActor
extension DialogService {
    func fileSelectionMetadata(
        _ element: Element,
        execution: FileExecution?,
        budget: DialogOperationDeadline) async throws -> DialogFileSelectionMetadata
    {
        if let execution {
            return try await self.discoveryReaders.fileSelection(
                element, execution.target.identity.processIdentity, budget)
        }
        return DialogFileSelectionMetadata.readDirect(element)
    }

    /// A bare stem counts only when the panel would display it, so a parent folder named like the file is not evidence.
    nonisolated static func fileDialogSelectionNames(
        path: String,
        displayName: (String) -> String = { FileManager.default.displayName(atPath: $0) }) -> Set<String>
    {
        [URL(fileURLWithPath: path).lastPathComponent.lowercased(), displayName(path).lowercased()]
    }

    func fileDialogHasSelectedFile(
        _ path: String,
        in dialog: Element,
        execution: FileExecution? = nil,
        budget: DialogOperationDeadline) async throws -> Bool
    {
        if FileDialogInput.boundary != nil {
            guard let execution else { return false }
            return try await self.hasExactSelection(path, in: dialog, execution: execution, budget: budget)
        }
        let names = Self.fileDialogSelectionNames(path: path)
        return try await self.visitFileDialogTree(from: dialog, execution: execution, budget: budget) { element, _ in
            let metadata = try await self.fileSelectionMetadata(element, execution: execution, budget: budget)
            let selectedItems = metadata.selectedItems + (metadata.isSelected ? [element] : [])
            for item in selectedItems {
                let matches = try await self.visitFileDialogTree(
                    from: item,
                    execution: execution,
                    budget: budget,
                    maximumDepth: 4,
                    allowRootDialog: false,
                    visit: { descendant, _ in
                        let metadata = try await self.fileSelectionMetadata(
                            descendant, execution: execution, budget: budget)
                        return metadata.names.contains { names.contains($0.lowercased()) } ? .matched : .descend
                    })
                if matches {
                    return .matched
                }
            }
            // A container that reports its selection needs no row-by-row walk; large folders must fit the budget.
            return metadata.selectedItems.isEmpty ? .descend : .skipChildren
        }
    }

    private func selectedFileDialogItems(
        in dialog: Element,
        execution: FileExecution,
        budget: DialogOperationDeadline,
        finalTarget: Element? = nil) async throws -> (items: Set<Element>, deferred: Bool)
    {
        var items = Set<Element>()
        var deferred = false
        _ = try await self.visitFileDialogTree(from: dialog, execution: execution, budget: budget) { element, node in
            // サイドバーの選択は「開く」で渡される項目ではない。
            if node.evidence.subrole == "AXSourceList" {
                return .skipChildren
            }
            // 階層リーダーは AXOutline の識別子を取得しない。再走査時も現在の値を読む。
            if node.evidence.role == "AXOutline" {
                let identifier = try await self.discoveryReaders.panelIdentifier(
                    element, execution.target.identity.processIdentity, budget)
                if Self.isSidebarOutline(role: node.evidence.role, identifier: identifier) {
                    return .skipChildren
                }
            }
            // 最終走査では対象だけを末尾へ回し、残りの走査中の URL 変更を取りこぼさない。
            if element == finalTarget {
                deferred = true
                return element == dialog ? .descend : .skipChildren
            }
            let metadata = try await self.fileSelectionMetadata(element, execution: execution, budget: budget)
            // AXSelectedChildren と AXSelectedRows は同一行を返すことがある。
            items.formUnion(metadata.selectedItems)
            if metadata.isSelected {
                items.insert(element)
            }
            if items.count > 1 {
                return .matched
            }
            return metadata.selectedItems.isEmpty && !metadata.isSelected ? .descend : .skipChildren
        }
        return (items, deferred)
    }

    /// 解放中にフォルダや選択数を変えられる。表示名や最初の一致だけで確定しない。
    private func hasExactSelection(
        _ path: String,
        in dialog: Element,
        execution: FileExecution,
        budget: DialogOperationDeadline) async throws -> Bool
    {
        let items = try await self.selectedFileDialogItems(in: dialog, execution: execution, budget: budget).items
        guard items.count <= 1 else { return false }
        let owner = execution.target.identity.processIdentity
        let expected = URL(fileURLWithPath: path).standardizedFileURL.path
        var providers = Set<Element>()
        func matchesTarget(_ item: Element?) async throws -> Bool {
            providers.removeAll()
            guard let item else {
                guard !Self.fileDialogPath(path).isFile else { return false }
                providers.insert(dialog)
                return try await self.panelLocationMatches(expected, in: dialog, execution: execution, budget: budget)
            }
            var paths = Set<String>()
            _ = try await self.visitFileDialogTree(
                from: item, execution: execution, budget: budget, maximumDepth: 4, allowRootDialog: false)
            { element, _ in
                if let url = try await self.discoveryReaders.selectionURL(element, owner, budget), url.isFileURL {
                    paths.insert(url.standardizedFileURL.path)
                    providers.insert(element)
                }
                return .descend
            }
            return paths == [expected]
        }
        // 同じ AX 行が別のファイルに再利用される。空の選択でも現在地が変わり得る。
        guard try await matchesTarget(items.first) else { return false }
        let current = try await self.selectedFileDialogItems(in: dialog, execution: execution, budget: budget).items
        guard current == items, try await matchesTarget(current.first) else { return false }
        let target = current.first ?? dialog
        let final = try await self.selectedFileDialogItems(
            in: dialog, execution: execution, budget: budget, finalTarget: target)
        guard final.items.isSubset(of: items), final.deferred || final.items == items else { return false }
        for provider in providers where provider != target {
            let (_, url) = try await self.discoveryReaders.selectionEvidence(provider, owner, budget)
            guard url?.standardizedFileURL.path == expected else { return false }
        }
        let (metadata, url) = try await self.discoveryReaders.selectionEvidence(target, owner, budget)
        guard url?.standardizedFileURL.path == (providers.contains(target) ? expected : nil) else { return false }
        if items.isEmpty {
            return !metadata.isSelected && metadata.selectedItems.isEmpty
        }
        // コンテナだけが選択を公開する場合は、行の AXSelected は不要。
        return (!final.deferred || metadata.isSelected) && Set(metadata.selectedItems).isSubset(of: items)
    }

    private func panelLocationMatches(
        _ expected: String,
        in dialog: Element,
        execution: FileExecution,
        budget: DialogOperationDeadline) async throws -> Bool
    {
        let owner = execution.target.identity.processIdentity
        guard let url = try await self.discoveryReaders.selectionURL(dialog, owner, budget) else { return false }
        return url.isFileURL && url.standardizedFileURL.path == expected
    }

    func verifyFileSelection(
        _ path: String,
        in dialog: Element,
        execution: FileExecution? = nil) async throws
    {
        let budget = try DialogOperationDeadline.bounded(
            timeoutSeconds: 3,
            operationName: "file selection verification")
        do {
            repeat {
                if try await self.fileDialogHasSelectedFile(path, in: dialog, execution: execution, budget: budget) {
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            } while budget.remainingSeconds > 0
        } catch let error as PeekabooError {
            guard case .timeout = error else { throw error }
        }
        throw DialogError.fileSelectionNotVerified(path: path)
    }

    func confirmFileDialog(
        in dialog: Element,
        buttonText: String,
        selectedFile: String?,
        execution: FileExecution? = nil) async throws -> DialogActionResult
    {
        if let selectedFile {
            try await self.verifyFileSelection(selectedFile, in: dialog, execution: execution)
        }
        return try await self.clickButton(
            in: dialog,
            buttonText: buttonText,
            allowFallbackToDefaultAction: true,
            allowGlobalFallback: true,
            execution: execution,
            selectedFile: selectedFile)
    }
}

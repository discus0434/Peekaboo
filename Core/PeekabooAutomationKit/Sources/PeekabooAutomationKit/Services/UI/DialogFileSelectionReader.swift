import ApplicationServices
import AXorcist
import Foundation
import PeekabooFoundation

struct DialogFileSelectionMetadata: Sendable {
    let isSelected: Bool
    let names: [String]
    let selectedItems: [Element]

    @MainActor
    static func readDirect(_ element: Element) -> Self {
        let selected = ["AXSelectedChildren", "AXSelectedRows"].flatMap {
            element.attribute(Attribute<[AXUIElement]>($0))?.map(Element.init) ?? []
        }
        return Self(
            isSelected: element.attribute(Attribute<Bool>("AXSelected")) == true,
            names: ["AXValue", "AXTitle", "AXDescription"].compactMap {
                element.attribute(Attribute<String>($0))
            },
            selectedItems: selected)
    }
}

enum DialogFileSelectionReader {
    @MainActor
    static func read(
        _ element: Element,
        owner: ApplicationProcessIdentity,
        budget: DialogOperationDeadline) async throws -> DialogFileSelectionMetadata
    {
        let identity = DialogAXReadIdentity(element: element.underlyingElement)
        // AX ワーカーは detached なので、呼び出し元の TaskLocal はここで読む。
        let split = FileDialogInput.boundary != nil
        let raw = try await DialogAXReadRunner.run(owner: owner, budget: budget) {
            try self.readAttributes(budget: budget, split: split) { name in
                var value: CFTypeRef?
                let error = AXUIElementCopyAttributeValue(identity.element, name as CFString, &value)
                return (value, error)
            }
        }
        return DialogFileSelectionMetadata(
            isSelected: raw.isSelected,
            names: raw.names,
            selectedItems: raw.selectedItems.map { Element($0.element) })
    }

    @MainActor
    static func evidence(
        _ element: Element,
        owner: ApplicationProcessIdentity,
        budget: DialogOperationDeadline) async throws -> (DialogFileSelectionMetadata, URL?)
    {
        let identity = DialogAXReadIdentity(element: element.underlyingElement)
        let (raw, url) = try await DialogAXReadRunner.run(owner: owner, budget: budget) {
            // 同じ要素の選択状態と URL を一括要求する。AX は異なる要素間の原子性を保証しない。
            let reads = try DialogHierarchyReader.readAttributes(
                ["AXSelectedChildren", "AXSelectedRows", "AXSelected", "AXURL"],
                requireBatch: true,
                budget: budget,
                copyAttributes: { names in
                    var values: CFArray?
                    let error = AXUIElementCopyMultipleAttributeValues(identity.element, names as CFArray, [], &values)
                    return (values, error)
                },
                copyAttribute: { name in
                    var value: CFTypeRef?
                    let error = AXUIElementCopyAttributeValue(identity.element, name as CFString, &value)
                    return (value, error)
                })
            let metadata = try self.readAttributes(budget: budget, split: true, includeNames: false) { name in
                reads[name] ?? (nil, .failure)
            }
            guard let location = reads["AXURL"] else {
                throw PeekabooError.accessibilityIncomplete("Missing selection URL result.")
            }
            return try (metadata, self.decodeSelectionURL(location.value, error: location.error))
        }
        return (DialogFileSelectionMetadata(
            isSelected: raw.isSelected, names: [], selectedItems: raw.selectedItems.map { Element($0.element) }), url)
    }

    @MainActor
    static func selectionURL(
        _ element: Element,
        owner: ApplicationProcessIdentity,
        budget: DialogOperationDeadline) async throws -> URL?
    {
        let identity = DialogAXReadIdentity(element: element.underlyingElement)
        return try await DialogAXReadRunner.run(owner: owner, budget: budget) {
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(identity.element, kAXURLAttribute as CFString, &value)
            return try self.decodeSelectionURL(value, error: error)
        }
    }

    static func decodeSelectionURL(_ value: CFTypeRef?, error: AXError) throws -> URL? {
        // 読取失敗を属性なしにすると、子要素の URL だけで別の行を確定し得る。
        guard let raw: CFTypeRef = try DialogHierarchyReader.attributeValue(value, error: error) else { return nil }
        let url: URL? = if let text = raw as? String, text.hasPrefix("/") {
            URL(fileURLWithPath: text)
        } else if let text = raw as? String {
            URL(string: text)
        } else {
            raw as? URL
        }
        guard let url, url.isFileURL, url.path.hasPrefix("/") else {
            throw PeekabooError.accessibilityIncomplete("Open panel selection did not provide an absolute file URL.")
        }
        return url
    }

    static func readAttributes(
        budget: DialogOperationDeadline,
        split: Bool = FileDialogInput.boundary != nil,
        includeNames: Bool = true,
        copyAttribute: (String) -> DialogHierarchyReader.AttributeRead) throws -> RawMetadata
    {
        func read(_ name: String) throws -> DialogHierarchyReader.AttributeRead {
            try budget.check()
            let result = copyAttribute(name)
            try budget.check()
            return result
        }
        var names: [String] = []
        for name in ["AXValue", "AXTitle", "AXDescription"] where includeNames {
            let result = try read(name)
            if result.error == .success, let text = result.value as? String {
                names.append(text)
            }
        }
        func selection<Value>(_ name: String) throws -> Value? {
            // 期限切れは常に伝播する。非分割の表示名照合では読めた属性だけを使えるが、
            // 分割では読めない行を未選択とみなすと別の項目まで確定し得る。
            let result = try read(name)
            if split {
                return try DialogHierarchyReader.attributeValue(result.value, error: result.error)
            }
            return try? DialogHierarchyReader.attributeValue(result.value, error: result.error)
        }
        var selectedItems: [DialogAXReadIdentity] = []
        for name in ["AXSelectedChildren", "AXSelectedRows"] {
            let items: [AXUIElement]? = try selection(name)
            selectedItems += (items ?? []).map { DialogAXReadIdentity(element: $0) }
        }
        let selected: Bool? = try selection("AXSelected")
        return RawMetadata(isSelected: selected == true, names: names, selectedItems: selectedItems)
    }

    struct RawMetadata: Sendable {
        let isSelected: Bool
        let names: [String]
        let selectedItems: [DialogAXReadIdentity]
    }
}

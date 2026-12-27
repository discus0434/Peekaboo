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
        let raw = try await DialogAXReadRunner.run(owner: owner, budget: budget) {
            try self.readAttributes(budget: budget) { name in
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
    static func selectionURL(
        _ element: Element,
        owner: ApplicationProcessIdentity,
        budget: DialogOperationDeadline) async throws -> URL?
    {
        let identity = DialogAXReadIdentity(element: element.underlyingElement)
        return try await DialogAXReadRunner.run(owner: owner, budget: budget) {
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(identity.element, kAXURLAttribute as CFString, &value)
            guard error == .success, let value else { return nil }
            if let url = value as? URL {
                return url
            }
            guard let text = value as? String else { return nil }
            return text.hasPrefix("/") ? URL(fileURLWithPath: text) : URL(string: text)
        }
    }

    static func readAttributes(
        budget: DialogOperationDeadline,
        copyAttribute: (String) -> DialogHierarchyReader.AttributeRead) throws -> RawMetadata
    {
        func read(_ name: String) throws -> DialogHierarchyReader.AttributeRead {
            try budget.check()
            let result = copyAttribute(name)
            try budget.check()
            return result
        }
        var names: [String] = []
        for name in ["AXValue", "AXTitle", "AXDescription"] {
            let result = try read(name)
            if result.error == .success, let text = result.value as? String {
                names.append(text)
            }
        }
        // 読めなかった行を未選択とみなすと、現在のフォルダや複数選択を誤って確定する。
        var selectedItems: [DialogAXReadIdentity] = []
        for name in ["AXSelectedChildren", "AXSelectedRows"] {
            let result = try read(name)
            let items: [AXUIElement]? = try DialogHierarchyReader.attributeValue(result.value, error: result.error)
            selectedItems += (items ?? []).map { DialogAXReadIdentity(element: $0) }
        }
        let result = try read("AXSelected")
        let selected: Bool? = try DialogHierarchyReader.attributeValue(result.value, error: result.error)
        return RawMetadata(isSelected: selected == true, names: names, selectedItems: selectedItems)
    }

    struct RawMetadata: Sendable {
        let isSelected: Bool
        let names: [String]
        let selectedItems: [DialogAXReadIdentity]
    }
}

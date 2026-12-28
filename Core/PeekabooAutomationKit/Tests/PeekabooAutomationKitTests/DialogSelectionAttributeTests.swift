import ApplicationServices
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

@Suite("File selection attribute failures")
struct DialogSelectionAttributeTests {
    @Test
    func `Only absent URL attributes may be ignored`() throws {
        let expected = URL(fileURLWithPath: "/files/alpha.txt")
        for value in [
            expected as CFURL,
            expected.path as CFString,
            expected.absoluteString as CFString,
        ] as [CFTypeRef] {
            #expect(try DialogFileSelectionReader.decodeSelectionURL(value, error: .success) == expected)
        }
        #expect(try DialogFileSelectionReader.decodeSelectionURL(nil, error: .attributeUnsupported) == nil)
        #expect(try DialogFileSelectionReader.decodeSelectionURL(nil, error: .noValue) == nil)
        let failures: [DialogHierarchyReader.AttributeRead] = [
            (nil, .cannotComplete), (nil, .success), (kCFBooleanTrue, .success), ("alpha.txt" as CFString, .success),
        ]
        for result in failures {
            #expect(throws: PeekabooError.self) {
                try DialogFileSelectionReader.decodeSelectionURL(result.value, error: result.error)
            }
        }
    }

    @Test(arguments: ["AXSelectedChildren", "AXSelectedRows", "AXSelected"], [false, true])
    func `Only split selection requires complete attributes`(attribute: String, malformed: Bool) throws {
        let budget = try DialogOperationDeadline.bounded(timeoutSeconds: 5, operationName: "selection attributes")
        func read() throws -> DialogFileSelectionReader.RawMetadata {
            try DialogFileSelectionReader.readAttributes(budget: budget) { name in
                if name == attribute {
                    return malformed ? ("invalid" as CFString, .success) : (nil, .cannotComplete)
                }
                switch name {
                case "AXTitle": return ("alpha.txt" as CFString, .success)
                case "AXSelected": return (kCFBooleanTrue, .success)
                case "AXSelectedRows": return ([AXUIElementCreateApplication(-42)] as CFArray, .success)
                default: return (nil, .attributeUnsupported)
                }
            }
        }
        let metadata = try FileDialogInput.$boundary.withValue(nil) { try read() }
        #expect(metadata.names == ["alpha.txt"])
        #expect(metadata.isSelected == (attribute != "AXSelected"))
        #expect(metadata.selectedItems.count == (attribute == "AXSelectedRows" ? 0 : 1))

        let split: FileDialogInput.Boundary = { _ in }
        FileDialogInput.$boundary.withValue(split) {
            #expect(throws: PeekabooError.self) { try read() }
        }
    }
}

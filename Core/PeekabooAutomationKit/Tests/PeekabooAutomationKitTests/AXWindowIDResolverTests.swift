import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import PeekabooAutomationKit

struct AXWindowIDResolverTests {
    private let element = AXUIElementCreateApplication(-101)
    private let window = AXUIElementCreateApplication(-102)

    @Test
    func `direct native window identity does not query an owning window`() {
        var linkedReads = 0
        let result = AXWindowIDResolver.owningWindowID(
            of: self.element,
            windowID: { _ in 42 },
            windowAttribute: { _ in
                linkedReads += 1
                return self.window
            })

        #expect(result == 42)
        #expect(linkedReads == 0)
    }

    @Test(arguments: [CGWindowID?.none, .some(0)])
    func `web content with no direct window identifier uses its AXWindow link`(direct: CGWindowID?) {
        var linkedReads = 0
        var lookedUpElements: [AXUIElement] = []
        let result = AXWindowIDResolver.owningWindowID(
            of: self.element,
            windowID: { element in
                lookedUpElements.append(element)
                return CFEqual(element, self.window) ? 42 : direct
            },
            windowAttribute: { element in
                #expect(CFEqual(element, self.element))
                linkedReads += 1
                return self.window
            })

        #expect(result == 42)
        #expect(linkedReads == 1)
        #expect(lookedUpElements.count == 2)
        #expect(CFEqual(lookedUpElements[0], self.element))
        #expect(CFEqual(lookedUpElements[1], self.window))
    }

    @Test(arguments: [CGWindowID?.none, .some(0)])
    func `missing or unresolved AXWindow never fabricates an identity`(linked: CGWindowID?) {
        #expect(AXWindowIDResolver.owningWindowID(
            of: self.element,
            windowID: { element in CFEqual(element, self.window) ? linked : nil },
            windowAttribute: { _ in self.window }) == nil)
    }

    @Test
    func `missing and malformed owning-window attributes are refused`() {
        for value: CFTypeRef? in [nil, "not an AX element" as CFString, kCFBooleanTrue] {
            var identifierReads = 0
            let result = AXWindowIDResolver.owningWindowID(
                of: self.element,
                windowID: { _ in
                    identifierReads += 1
                    return nil
                },
                windowAttribute: { _ in value })

            #expect(result == nil)
            #expect(identifierReads == 1)
        }
    }

    @Test
    func `owning window identity is not guessed from the expected target`() {
        let actualWindowID = AXWindowIDResolver.owningWindowID(
            of: self.element,
            windowID: { element in CFEqual(element, self.window) ? 99 : nil },
            windowAttribute: { _ in self.window })

        #expect(actualWindowID == 99)
        #expect(actualWindowID != 42)
    }
}

extension AXWindowIDResolverTests {
    @Test
    func `an embedded file row belongs to its sheet but not to the document behind it`() {
        let chain: [(pid_t, String, CGWindowID?)] = [
            (42, "AXRow", 3308), (42, "AXSplitGroup", 3308), (42, "AXSheet", 3307), (42, "AXWindow", 3185),
        ]
        #expect(Self.matches(chain, target: 3307))
        #expect(!Self.matches(chain, target: 3185))
    }

    private static func matches(_ chain: [(pid_t, String, CGWindowID?)], target: CGWindowID) -> Bool {
        AXWindowIDResolver.matchesPinnedWindow(0, target: target, owner: 42) { index in
            let (pid, role, id) = chain[index]
            return (pid, role, id, index + 1 < chain.count ? index + 1 : nil)
        }
    }
}

extension AXWindowIDResolverTests {
    @Test
    func `web buttons without a native ID require a verified nearest window`() {
        let web: [(pid_t, String, CGWindowID?)] = [(42, "AXButton", nil), (42, "AXWebArea", nil)]
        #expect(Self.matches(web + [(42, "AXGroup", 71), (42, "AXWindow", 71)], target: 71))
        #expect(!Self.matches(web + [(42, "AXWindow", 72), (42, "AXWindow", 71)], target: 71))
        #expect(!Self.matches(web + [(99, "AXGroup", 71), (42, "AXWindow", 71)], target: 71))
        #expect(!Self.matches(web, target: 71))
        #expect(!Self.matches(web + [(42, "AXGroup", 72), (42, "AXWindow", 71)], target: 71))
        #expect(!Self.matches([(42, "AXButton", 72), (42, "AXSheet", 71)], target: 71))
        #expect(Self.matches([(42, "AXButton", 71)], target: 71))
        #expect(!AXWindowIDResolver.matchesPinnedWindow(0, target: 71, owner: 42) { (
            $0 == 0 ? 42 : 41,
            "AXGroup",
            nil,
            0) })
    }
}

import CoreGraphics
import Testing
@testable import PeekabooAutomationKit

@MainActor
struct MoltInputGuardTests {
    @MainActor
    private final class Focus {
        var id: CGWindowID
        init(_ id: CGWindowID) {
            self.id = id
        }
    }

    @Test
    func `focus may advance only to the pinned window`() throws {
        let first = MoltInputGuard.Window(pid: 7, id: 3, generation: 99, bounds: nil)
        let target = MoltInputGuard.Window(pid: 7, id: 5, generation: 99, bounds: nil)
        let focus = Focus(first.id)
        let session = MoltInputGuard.Session(front: first, target: target, scrollPoint: nil) { expected, _, _ in
            expected.id == focus.id
        }
        try session.validate()
        try session.validate(focusing: 5)
        focus.id = 5
        try session.validate(focusing: 5)
        focus.id = 3
        #expect(throws: MoltInputGuard.Rejected.self) { try session.validate(focusing: 5) }
        focus.id = 5
        #expect(throws: MoltInputGuard.Rejected.self) { try session.validate(focusing: 5) }
    }

    @Test
    func `switched window refuses key down after preparation`() throws {
        let target = MoltInputGuard.Window(pid: 7, id: 5, generation: 99, bounds: nil)
        let focus = Focus(target.id)
        let session = MoltInputGuard.Session(front: target, target: target, scrollPoint: nil) { expected, _, _ in
            expected.id == focus.id
        }
        var posts = 0
        try MoltInputGuard.$current.withValue(session) {
            try session.validate()
            focus.id = 6
            #expect(throws: MoltInputGuard.Rejected.self) {
                try TypeServiceSpecialKeyMapping.postKey(36, eventPoster: { _ in posts += 1 })
            }
        }
        #expect(posts == 0)
    }
}

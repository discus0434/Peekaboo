import Foundation
import MCP
import Testing
@testable import PeekabooAgentRuntime
@testable import PeekabooAutomationKit

struct MoltGuardedInputTests {
    private let front: Value = .object([
        "pid": .int(7), "window_id": .int(5), "process_start_identity_decimal": .string("9007199254740993"),
    ])

    @MainActor
    private func session(initialMatch: Bool) -> MoltInputGuard.Session {
        let window = MoltInputGuard.Window(pid: 7, id: 5, generation: 99, bounds: nil)
        return MoltInputGuard.Session(front: window, target: window, scrollPoint: nil) { _, _, point in
            initialMatch && point == nil
        }
    }

    @Test
    func `initial refusal never executes tool`() async throws {
        let session = await self.session(initialMatch: false)
        let result = try await PeekabooMCPServer.runGuardedInput(session: session) {
            Issue.record("Initial validation failed, but execution started")
            return CallTool.Result(content: [])
        }
        #expect(result.isError == true)
        #expect(result.content == [.text(text: "MOLT_GUARD_NOT_STARTED", annotations: nil, _meta: nil)])
    }

    @Test
    func `thrown dispatch refusal may have started`() async throws {
        let session = await self.session(initialMatch: true)
        let result = try await PeekabooMCPServer.runGuardedInput(session: session) {
            try await MoltInputGuard.current?.validate(at: .zero)
            return CallTool.Result(content: [])
        }
        #expect(result.isError == true)
        #expect(result.content == [.text(text: "MOLT_GUARD_REJECTED", annotations: nil, _meta: nil)])
    }

    @Test
    func `caught dispatch refusal may have started`() async throws {
        let session = await self.session(initialMatch: true)
        let result = try await PeekabooMCPServer.runGuardedInput(session: session) {
            do {
                try await MoltInputGuard.current?.validate(at: .zero)
            } catch is MoltInputGuard.Rejected {
                return CallTool.Result(content: [], isError: true)
            }
            return CallTool.Result(content: [])
        }
        #expect(result.isError == true)
        #expect(result.content == [.text(text: "MOLT_GUARD_REJECTED", annotations: nil, _meta: nil)])
    }

    @Test
    func `scroll requires pinned point and exact generation`() throws {
        guard case var .object(target) = self.front else { return }
        target["bounds"] = .object(["x": .int(5), "y": .int(6), "width": .int(30), "height": .int(20)])
        var fields: [String: Value] = [
            "name": .string("scroll"), "front": self.front, "target": .object(target),
            "args": .object(["foreground": .bool(true), "direction": .string("down")]),
        ]
        #expect(MoltGuardedInput(fields) == nil)
        fields["scrollPoint"] = .string("35,10")
        #expect(MoltGuardedInput(fields) == nil)
        fields["scrollPoint"] = .string("34,10")
        let request = try #require(MoltGuardedInput(fields))
        #expect(request.scrollPoint?.x == 34)
        target["process_start_identity_decimal"] = .string("9007199254740992")
        fields["target"] = .object(target)
        #expect(MoltGuardedInput(fields) == nil)
        target["process_start_identity_decimal"] = .int(9_007_199_254_740_993)
        fields["target"] = .object(target)
        #expect(MoltGuardedInput(fields) == nil)
    }

    @Test
    func `exact focus only`() {
        var fields: [String: Value] = [
            "name": .string("window"), "front": self.front, "target": self.front,
            "args": .object(["action": .string("focus"), "app": .string("PID:7"), "window_id": .int(5)]),
        ]
        #expect(MoltGuardedInput(fields)?.target.generation == 9_007_199_254_740_993)
        fields["args"] = .object(["action": .string("close"), "app": .string("PID:7"), "window_id": .int(5)])
        #expect(MoltGuardedInput(fields) == nil)
        fields["name"] = .string("shell")
        fields["args"] = .object(["foreground": .bool(true)])
        #expect(MoltGuardedInput(fields) == nil)
    }
}

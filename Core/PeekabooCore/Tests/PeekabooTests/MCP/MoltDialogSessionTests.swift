import Foundation
import MCP
import PeekabooAutomationKit
import Testing
@testable import PeekabooAgentRuntime

struct MoltDialogSessionTests {
    private func ticket(_ result: CallTool.Result, phase: String) throws -> String {
        let fields = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(result))
        guard case let .object(root) = fields, case let .object(meta)? = root["_meta"],
              case let .object(step)? = meta["moltDialog"], step["phase"] == .string(phase),
              case let .string(token)? = step["ticket"] else { throw CancellationError() }
        return token
    }

    @Test
    func `only the outstanding ticket resumes its own step once`() async throws {
        let session = MoltDialogSession()
        let first = try await session.start {
            try await FileDialogInput.request()
            try await FileDialogInput.release()
            return CallTool.Result(content: [], isError: false)
        }
        let token = try self.ticket(first, phase: "input")
        await #expect(throws: (any Error).self) { try await session.advance(op: "next", ticket: token) }
        await #expect(throws: (any Error).self) { try await MoltDialogSession().advance(op: "input", ticket: token) }
        let release = try await session.advance(op: "input", ticket: token)
        let second = try self.ticket(release, phase: "released")
        #expect(second != token)
        await #expect(throws: (any Error).self) { try await session.advance(op: "input", ticket: token) }
        let final = try await session.advance(op: "next", ticket: second)
        #expect(final.isError == false)
        await #expect(throws: (any Error).self) { try await session.advance(op: "next", ticket: second) }
    }

    @Test
    func `cancel drains a paused call without allowing the next input`() async throws {
        let session = MoltDialogSession()
        let first = try await session.start {
            try await FileDialogInput.request()
            Issue.record("cancel must not dispatch")
            return CallTool.Result(content: [], isError: false)
        }
        let token = try self.ticket(first, phase: "input")
        _ = try await session.advance(op: "cancel", ticket: token)
        await #expect(throws: (any Error).self) { try await session.advance(op: "input", ticket: token) }
        let final = try await session.start { CallTool.Result(content: [], isError: true) }
        #expect(final.isError == true)
    }
}

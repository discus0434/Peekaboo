import CoreGraphics
import Foundation
import Logging
import MCP
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime
@testable import PeekabooAutomationKit

struct EOFDrainingTransportTests {
    @Test(.timeLimit(.minutes(1)))
    func `pipe EOF during a real hold releases once before the error response drains`() async throws {
        let pipe = Pipe()
        let upstream = TestMCPTransport()
        let transport = EOFDrainingTransport(wrapping: upstream)
        try await transport.connect()
        let readHandle = pipe.fileHandleForReading
        let reader = Task {
            do {
                for try await line in readHandle.bytes.lines {
                    await upstream.deliver(Data(line.utf8))
                }
                await upstream.finishInput()
            } catch {
                await upstream.finishInput()
                throw error
            }
        }
        let request = Data(#"{"jsonrpc":"2.0","method":"tools/call","id":9}"#.utf8)
        try pipe.fileHandleForWriting.write(contentsOf: request + Data([10]))
        var messages = await transport.receive().makeAsyncIterator()
        let forwarded = try await messages.next()
        #expect(forwarded == request)
        let holding = CompletionProbe()
        let pointer = await HeldDragProbe()
        let input = Task {
            try await transport.runIndependentInput {
                let response = try await PeekabooMCPServer.withDragProgress(logger: .init(), send: { _, _ in }) { sink in
                    try await pointer.drag(holding: holding, sink: sink)
                }
                return PeekabooMCPServer.callToolResult(from: response, toolName: "drag")
            }
        }
        let started = await waitUntilCompleted(holding)
        try pipe.fileHandleForWriting.close()
        try await reader.value
        try #require(started)
        let result = try await input.value
        let events = await pointer.events
        #expect(events == [.mouseMoved, .leftMouseDown, .leftMouseUp])
        #expect(result.isError == true)
        let encoded = try JSONEncoder().encode(result)
        let fields = try JSONDecoder().decode([String: Value].self, from: encoded)
        guard case let .object(meta)? = fields["_meta"] else {
            Issue.record("Missing drag outcome")
            return
        }
        #expect(meta["dispatched_unit_count"] == .int(3))
        #expect(meta["mutation_dispatched"] == .bool(true))
        #expect(meta["requires_fresh_observation"] == .bool(true))
        #expect(String(decoding: encoded, as: UTF8.self).contains("Observe the exact target"))
        let response = Data(#"{"jsonrpc":"2.0","id":9,"result":"#.utf8) + encoded + Data([125])
        try await transport.send(response)
        let end = try await messages.next()
        #expect(end == nil)
        #expect(await upstream.sentMessages == [response])
    }

    @Test(.timeLimit(.minutes(1)))
    func `EOF interrupts independent input before response drain and refuses late dispatch`() async throws {
        let upstream = TestMCPTransport()
        let transport = EOFDrainingTransport(wrapping: upstream)
        try await transport.connect()
        var messages = await transport.receive().makeAsyncIterator()
        let request = Data(#"{"jsonrpc":"2.0","method":"tools/call","id":9}"#.utf8)
        await upstream.deliver(request)
        let forwarded = try await messages.next()
        #expect(forwarded == request)
        let started = CompletionProbe()
        let input = Task {
            try await transport.runIndependentInput {
                await started.markCompleted()
                try await Task.sleep(for: .seconds(5))
                return CallTool.Result(content: [])
            }
        }
        try #require(await waitUntilCompleted(started))
        await upstream.finishInput()
        let interrupted = try await input.value
        #expect(interrupted.isError == true)
        let interruptedData = try JSONEncoder().encode(interrupted)
        #expect(String(decoding: interruptedData, as: UTF8.self).contains("Observe"))
        let late = try await transport.runIndependentInput {
            Issue.record("Input started after EOF")
            return CallTool.Result(content: [])
        }
        #expect(late.isError == true)
        let lateData = try JSONEncoder().encode(late)
        #expect(String(decoding: lateData, as: UTF8.self).contains("no input was dispatched"))
        let response = Data(#"{"jsonrpc":"2.0","id":9,"result":{"isError":true,"content":[]}}"#.utf8)
        try await transport.send(response)
        let end = try await messages.next()
        #expect(end == nil)
        #expect(await upstream.sentMessages == [response])
    }

    @Test(.timeLimit(.minutes(1)))
    func `input EOF waits for the final response`() async throws {
        let upstream = TestMCPTransport()
        let transport = EOFDrainingTransport(wrapping: upstream)
        try await transport.connect()

        let requestProbe = CompletionProbe()
        let completionProbe = CompletionProbe()
        let stream = await transport.receive()
        let collectionTask = Task {
            var messages: [Data] = []
            for try await message in stream {
                messages.append(message)
                await requestProbe.markCompleted()
            }
            await completionProbe.markCompleted()
            return messages
        }
        let request = Data(#"{"jsonrpc":"2.0","method":"tools/list","id":1}"#.utf8)
        await upstream.deliver(request)
        await upstream.finishInput()

        #expect(await waitUntilCompleted(requestProbe))
        #expect(await completionProbe.isCompleted == false)

        let response = Data(#"{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}"#.utf8)
        try await transport.send(response)

        #expect(try await collectionTask.value == [request])
        #expect(await upstream.sentMessages == [response])
    }

    @Test(.timeLimit(.minutes(1)))
    func `cancelled request does not hold EOF open`() async throws {
        let upstream = TestMCPTransport()
        let transport = EOFDrainingTransport(wrapping: upstream)
        try await transport.connect()

        let stream = await transport.receive()
        let collectionTask = Task {
            var messages: [Data] = []
            for try await message in stream {
                messages.append(message)
            }
            return messages
        }
        let request = Data(#"{"jsonrpc":"2.0","method":"tools/call","params":{},"id":"work"}"#.utf8)
        let cancellation = Data(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"work"}}"#.utf8)
        await upstream.deliver(request)
        await upstream.deliver(cancellation)
        await upstream.finishInput()

        #expect(try await collectionTask.value == [request, cancellation])
    }

    @Test(.timeLimit(.minutes(1)))
    func `ID-bearing invalid request holds EOF until its error response`() async throws {
        let upstream = TestMCPTransport()
        let transport = EOFDrainingTransport(wrapping: upstream)
        try await transport.connect()

        let completionProbe = CompletionProbe()
        let stream = await transport.receive()
        let collectionTask = Task {
            var messages: [Data] = []
            for try await message in stream {
                messages.append(message)
            }
            await completionProbe.markCompleted()
            return messages
        }
        let request = Data(#"{"jsonrpc":"2.0","id":7}"#.utf8)
        await upstream.deliver(request)
        await upstream.finishInput()

        try await Task.sleep(for: .milliseconds(20))
        #expect(await completionProbe.isCompleted == false)

        let response = Data(
            #"{"jsonrpc":"2.0","id":7,"error":{"code":-32600,"message":"Invalid Request"}}"#.utf8)
        try await transport.send(response)

        #expect(try await collectionTask.value == [request])
        #expect(await upstream.sentMessages == [response])
    }

    @Test(.timeLimit(.minutes(1)))
    func `drain deadline ends an unanswered request instead of hanging forever`() async throws {
        let upstream = TestMCPTransport()
        let transport = EOFDrainingTransport(wrapping: upstream, drainTimeout: .milliseconds(25))
        try await transport.connect()

        let completionProbe = CompletionProbe()
        let stream = await transport.receive()
        let collectionTask = Task {
            var messages: [Data] = []
            for try await message in stream {
                messages.append(message)
            }
            await completionProbe.markCompleted()
            return messages
        }
        let request = Data(#"{"jsonrpc":"2.0","method":"tools/call","params":{},"id":"stuck"}"#.utf8)
        await upstream.deliver(request)
        await upstream.finishInput()

        #expect(await waitUntilCompleted(completionProbe))
        if await completionProbe.isCompleted == false {
            await transport.disconnect()
        }
        #expect(try await collectionTask.value == [request])
    }
}

private actor TestMCPTransport: Transport {
    nonisolated let logger = Logger(label: "boo.peekaboo.tests.mcp-transport")

    private let stream: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private(set) var sentMessages: [Data] = []

    init() {
        var continuation: AsyncThrowingStream<Data, any Error>.Continuation!
        self.stream = AsyncThrowingStream { continuation = $0 }
        self.continuation = continuation
    }

    func connect() async throws {}

    func disconnect() async {
        self.continuation.finish()
    }

    func send(_ data: Data) async throws {
        self.sentMessages.append(data)
    }

    func receive() -> AsyncThrowingStream<Data, any Error> {
        self.stream
    }

    func deliver(_ data: Data) {
        self.continuation.yield(data)
    }

    func finishInput() {
        self.continuation.finish()
    }
}

private actor CompletionProbe {
    private(set) var isCompleted = false

    func markCompleted() {
        self.isCompleted = true
    }
}

private func waitUntilCompleted(_ probe: CompletionProbe) async -> Bool {
    for _ in 0..<200 {
        if await probe.isCompleted {
            return true
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

@MainActor
private final class HeldDragProbe {
    private(set) var events: [CGEventType] = []

    func drag(
        holding: CompletionProbe,
        sink: AsyncStream<IndependentDragInput.Sample>.Continuation) async throws -> ToolResponse
    {
        let bounds = CGRect(x: 10, y: 20, width: 400, height: 300)
        let identity = WindowMutationIdentity(
            windowID: 88, ownerProcessIdentifier: 44001, ownerProcessStartIdentity: 77, capturedBounds: bounds)
        let driver = WindowRoutedPointerDriver(
            hasPostEventAccess: { true },
            resolveRoute: { _, _, point in .init(identity: identity, bounds: bounds, screenPoint: point) },
            routeIsCurrent: { _ in true }, processGenerationIsCurrent: { _ in true },
            stampWindowLocation: { _, _ in true }, postSkyLight: { _, _ in false },
            postPublic: { event, _ in self.events.append(event.type) },
            resolveTransport: { _ in .publicCGEvent }, sleep: { _ in })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = ExactWindowHeldPointerLifecycle(
            laneCoordinator: DesktopOperationLaneCoordinator(coordinationRootURL: root),
            pointerDriver: driver, processStartIdentityProvider: { _ in 77 },
            dragSleeper: { duration in
                await holding.markCompleted()
                try await Task.sleep(for: duration)
            })
        let request = ExactWindowDragRequest(
            snapshotID: "ps1_0123456789abcdef0123456789abcdef",
            target: try UIAutomationTarget.ExactWindow(identity: identity, bounds: bounds),
            from: CGPoint(x: 80, y: 90), to: CGPoint(x: 180, y: 190), durationMilliseconds: 100, steps: 5,
            phases: .init(holdBeforeMoveMilliseconds: 5000))
        let input = IndependentDragInput(isBackground: { _ in true }, posted: { sink.yield($0) })
        do {
            _ = try await IndependentDragInput.$current.withValue(input) {
                try await lifecycle.drag(request: request, boundTo: nil)
            }
            Issue.record("EOF must interrupt the drag")
            return .text("unexpected drop")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.state == .indeterminate)
            return try MCPToolResponseMetadataProjector.errorResponse(for: failure, invalidatedSnapshotID: nil)
        }
    }
}

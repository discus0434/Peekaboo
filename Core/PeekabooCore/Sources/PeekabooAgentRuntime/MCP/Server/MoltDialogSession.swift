import Foundation
import MCP
import PeekabooAutomationKit

/// MCP 接続ごとに、既存の排他レーンを持つファイル操作を一つだけ保持する。
/// 入力直後にも停止し、呼び出し元が警告を解除してから次の観察へ進む。
actor MoltDialogSession {
    private struct Pause {
        let phase: FileDialogInput.Phase
        let ticket: String
        let resume: CheckedContinuation<Void, any Error>
    }

    private var task: Task<Void, Never>?
    private var pause: Pause?
    private var expiry: Task<Void, Never>?
    private var reply: CheckedContinuation<CallTool.Result, any Error>?
    private var requestID: UUID?

    func start(_ operation: @escaping @Sendable () async throws -> CallTool.Result) async throws -> CallTool.Result {
        guard self.task == nil else { throw MCP.MCPError.invalidParams("File dialog already active") }
        return try await self.exchange {
            self.task = Task {
                do {
                    let result = try await FileDialogInput.$boundary.withValue({ phase in
                        try await self.suspend(at: phase)
                    }, operation: operation)
                    self.complete(.success(result))
                } catch {
                    self.complete(.failure(error))
                }
            }
        }
    }

    func advance(op: String, ticket: String) async throws -> CallTool.Result {
        guard let pause = self.pause, pause.ticket == ticket else {
            throw MCP.MCPError.invalidParams("Expired file dialog ticket")
        }
        if op == "cancel" {
            await self.stop()
            return CallTool.Result(content: [], isError: false)
        }
        guard op == (pause.phase == .input ? "input" : "next") else {
            throw MCP.MCPError.invalidParams("Wrong file dialog phase")
        }
        return try await self.exchange {
            self.expiry?.cancel()
            self.pause = nil
            pause.resume.resume()
        }
    }

    private func exchange(_ run: () -> Void) async throws -> CallTool.Result {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.requestID = id
                self.reply = continuation
                run()
            }
        } onCancel: {
            Task { await self.cancelRequest(id) }
        }
    }

    private func cancelRequest(_ id: UUID) async {
        if self.requestID == id {
            await self.stop()
        }
    }

    private func suspend(at phase: FileDialogInput.Phase) async throws {
        try Task.checkCancellation()
        guard let reply = self.reply else { throw CancellationError() }
        let ticket = UUID().uuidString
        let deadline = try DialogOperationDeadline.resolve(operationName: "file dialog input").deadline
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, any Error>) in
            self.reply = nil
            self.pause = Pause(phase: phase, ticket: ticket, resume: resume)
            // 応答を失った接続が操作レーンを永久に占有しないよう、元の期限で停止する。
            self.expiry = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                if self.pause?.ticket == ticket {
                    await self.stop()
                }
            }
            reply.resume(returning: CallTool.Result(
                content: [],
                isError: false,
                _meta: Metadata(additionalFields: [
                    "moltDialog": .object(["phase": .string(phase.rawValue), "ticket": .string(ticket)]),
                ])))
        }
    }

    private func complete(_ result: Result<CallTool.Result, any Error>) {
        self.task = nil
        self.requestID = nil
        self.expiry?.cancel()
        self.expiry = nil
        self.reply?.resume(with: result)
        self.reply = nil
    }

    func stop() async {
        guard let task = self.task else { return }
        task.cancel()
        self.expiry?.cancel()
        self.pause?.resume.resume(throwing: CancellationError())
        self.pause = nil
        await task.value
    }
}

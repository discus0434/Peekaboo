import Foundation
import MCP
import os.log
import PeekabooAutomation
import PeekabooAutomationKit
import TachikomaMCP

/// Transport types supported by the MCP server
public enum TransportType: CustomStringConvertible, Sendable {
    case stdio
    case http
    case sse

    public nonisolated var description: String {
        switch self {
        case .stdio: "stdio"
        case .http: "http"
        case .sse: "sse"
        }
    }
}

/// Peekaboo MCP Server implementation
public actor PeekabooMCPServer {
    @TaskLocal private static var toolCallServingGeneration: UUID?

    private enum StrictCallTool: MCP.Method {
        typealias Parameters = Value
        typealias Result = CallTool.Result

        static let name = CallTool.name
    }

    struct ToolCallRequest {
        let dragToken: Int?
        let name: String
        let arguments: [String: Value]

        init(params: Value) throws {
            guard case let .object(fields) = params else {
                throw MCP.MCPError.invalidParams("tools/call params must be an object")
            }
            guard case let .string(name)? = fields["name"], !name.isEmpty else {
                throw MCP.MCPError.invalidParams("tools/call requires a nonempty string name")
            }
            self.name = name

            switch fields["arguments"] {
            case nil:
                self.arguments = [:]
            case let .object(arguments):
                self.arguments = arguments
            default:
                throw MCP.MCPError.invalidParams("Tool '\(name)' arguments must be an object")
            }
            if name == "drag" || name == "click" || name == "scroll",
               let flag = self.arguments["moltIndependentInput"]
            {
                if name == "drag" {
                    guard case let .string(snapshot) = flag, !snapshot.isEmpty,
                          self.arguments["snapshot"] == flag,
                          case let .object(meta)? = fields["_meta"],
                          case let .int(token)? = meta["progressToken"]
                    else {
                        throw MCP.MCPError
                            .invalidParams("Independent drag requires its snapshot and an integer progressToken")
                    }
                    self.dragToken = token
                    return
                }
                guard case .bool = flag else {
                    throw MCP.MCPError.invalidParams("Independent click or scroll requires a boolean flag")
                }
            }
            self.dragToken = nil
        }
    }

    private let fileSession = MoltDialogSession()
    private var progressTransport: (any Transport)?
    private let server: Server
    private let toolRegistry: MCPToolRegistry
    private let logger: os.Logger
    private let toolContext: MCPToolContext
    private var servingGeneration: UUID?
    private var startupTask: Task<Void, any Error>?
    private var shutdownTask: Task<Void, Never>?
    private var acceptsToolCalls = false
    private var activeToolCalls: [UUID: Task<CallTool.Result, any Error>] = [:]
    private let serverVersion = PeekabooMCPVersion.current

    public init(
        browserHandoff: BrowserMCPHandoffGrant? = nil,
        toolFilters: ToolFilters = ToolFiltering.currentFilters()) async throws
    {
        self.logger = os.Logger(subsystem: "boo.peekaboo.mcp", category: "server")
        self.toolRegistry = await MCPToolRegistry()
        let context = try await MainActor.run {
            try MCPToolContext.makeDefaultIfConfigured()
        }
        let prepared = try await Self.prepareToolContext(
            context,
            browserHandoff: browserHandoff,
            toolFilters: toolFilters,
            logger: self.logger)
        self.toolContext = prepared.context
        self.server = Self.makeServer(name: PeekabooMCPVersion.serverName, version: PeekabooMCPVersion.current)

        await self.setupHandlers()
        await self.registerAllTools(selection: prepared.selection)
    }

    public init(
        toolContext: MCPToolContext,
        browserHandoff: BrowserMCPHandoffGrant? = nil,
        toolFilters: ToolFilters = ToolFiltering.currentFilters()) async throws
    {
        self.logger = os.Logger(subsystem: "boo.peekaboo.mcp", category: "server")
        self.toolRegistry = await MCPToolRegistry()
        let prepared = try await Self.prepareToolContext(
            toolContext,
            browserHandoff: browserHandoff,
            toolFilters: toolFilters,
            logger: self.logger)
        self.toolContext = prepared.context
        self.server = Self.makeServer(name: PeekabooMCPVersion.serverName, version: PeekabooMCPVersion.current)

        await self.setupHandlers()
        await self.registerAllTools(selection: prepared.selection)
    }

    private static func prepareToolContext(
        _ context: MCPToolContext,
        browserHandoff: BrowserMCPHandoffGrant?,
        toolFilters: ToolFilters,
        logger: os.Logger) async throws -> (context: MCPToolContext, selection: MCPToolCatalog.Selection)
    {
        let inputPolicy = await self.runtimeInputPolicy(for: context)
        let selection = await MainActor.run {
            MCPToolCatalog.selection(
                context: context,
                inputPolicy: inputPolicy,
                filters: toolFilters,
                log: { message in
                    logger.notice("\(message, privacy: .public)")
                })
        }
        let browserContext = if selection.contains("browser") || browserHandoff != nil {
            try await context.openingBrowserSession(
                named: "mcp:\(UUID().uuidString.lowercased())",
                handoff: browserHandoff)
        } else {
            context
        }
        return (
            browserContext.replacingSnapshotOwner(with: MCPToolSnapshotOwner()),
            selection)
    }

    private static func makeServer(name: String, version: String) -> Server {
        // Initialize the official MCP Server
        Server(
            name: name,
            version: version,
            capabilities: Server.Capabilities(
                prompts: .init(listChanged: false),
                resources: .init(subscribe: false, listChanged: false),
                tools: .init(listChanged: true)))
    }

    private func setupHandlers() async {
        // Tool list handler
        await self.server.withMethodHandler(ListTools.self) { [weak self] _ in
            guard let self else { return ListTools.Result(tools: []) }

            let tools = await self.toolRegistry.toolInfos()
            return ListTools.Result(tools: tools)
        }

        // Tool call handler
        await self.server.withMethodHandler(StrictCallTool.self) { [weak self] params in
            guard let self else {
                throw MCP.MCPError.methodNotFound("Server deallocated")
            }

            guard let generation = Self.toolCallServingGeneration else {
                throw MCP.MCPError.internalError("MCP request has no serving lifetime")
            }
            return try await self.handleToolCall(params, generation: generation)
        }

        // Resources list handler (empty for now, but prevents inspector errors)
        await self.server.withMethodHandler(ListResources.self) { _ in
            // Return empty resources list
            ListResources.Result(resources: [], nextCursor: nil)
        }

        // Resources read handler (returns error for now)
        await self.server.withMethodHandler(ReadResource.self) { params in
            throw MCP.MCPError.invalidParams("Resource '\(params.uri)' not found")
        }
    }

    private func handleToolCall(_ parameters: Value, generation: UUID) async throws -> CallTool.Result {
        guard self.acceptsToolCalls, self.servingGeneration == generation else {
            throw MCP.MCPError.internalError("MCP server is shutting down")
        }
        let id = UUID()
        let execution = Task { try await self.executeToolCall(parameters) }
        self.activeToolCalls[id] = execution
        defer { self.activeToolCalls[id] = nil }
        return try await withTaskCancellationHandler {
            try await execution.value
        } onCancel: {
            execution.cancel()
        }
    }

    private func executeToolCall(_ parameters: Value) async throws -> CallTool.Result {
        try Task.checkCancellation()
        let request = try ToolCallRequest(params: parameters)
        // 列挙・モデル公開はしない。旧ホストで通常の dialog が誤って一括実行されない専用名。
        if request.name == "molt_dialog_file_v1" {
            return try await self.fileStep(request.arguments)
        }
        if request.name == "molt_guarded_input_v1" {
            return try await self.guardedInput(request.arguments)
        }
        if let flag = request.arguments["moltIndependentInput"], flag != .bool(false),
           let stdio = self.progressTransport as? EOFDrainingTransport
        {
            return try await stdio.runIndependentInput {
                try await self.executeRegisteredTool(request)
            }
        }
        return try await self.executeRegisteredTool(request)
    }

    private static let inputNotStarted = CallTool.Result(
        content: [.text(text: "MOLT_GUARD_NOT_STARTED", annotations: nil, _meta: nil)], isError: true)

    private func guardedInput(_ fields: [String: Value]) async throws -> CallTool.Result {
        // リモート実行では最終送出点に TaskLocal が届かない。
        guard let input = MoltGuardedInput(fields), self.toolContext.executionPolicy != .backgroundOnly,
              self.toolContext.windows is PeekabooAutomationKit.WindowManagementService,
              self.toolContext.automation is PeekabooAutomationKit.UIAutomationService
        else { return Self.inputNotStarted }
        let request = try ToolCallRequest(params: .object([
            "name": .string(input.operation.rawValue), "arguments": .object(input.args),
        ]))
        let session = await MoltInputGuard.Session(
            front: input.front, target: input.target, scrollPoint: input.scrollPoint)
        return try await Self.runGuardedInput(session: session) {
            try await self.executeRegisteredTool(request)
        }
    }

    static func runGuardedInput(
        session: MoltInputGuard.Session,
        execute: @Sendable () async throws -> CallTool.Result) async throws -> CallTool.Result
    {
        do {
            try await session.validate()
        } catch is MoltInputGuard.Rejected {
            return self.inputNotStarted
        }

        // 登録ツールに渡した後は、途中まで入力済みの可能性がある。
        let refusal = CallTool.Result(
            content: [.text(text: "MOLT_GUARD_REJECTED", annotations: nil, _meta: nil)], isError: true)
        do {
            let result = try await MoltInputGuard.$current.withValue(session) { try await execute() }
            return await session.rejected ? refusal : result
        } catch {
            if await session.rejected {
                return refusal
            }
            throw error
        }
    }

    private func fileStep(_ fields: [String: Value]) async throws -> CallTool.Result {
        guard fields.count == 2, case let .string(op)? = fields["op"] else {
            throw MCP.MCPError.invalidParams("Invalid file dialog step")
        }
        if op != "start" {
            guard case let .string(ticket)? = fields["ticket"] else {
                throw MCP.MCPError.invalidParams("Missing file dialog ticket")
            }
            return try await self.fileSession.advance(op: op, ticket: ticket)
        }
        // RemoteDialogService は TaskLocal を転送できない。背景専用の権限やツール制限も迂回しない。
        guard self.toolContext.dialogs is PeekabooAutomationKit.DialogService,
              self.toolContext.executionPolicy != .backgroundOnly,
              case let .object(args)? = fields["args"], args["action"] == .string("file"),
              args["foreground"] == .bool(true), args["name"] == nil,
              args["app"] == nil, args["window_title"] == nil, args["window_index"] == nil,
              case let .int(pid)? = args["pid"], pid > 0, Int32(exactly: pid) != nil,
              case let .int(window)? = args["window_id"], window > 0, UInt32(exactly: window) != nil,
              case let .string(path)? = args["path"], !path.isEmpty
        else {
            throw MCP.MCPError.invalidParams("An exact local foreground Open panel is required")
        }
        let request = try ToolCallRequest(params: .object(["name": .string("dialog"), "arguments": .object(args)]))
        return try await self.fileSession.start { try await self.executeRegisteredTool(request) }
    }

    private func executeRegisteredTool(_ request: ToolCallRequest) async throws -> CallTool.Result {
        guard let tool = await self.toolRegistry.tool(named: request.name) else {
            throw MCP.MCPError.invalidParams("Tool '\(request.name)' not found")
        }
        try Task.checkCancellation()
        let arguments = ToolArguments(value: .object(request.arguments))
        do {
            try MCPToolArgumentValidator.validateClosedProperties(tool: tool, arguments: arguments)
        } catch let error as MCPToolArgumentSchemaError {
            throw MCP.MCPError.invalidParams(
                "Invalid arguments for tool '\(request.name)': \(error.localizedDescription)")
        }
        let response: ToolResponse
        if let token = request.dragToken {
            guard let transport = self.progressTransport else {
                throw MCP.MCPError.internalError("No transport for independent drag")
            }
            response = try await Self.withDragProgress(logger: self.logger, send: { sequence, sample in
                let data = try Self.dragNotification(token: token, sequence: sequence, sample: sample)
                try await transport.send(data)
            }) { sink in
                // post と保持状態の更新の間では suspend しない。
                let input = IndependentDragInput { sample in sink.yield(sample) }
                return try await IndependentDragInput.$current.withValue(input) {
                    try await self.toolContext.execute(tool: tool, arguments: arguments)
                }
            }
        } else if request.name == "click" || request.name == "scroll",
                  arguments.getBool("moltIndependentInput") == true
        {
            // click・scroll も送出直前の判定を共有するが、進捗通知は drag 専用。
            let input = IndependentDragInput(posted: { _ in })
            response = try await IndependentDragInput.$current.withValue(input) {
                try await self.toolContext.execute(tool: tool, arguments: arguments)
            }
        } else {
            response = try await self.toolContext.execute(tool: tool, arguments: arguments)
        }
        return Self.callToolResult(from: response, toolName: request.name)
    }

    static func withDragProgress(
        logger: os.Logger,
        send: @escaping @Sendable (Int, IndependentDragInput.Sample) async throws -> Void,
        operation: @Sendable (AsyncStream<IndependentDragInput.Sample>.Continuation) async throws -> ToolResponse)
        async throws -> ToolResponse
    {
        let (stream, sink) = AsyncStream<IndependentDragInput.Sample>.makeStream()
        @Sendable func write() async {
            var sequence = 0
            do {
                for await sample in stream {
                    try Task.checkCancellation()
                    sequence += 1
                    try await send(sequence, sample)
                }
            } catch {
                guard !Task.isCancelled else { return }
                // 送信失敗後の通知は保証できない。入力は再実行せず元の操作結果を返す。
                logger.error("Drag progress transport failed: \(error.localizedDescription)")
            }
        }

        // SDK の stdio は満杯時に sleep して再試行する。切断だけでは止まらないため、
        // 要求取消・停止が伝わる子タスクにし、通常の操作失敗時も up まで順に送ってから応答する。
        async let writer: Void = write()
        let result: Result<ToolResponse, any Error>
        do {
            result = try await .success(operation(sink))
        } catch {
            result = .failure(error)
        }
        sink.finish()
        await writer
        // EOF 時も保持側が返した送出件数を transport に渡す。成功応答は取消で止める。
        if case let .success(response) = result, response.isError { return response }
        try Task.checkCancellation()
        return try result.get()
    }

    static func dragNotification(token: Int, sequence: Int, sample: IndependentDragInput.Sample) throws -> Data {
        let message = try String(decoding: JSONEncoder().encode(sample), as: UTF8.self)
        let notification: Value = .object([
            "jsonrpc": .string("2.0"), "method": .string("notifications/progress"),
            "params": .object(["progressToken": .int(token), "progress": .int(sequence), "message": .string(message)]),
        ])
        return try JSONEncoder().encode(notification)
    }

    private func startServing(transport: any Transport, generation: UUID) async throws {
        self.progressTransport = transport
        let startup = Task {
            try await Self.$toolCallServingGeneration.withValue(generation) {
                try await self.server.start(transport: transport)
            }
        }
        self.startupTask = startup
        try await startup.value
    }

    private func stopServing(generation: UUID? = nil) async {
        if let generation, self.servingGeneration != generation {
            return
        }
        if let shutdownTask = self.shutdownTask {
            await shutdownTask.value
            return
        }
        self.acceptsToolCalls = false
        self.progressTransport = nil
        let calls = Array(self.activeToolCalls.values)
        for call in calls {
            call.cancel()
        }
        let startup = self.startupTask
        startup?.cancel()
        let shutdown = Task {
            // A cancelled connect can still complete; finish startup before disconnecting its SDK session.
            _ = try? await startup?.value
            await self.fileSession.stop()
            await self.server.stop()
            // SDK shutdown does not own incoming tool tasks. Keep their context alive until they drain.
            for call in calls {
                _ = try? await call.value
            }
        }
        self.shutdownTask = shutdown
        await shutdown.value
    }

    static func callToolResult(from response: ToolResponse, toolName: String? = nil) -> CallTool.Result {
        let fields = MCPToolResponseMetadataProjector.externalFields(from: response.meta, toolName: toolName)
        let metadata = fields.isEmpty ? nil : Metadata(additionalFields: fields)

        return CallTool.Result(
            content: response.content,
            isError: response.isError,
            _meta: metadata)
    }

    private func registerAllTools(selection: MCPToolCatalog.Selection) async {
        let context = self.toolContext
        let nativeTools = await MainActor.run {
            MCPToolCatalog.tools(context: context, selection: selection)
        }

        await self.toolRegistry.register(nativeTools)

        let toolCount = await self.toolRegistry.allTools().count
        self.logger.info("Registered \(toolCount) tools")
    }

    private static func runtimeInputPolicy(for context: MCPToolContext) async -> UIInputPolicy {
        await MainActor.run {
            if let automation = context.automation as? UIAutomationService {
                return automation.inputPolicy
            }

            return ConfigurationManager.shared.getUIInputPolicy()
        }
    }

    func registeredToolNamesForTesting() async -> [String] {
        await self.toolRegistry.allTools().map(\.name).sorted()
    }

    func snapshotExecutionGateForTesting() -> MCPToolSnapshotExecutionGate {
        self.toolContext.snapshotExecutionGate
    }

    func snapshotOwnerForTesting() -> MCPToolSnapshotOwner {
        self.toolContext.uiSnapshots.owner
    }

    func browserClientForTesting() -> any BrowserMCPClientProviding {
        self.toolContext.browser
    }

    func startForTesting(transport: any Transport) async throws {
        let generation = UUID()
        self.servingGeneration = generation
        self.acceptsToolCalls = true
        try await self.startServing(transport: transport, generation: generation)
    }

    @discardableResult
    func stopForTesting() async -> Bool {
        await self.stopServing()
        let released = await self.releaseToolContextForTeardown()
        self.servingGeneration = nil
        self.startupTask = nil
        self.shutdownTask = nil
        return released
    }

    private func releaseToolContextForTeardown() async -> Bool {
        var cleanupConfirmed = await self.toolContext.releaseSnapshotOwner()
        if !cleanupConfirmed {
            cleanupConfirmed = await self.toolContext.releaseSnapshotOwner()
        }
        return cleanupConfirmed
    }

    public func serve(transport: TransportType, port: Int = 8080) async throws {
        self.logger.info("Starting Peekaboo MCP server on \(transport) transport, version: \(self.serverVersion)")
        try await self.run {
            switch transport {
            case .stdio:
                EOFDrainingTransport(wrapping: StdioTransport())
            case .http:
                // HTTP transport needs a server implementation; the SDK provides only an HTTP client.
                throw MCPError.notImplemented("HTTP server transport not yet implemented")
            case .sse:
                throw MCPError.notImplemented("SSE server transport not yet implemented")
            }
        }
    }

    /// Serves over a transport supplied by the host process.
    ///
    /// For hosts that embed the server instead of spawning the CLI — an application that
    /// links `PeekabooCore` and speaks MCP over a connection it owns. The lifecycle is the
    /// one `serve(transport:port:)` gives the built-in stdio transport: the server runs
    /// until the transport completes, and the tool context is released on the way out,
    /// on success and on failure alike.
    public func serve(transport: any Transport) async throws {
        self.logger.info("Starting Peekaboo MCP server on a host transport, version: \(self.serverVersion)")
        try await self.run { transport }
    }

    private func run(makingTransport: () throws -> any Transport) async throws {
        guard self.servingGeneration == nil else {
            throw MCPError.executionFailed("MCP server is already serving a transport")
        }
        let generation = UUID()
        self.servingGeneration = generation
        self.acceptsToolCalls = true
        defer {
            self.servingGeneration = nil
            self.startupTask = nil
            self.shutdownTask = nil
        }
        do {
            let serverTransport = try makingTransport()
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await self.startServing(transport: serverTransport, generation: generation)
                try Task.checkCancellation()
                await self.server.waitUntilCompleted()
                try Task.checkCancellation()
            } onCancel: {
                Task { await self.stopServing(generation: generation) }
            }
        } catch {
            await self.stopServing(generation: generation)
            let cleanupConfirmed = await self.releaseToolContextForTeardown()
            if !cleanupConfirmed {
                self.logger.error("Browser session cleanup remains pending after MCP server failure")
            }
            throw error
        }
        await self.stopServing(generation: generation)
        let cleanupConfirmed = await self.releaseToolContextForTeardown()
        guard cleanupConfirmed else {
            throw MCPError.executionFailed(
                "Browser session cleanup remains pending after MCP server teardown")
        }
    }
}

// MARK: - Supporting Types

public enum MCPError: LocalizedError {
    case notImplemented(String)
    case toolNotFound(String)
    case invalidArguments(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .notImplemented(feature):
            "\(feature) is not yet implemented"
        case let .toolNotFound(tool):
            "Tool '\(tool)' not found"
        case let .invalidArguments(details):
            "Invalid arguments: \(details)"
        case let .executionFailed(message):
            "Execution failed: \(message)"
        }
    }
}

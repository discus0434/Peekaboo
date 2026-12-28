import Foundation

/// ローカルの一回のファイル選択にだけ適用する。Bridge 越しには伝播しない。
/// AX の対象や操作結果は呼び出し元の Task に留め、再開時に操作を再構築しない。
public enum FileDialogInput {
    public enum Phase: String, Sendable {
        case input
        case released
    }

    public typealias Boundary = @MainActor @Sendable (Phase) async throws -> Void
    @TaskLocal public static var boundary: Boundary?

    @MainActor public static func request() async throws {
        guard let boundary else { return }
        try Task.checkCancellation()
        try await boundary(.input)
        try Task.checkCancellation()
        try DialogOperationDeadline.current?.check()
    }

    @MainActor public static func release() async throws {
        try await self.boundary?(.released)
    }
}

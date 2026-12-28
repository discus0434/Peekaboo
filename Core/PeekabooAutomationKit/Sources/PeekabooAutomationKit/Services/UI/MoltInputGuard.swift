import AppKit
import ApplicationServices
import AXorcist

/// 許可の再照会から戻った後も、レーン待ちや要素解決で前面が変わり得る。
/// 同じ呼び出しの送出点だけに照合を伝播し、一度拒否したら別ルートも通さない。
public enum MoltInputGuard {
    @TaskLocal public static var current: Session?

    public struct Window: Sendable {
        public let pid: pid_t
        public let id: CGWindowID
        public let generation: UInt64
        public let bounds: CGRect?

        public init(pid: pid_t, id: CGWindowID, generation: UInt64, bounds: CGRect?) {
            self.pid = pid
            self.id = id
            self.generation = generation
            self.bounds = bounds
        }

        @MainActor
        func matches() -> Bool {
            guard let row = SystemIdentityResolver.windowIdentity(self.id), row.ownerProcessIdentifier == self.pid,
                  row.isOnScreen, self.bounds == nil || row.bounds == self.bounds,
                  SystemIdentityResolver.processStartIdentity(self.pid) == self.generation else { return false }
            return true
        }
    }

    public struct Rejected: LocalizedError {
        public var errorDescription: String? {
            "MOLT_GUARD_REJECTED"
        }
    }

    @MainActor
    public final class Session {
        let scrollPoint: CGPoint?
        private let target: Window
        private let front: Window
        private let matches: @MainActor (Window, Window, CGPoint?) -> Bool
        private enum FocusPhase { case initial, transitioning, arrived }
        private var focusPhase = FocusPhase.initial
        public private(set) var rejected = false

        public convenience init(front: Window, target: Window, scrollPoint: CGPoint?) {
            self.init(front: front, target: target, scrollPoint: scrollPoint) { expected, destination, point in
                if let point {
                    // CG の窓順だけではクリックを透過するオーバーレイを区別できない。
                    guard destination.bounds?.contains(point) == true,
                          let hit = BackgroundInputDriver.accessibilityPointerReceiver(at: point),
                          hit.processIdentifier == destination.pid, hit.windowID == destination.id else { return false }
                }
                guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == expected.pid,
                      WindowIdentityService().focusedWindowID(for: app, timeout: 0.25) == expected.id,
                      destination.matches(),
                      (expected.id == destination.id && expected.pid == destination.pid &&
                          expected.generation == destination.generation) || expected.matches()
                else { return false }
                return NSWorkspace.shared.frontmostApplication?.processIdentifier == expected.pid
            }
        }

        init(
            front: Window,
            target: Window,
            scrollPoint: CGPoint?,
            matches: @escaping @MainActor (Window, Window, CGPoint?) -> Bool)
        {
            self.front = front
            self.target = target
            self.scrollPoint = scrollPoint
            self.matches = matches
        }

        func validate(receiver: any AutomationElementRepresenting) throws {
            try self.validate()
            // 前面が同じでも AX 要素は別窓に属し得る。送出直前は所有者と所属窓だけを読む。
            guard self.owns(receiver) else {
                self.rejected = true
                throw Rejected()
            }
        }

        private func owns(_ receiver: any AutomationElementRepresenting) -> Bool {
            guard let native = receiver.underlyingAXElement else {
                // メモリ上の要素にはネイティブ参照がない。
                guard let identity = receiver.focusedElementIdentity else { return false }
                return identity.processIdentifier == self.target.pid && identity.windowID == Int(self.target.id)
            }
            var pid: pid_t = 0
            guard AXUIElementGetPid(native, &pid) == .success, pid == self.target.pid else { return false }
            // AXWindowIDResolver のリンク先と同じ通信上限を元の要素にも適用する。
            let id = try? Element(native).withMessagingTimeout(0.05) { bounded in
                AXWindowIDResolver.owningWindowID(of: bounded.underlyingElement)
            }
            return id == self.target.id
        }

        public func validate(at point: CGPoint? = nil, focusing id: CGWindowID? = nil) throws {
            try Task.checkCancellation()
            // focus 自身が前面を変える。最初の送出後だけ、元の窓から指定窓への遷移を許す。
            if !self.rejected, id == nil || id == self.target.id {
                if self.focusPhase != .arrived, self.matches(self.front, self.target, point) {
                    if id != nil {
                        self.focusPhase = .transitioning
                    }
                    return
                }
                if self.focusPhase != .initial, id != nil, self.front.id != self.target.id,
                   self.matches(self.target, self.target, point)
                {
                    self.focusPhase = .arrived
                    return
                }
            }
            self.rejected = true
            throw Rejected()
        }
    }
}

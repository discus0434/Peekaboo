import Foundation
import MCP
import PeekabooAutomationKit

struct MoltGuardedInput: Sendable {
    enum Operation: String, Sendable { case window, click, drag, press, type, scroll }

    let operation: Operation
    let args: [String: Value]
    let front: MoltInputGuard.Window
    let target: MoltInputGuard.Window
    let scrollPoint: CGPoint?

    init?(_ fields: [String: Value]) {
        guard case let .string(name)? = fields["name"], let operation = Operation(rawValue: name),
              case let .object(args)? = fields["args"],
              let front = Self.window(fields["front"]), front.bounds == nil,
              let target = Self.window(fields["target"]),
              fields.count == (operation == .scroll ? 5 : 4)
        else { return nil }
        if operation == .window {
            guard args.count == 3, args["action"] == .string("focus"),
                  args["app"] == .string("PID:\(target.pid)"), args["window_id"] == .int(Int(target.id))
            else { return nil }
        } else {
            guard args["foreground"] == .bool(true), front.pid == target.pid, front.id == target.id,
                  front.generation == target.generation, target.bounds != nil,
                  args["app"] == nil, args["window_id"] == nil, args["window_title"] == nil,
                  args["window_index"] == nil,
                  args["pid"] == nil || (operation == .click && args["pid"] == .int(Int(target.pid)))
            else { return nil }
        }
        if operation == .scroll {
            guard args["coords"] == nil, args["on"] == nil,
                  case let .string(raw)? = fields["scrollPoint"] else { return nil }
            let parts = raw.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]), x.isFinite, y.isFinite,
                  target.bounds?.contains(CGPoint(x: x, y: y)) == true else { return nil }
            self.scrollPoint = CGPoint(x: x, y: y)
        } else {
            self.scrollPoint = nil
        }
        self.operation = operation
        self.args = args
        self.front = front
        self.target = target
    }

    private static func window(_ value: Value?) -> MoltInputGuard.Window? {
        guard case let .object(fields)? = value,
              case let .int(rawPID)? = fields["pid"], let pid = Int32(exactly: rawPID), pid > 0,
              case let .int(rawID)? = fields["window_id"], let id = UInt32(exactly: rawID), id > 0,
              case let .string(raw)? = fields["process_start_identity_decimal"],
              let generation = UInt64(raw), generation > 0, String(generation) == raw
        else { return nil }
        var bounds: CGRect?
        if let value = fields["bounds"] {
            guard case let .object(rect) = value, rect.count == 4,
                  let x = number(rect["x"]), let y = number(rect["y"]),
                  let width = number(rect["width"]), width > 0,
                  let height = number(rect["height"]), height > 0,
                  (x + width).isFinite, (y + height).isFinite else { return nil }
            bounds = CGRect(x: x, y: y, width: width, height: height)
        }
        guard fields.count == (bounds == nil ? 3 : 4) else { return nil }
        return .init(pid: pid, id: id, generation: generation, bounds: bounds)
    }

    private static func number(_ value: Value?) -> Double? {
        switch value {
        case let .int(n)?: Double(n)
        case let .double(n)? where n.isFinite: n
        default: nil
        }
    }
}

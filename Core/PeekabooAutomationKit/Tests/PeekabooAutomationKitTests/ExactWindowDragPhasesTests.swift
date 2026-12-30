import CoreGraphics
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

/// Hold and lift phases for exact-window drag: event order, coordinates, and the virtual time of every event.
@Suite(.serialized)
@MainActor
struct ExactWindowDragPhasesTests {
    @Test(arguments: [0, 1])
    func `caller cancellation during final route check stops primer or down`(prefix: Int) async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder)
        // 照合を実行する保持タスクではなく、EOF が取り消す呼び出し元を止める。
        let task = Task { @MainActor in
            let input = IndependentDragInput(isBackground: { _ in
                if recorder.types.count == prefix { recorder.cancelCaller?() }
                return true
            }, posted: { recorder.samples.append($0) })
            try await IndependentDragInput.$current.withValue(input) {
                _ = try await fixture.lifecycle.drag(request: fixture.request(phases: .none), boundTo: nil)
            }
        }
        recorder.cancelCaller = { task.cancel() }
        defer { recorder.cancelCaller = nil }
        do {
            try await task.value
            Issue.record("Expected cancellation")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.dispatchState.mutationDispatched == (prefix > 0))
            if prefix > 0 {
                #expect(failure.outcome.state == .indeterminate)
                #expect(failure.outcome.dispatchState.unitCount == .one)
            }
        }
        #expect(recorder.types == (prefix == 0 ? [] : [.mouseMoved]))
        #expect(fixture.lifecycle.registeredOwnerCountForTesting == 0)
    }

    @Test
    func `cancellation preparing the next move releases once at the last posted point`() async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder, cancelAtMove: 3)
        let input = IndependentDragInput(isBackground: { _ in true }, posted: { recorder.samples.append($0) })
        let task = Task { @MainActor in
            try await IndependentDragInput.$current.withValue(input) {
                try await fixture.lifecycle.drag(request: fixture.request(phases: .none), boundTo: nil)
            }
        }
        await #expect(throws: DesktopActionFailure.self) { _ = try await task.value }
        #expect(recorder.samples.map(\.phase) == [.primer, .down, .move, .move, .up])
        #expect(recorder.points.map(\.x) == [80, 80, 100, 120, 120])
        #expect(fixture.lifecycle.registeredOwnerCountForTesting == 0)
    }

    @Test
    func `cancelling in primer wait retains only the primer`() async throws {
        let recorder = TimelineRecorder()
        let gate = DragPhaseGate()
        let fixture = try DragPhaseFixture(recorder: recorder, primerGate: gate)
        let input = IndependentDragInput(isBackground: { _ in true }, posted: { recorder.samples.append($0) })
        let task = Task { @MainActor in
            try await IndependentDragInput.$current.withValue(input) {
                try await fixture.lifecycle.drag(request: fixture.request(phases: .none), boundTo: nil)
            }
        }
        await gate.waitUntilEntered()
        task.cancel()
        gate.open()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.state == .indeterminate)
            #expect(failure.outcome.dispatchState.unitCount?.rawValue == 1)
        }
        #expect(recorder.types == [.mouseMoved])
        #expect(recorder.samples.map(\.phase) == [.primer])
        #expect(fixture.lifecycle.registeredOwnerCountForTesting == 0)
    }

    @Test(arguments: [0, 1, 2, 3, 7])
    func `recycled PID receives neither movement nor cleanup`(limit: Int) async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder, generationLimit: limit)
        let input = IndependentDragInput(
            isBackground: { _ in true },
            posted: { recorder.samples.append($0) })
        await #expect(throws: (any Error).self) {
            try await IndependentDragInput.$current.withValue(input) {
                _ = try await fixture.lifecycle.drag(request: fixture.request(phases: .none), boundTo: nil)
            }
        }
        let path: [CGEventType] = [.mouseMoved, .leftMouseDown] + Array(repeating: .leftMouseDragged, count: 5)
        #expect(recorder.types == Array(path.prefix(limit)))
        #expect(recorder.samples.map { CGPoint(x: $0.x, y: $0.y) } == recorder.points)
    }

    @Test(arguments: [0, 1, 2, 3, 5, 8])
    func `independent drag stops on activation and reports only posted points`(limit: Int) async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder)
        let input = IndependentDragInput(
            isBackground: { $0 == 44001 && recorder.types.count < limit },
            posted: { recorder.samples.append($0) })
        do {
            try await IndependentDragInput.$current.withValue(input) {
                _ = try await fixture.lifecycle.drag(
                    request: fixture.request(phases: .init(liftDistance: 5)),
                    boundTo: nil)
            }
            Issue.record("Expected activation to stop the drag")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.dispatchState.mutationDispatched == (limit != 0))
            if limit == 0 {
                #expect(failure.message.contains("no input was dispatched"))
            } else {
                #expect(failure.causeDescription?.contains("revoked") == true)
            }
        }
        let prefix: [CGEventType] = [.mouseMoved, .leftMouseDown] + Array(repeating: .leftMouseDragged, count: 6)
        #expect(recorder.types == Array(prefix.prefix(limit)) + (limit >= 2 ? [.leftMouseUp] : []))
        let phases = ["primer", "down"] + Array(repeating: "move", count: 6)
        #expect(recorder.samples.map(\.phase.rawValue) == Array(phases.prefix(limit)) + (limit >= 2 ? ["up"] : []))
        #expect(recorder.samples.map { CGPoint(x: $0.x, y: $0.y) } == recorder.points)
        if limit >= 2 {
            #expect(recorder.points.last == recorder.points.dropLast().last)
        }
    }

    @Test
    func `activation while preparing up revokes the completed path`() async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder)
        let input = IndependentDragInput(
            isBackground: { _ in recorder.preparing != .leftMouseUp },
            posted: { recorder.samples.append($0) })
        do {
            try await IndependentDragInput.$current.withValue(input) {
                _ = try await fixture.lifecycle.drag(request: fixture.request(phases: .none), boundTo: nil)
            }
            Issue.record("Expected revocation before cleanup")
        } catch let failure as DesktopActionFailure {
            #expect(failure.causeDescription == "revoked")
            #expect(failure.outcome.dispatchState.unitCount?.rawValue == 8)
        }
        #expect(recorder.types.filter { $0 == .leftMouseUp }.count == 1)
        #expect(recorder.samples.last?.phase == .up)
    }

    @Test(arguments: [0, 400])
    func `watchdog activation interrupts path and hold sleeps`(hold: Int) async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder, watchdogGate: DragPhaseGate())
        let input = IndependentDragInput(
            isBackground: { _ in recorder.sleeps.isEmpty },
            posted: { recorder.samples.append($0) })
        do {
            try await IndependentDragInput.$current.withValue(input) {
                _ = try await fixture.lifecycle.drag(
                    request: fixture.request(phases: .init(holdBeforeMoveMilliseconds: hold)), boundTo: nil)
            }
            Issue.record("Expected watchdog revocation")
        } catch let failure as DesktopActionFailure {
            #expect(failure.causeDescription?.contains("revoked") == true)
        }
        #expect(recorder.sleepInterrupted)
        #expect(recorder.types == [.mouseMoved, .leftMouseDown, .leftMouseUp])
    }

    @Test
    func `a pending watch tick does not immediately repeat a validated move probe`() async throws {
        let recorder = TimelineRecorder()
        let pending = DragPhaseGate()
        let resume = DragPhaseGate()
        let fixture = try DragPhaseFixture(recorder: recorder, pendingTick: pending, nextTick: resume)
        var tab = DetectedElement(id: "A", type: .radioButton, bounds: .zero, isSelected: true)
        let expected = DragRouteIdentity(
            frame: tab.bounds, role: "AXRadioButton", title: "A", label: nil, identifier: nil,
            selected: true, focused: true)
        tab.dragRouteProbe = expected.probe { _ in
            // 最初の移動と重なった監視だけ応答できない。次の送出前の照合は必須。
            if recorder.types.count == 3, !recorder.nextTickStarted { return nil }
            return expected
        }
        let input = IndependentDragInput(isBackground: { _ in true }, posted: { recorder.samples.append($0) })
        try await IndependentDragInput.$current.withValue(input.binding(IndependentDragRoute(elements: [tab]))) {
            _ = try await fixture.lifecycle.drag(request: fixture.request(phases: .none), boundTo: nil)
        }
        #expect(recorder.nextTickStarted)
        #expect(recorder.types.filter { $0 == .leftMouseDragged }.count == 5)
        #expect(recorder.types.filter { $0 == .leftMouseUp }.count == 1)
    }

    @Test(arguments: ["hold", "move", "focus", "lost", "window", "unchanged"])
    func `independent drag pins both window and selected tab`(change: String) async throws {
        let recorder = TimelineRecorder()
        let gate = change == "hold" ? DragPhaseGate() : nil
        let fixture = try DragPhaseFixture(recorder: recorder, watchdogGate: gate)
        var tab = DetectedElement(id: "A", type: .radioButton, bounds: .zero, isSelected: true)
        let expected = DragRouteIdentity(
            frame: tab.bounds, role: "AXRadioButton", title: "A", label: nil, identifier: nil,
            selected: true, focused: true)
        tab.dragRouteProbe = expected.probe { _ in
            var live = expected
            if change == "hold", !recorder.sleeps.isEmpty {
                live.selected = false
            }
            if recorder.preparing == .leftMouseDragged {
                // AX 応答の間に窓だけが移動し、タブの情報は一致する場合。
                if change == "window" { recorder.windowCurrent = false }
                if change == "move" {
                    live.selected = false
                }
                if change == "focus" {
                    live.focused = false
                }
                if change == "lost" {
                    return nil
                }
            }
            return live
        }
        let route = IndependentDragRoute(elements: [tab])
        let input = IndependentDragInput(isBackground: { _ in true }, posted: { recorder.samples.append($0) })
        do {
            try await IndependentDragInput.$current.withValue(input.binding(route)) {
                _ = try await fixture.lifecycle.drag(
                    request: fixture.request(phases: .init(holdBeforeMoveMilliseconds: 400)), boundTo: nil)
            }
            #expect(change == "unchanged")
        } catch let failure as DesktopActionFailure {
            #expect(change != "unchanged")
            #expect(failure.causeDescription?.contains("revoked") == true)
        }
        let moves = Array(repeating: CGEventType.leftMouseDragged, count: change == "unchanged" ? 5 : 0)
        #expect(recorder.types == [.mouseMoved, .leftMouseDown] + moves + [.leftMouseUp])
        #expect(recorder.points.last == recorder.points.dropLast().last)
        if change == "hold" {
            #expect(recorder.sleepInterrupted)
        }
    }

    @Test
    func `phase free drag keeps the historical event and sleep sequence`() async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder)
        let request = fixture.request(phases: .none)
        #expect(request == fixture.request(phases: ExactWindowDragPhases()))
        _ = try await fixture.lifecycle.drag(request: request, boundTo: nil)

        #expect(recorder.types == [.mouseMoved, .leftMouseDown] + Array(repeating: .leftMouseDragged, count: 5) + [
            .leftMouseUp,
        ])
        let samples = (1...5).map { CGPoint(x: 80 + $0 * 20, y: 90 + $0 * 20) }
        #expect(recorder.points == [request.from, request.from] + samples + [request.to])
        // Exactly one duration/steps sleep before each sample and none anywhere else.
        #expect(recorder.sleeps.map(\.milliseconds) == Array(repeating: 20, count: 5))
        #expect(recorder.sleeps.map(\.eventsBefore) == [2, 3, 4, 5, 6])
        #expect(recorder.eventTimes == [0, 0, 20, 40, 60, 80, 100, 100])
        #expect(request.dispatchedUnitCount == 8)
        #expect(request.totalDurationMilliseconds == 100)
    }

    @Test
    func `hold lift path and release hold run in order at exact points and times`() async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder)
        let phases = ExactWindowDragPhases(
            holdBeforeMoveMilliseconds: 800,
            liftDistance: 10,
            holdAfterLiftMilliseconds: 300,
            holdBeforeReleaseMilliseconds: 400)
        // A vertical path keeps the lift point exact: 10 points straight down from the press.
        let request = fixture.request(to: CGPoint(x: 80, y: 190), phases: phases)
        let result = try await fixture.lifecycle.drag(request: request, boundTo: nil)

        #expect(recorder.types == [.mouseMoved, .leftMouseDown, .leftMouseDragged] +
            Array(repeating: .leftMouseDragged, count: 5) + [.leftMouseUp])
        let lift = CGPoint(x: 80, y: 100)
        let samples = [118.0, 136.0, 154.0, 172.0, 190.0].map { CGPoint(x: 80, y: $0) }
        #expect(recorder.points == [request.from, request.from, lift] + samples + [request.to])
        #expect(recorder.sleeps.map(\.milliseconds) == [800, 300, 20, 20, 20, 20, 20, 400])
        #expect(recorder.sleeps.map(\.eventsBefore) == [2, 3, 3, 4, 5, 6, 7, 8])
        // Press at 0, still until 800, lift, still until 1100, paced path to 1200, still until 1600, release.
        #expect(recorder.eventTimes == [0, 0, 800, 1120, 1140, 1160, 1180, 1200, 1600])
        #expect(request.dispatchedUnitCount == 9)
        #expect(result.outcome?.dispatchState.unitCount?.rawValue == 9)
        #expect(request.totalDurationMilliseconds == 1600)
        #expect(fixture.lifecycle.registeredOwnerCountForTesting == 0)
    }

    @Test
    func `holds without lift add stillness only at press and release`() async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder)
        let request = fixture.request(phases: .init(
            holdBeforeMoveMilliseconds: 600,
            holdBeforeReleaseMilliseconds: 250))
        _ = try await fixture.lifecycle.drag(request: request, boundTo: nil)

        let samples = (1...5).map { CGPoint(x: 80 + $0 * 20, y: 90 + $0 * 20) }
        #expect(recorder.points == [request.from, request.from] + samples + [request.to])
        #expect(recorder.sleeps.map(\.milliseconds) == [600, 20, 20, 20, 20, 20, 250])
        #expect(recorder.eventTimes == [0, 0, 620, 640, 660, 680, 700, 950])
        #expect(request.dispatchedUnitCount == 8)
    }

    @Test
    func `lift along a diagonal lands exactly lift distance from the press`() throws {
        let fixture = try DragPhaseFixture(recorder: TimelineRecorder())
        let request = fixture.request(phases: .init(liftDistance: 8))
        let lift = try #require(request.liftPoint)
        #expect(abs(hypot(lift.x - request.from.x, lift.y - request.from.y) - 8) < 1e-9)
        #expect(abs((lift.x - request.from.x) - (lift.y - request.from.y)) < 1e-9)
    }

    @Test
    func `cancelling during the hold before release still sends exactly one mouse up`() async throws {
        let recorder = TimelineRecorder()
        let gate = DragPhaseGate()
        let fixture = try DragPhaseFixture(recorder: recorder, blockOnMilliseconds: 400, gate: gate)
        let request = fixture.request(phases: .init(holdBeforeReleaseMilliseconds: 400))
        let task = Task { @MainActor in try await fixture.lifecycle.drag(request: request, boundTo: nil) }
        await gate.waitUntilEntered()
        task.cancel()
        gate.open()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(recorder.types.filter { $0 == .leftMouseUp }.count == 1)
        #expect(recorder.points.last == request.to)
        #expect(fixture.lifecycle.registeredOwnerCountForTesting == 0)
    }

    @Test(arguments: [
        ExactWindowDragPhases(holdBeforeMoveMilliseconds: -1),
        ExactWindowDragPhases(holdBeforeMoveMilliseconds: 5001),
        ExactWindowDragPhases(holdBeforeReleaseMilliseconds: 5001),
        ExactWindowDragPhases(liftDistance: 33),
        ExactWindowDragPhases(liftDistance: -1),
        ExactWindowDragPhases(liftDistance: .nan),
        ExactWindowDragPhases(liftDistance: .infinity),
        ExactWindowDragPhases(holdAfterLiftMilliseconds: 100),
    ])
    func `out of range phases refuse before any event`(phases: ExactWindowDragPhases) async throws {
        let recorder = TimelineRecorder()
        let fixture = try DragPhaseFixture(recorder: recorder)
        await #expect(throws: DesktopActionFailure.self) {
            _ = try await fixture.lifecycle.drag(request: fixture.request(phases: phases), boundTo: nil)
        }
        #expect(recorder.types.isEmpty)
        #expect(fixture.lifecycle.registeredOwnerCountForTesting == 0)
    }

    @Test
    func `lift as long as the whole path refuses`() throws {
        let fixture = try DragPhaseFixture(recorder: TimelineRecorder())
        let request = fixture.request(to: CGPoint(x: 80, y: 100), phases: .init(liftDistance: 10))
        #expect(throws: DesktopActionFailure.self) { try request.validate() }
    }

    @Test
    func `longest phases stay inside the held pointer watchdog bound`() throws {
        let fixture = try DragPhaseFixture(recorder: TimelineRecorder())
        let request = ExactWindowDragRequest(
            snapshotID: "ps1_0123456789abcdef0123456789abcdef",
            target: fixture.target,
            from: CGPoint(x: 80, y: 90),
            to: CGPoint(x: 180, y: 190),
            durationMilliseconds: 10000,
            steps: 96,
            phases: .init(
                holdBeforeMoveMilliseconds: 5000,
                liftDistance: 32,
                holdAfterLiftMilliseconds: 5000,
                holdBeforeReleaseMilliseconds: 5000))
        try request.validate()
        #expect(Double(request.totalDurationMilliseconds) / 1000 + 2 <= 30)
    }

    @Test
    func `phase free requests keep the pre phase wire shape and old payloads decode`() throws {
        let fixture = try DragPhaseFixture(recorder: TimelineRecorder())
        let plain = fixture.request(phases: .none)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(plain)) as? [String: Any])
        #expect(object["phases"] == nil)
        #expect(Set(object.keys) == ["snapshotID", "target", "from", "to", "durationMilliseconds", "steps", "button"])
        #expect(try JSONDecoder().decode(ExactWindowDragRequest.self, from: encoder.encode(plain)) == plain)

        let phased = fixture.request(phases: .init(
            holdBeforeMoveMilliseconds: 700,
            liftDistance: 6,
            holdAfterLiftMilliseconds: 200,
            holdBeforeReleaseMilliseconds: 300))
        let decoded = try JSONDecoder().decode(ExactWindowDragRequest.self, from: encoder.encode(phased))
        #expect(decoded == phased)
        #expect(decoded.phases.holdBeforeMoveMilliseconds == 700)
    }
}

// MARK: - Support

private func wholeMilliseconds(_ duration: Duration) -> Int {
    let components = duration.components
    return Int((Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15).rounded())
}

@MainActor
private final class TimelineRecorder {
    struct Sleep: Equatable {
        let eventsBefore: Int
        let milliseconds: Int
    }

    var cancelCaller: (() -> Void)?
    var windowCurrent = true
    var pendingTickDelivered = false
    var nextTickStarted = false
    var sleepInterrupted = false
    var preparing: CGEventType?
    var samples: [IndependentDragInput.Sample] = []
    private(set) var types: [CGEventType] = []
    private(set) var points: [CGPoint] = []
    private(set) var sleeps: [Sleep] = []
    private(set) var eventTimes: [Int] = []
    private var clock = 0

    func post(_ event: CGEvent) {
        self.types.append(event.type)
        self.points.append(event.location)
        self.eventTimes.append(self.clock)
    }

    func sleep(_ duration: Duration) {
        let milliseconds = wholeMilliseconds(duration)
        self.sleeps.append(.init(eventsBefore: self.types.count, milliseconds: milliseconds))
        self.clock += milliseconds
    }
}

@MainActor
private final class DragPhaseGate {
    private var entered = false
    private var isOpen = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        self.entered = true
        let waiters = self.enteredWaiters
        self.enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !self.isOpen else { return }
        await withCheckedContinuation { self.openWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !self.entered else { return }
        await withCheckedContinuation { self.enteredWaiters.append($0) }
    }

    func open() {
        self.isOpen = true
        let waiters = self.openWaiters
        self.openWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

@MainActor
private struct DragPhaseFixture {
    let lifecycle: ExactWindowHeldPointerLifecycle
    let target: UIAutomationTarget.ExactWindow

    init(
        recorder: TimelineRecorder,
        blockOnMilliseconds: Int? = nil,
        gate: DragPhaseGate? = nil,
        primerGate: DragPhaseGate? = nil,
        watchdogGate: DragPhaseGate? = nil,
        pendingTick: DragPhaseGate? = nil,
        nextTick: DragPhaseGate? = nil,
        cancelAtMove: Int? = nil,
        generationLimit: Int = .max) throws
    {
        let bounds = CGRect(x: 10, y: 20, width: 400, height: 300)
        let identity = WindowMutationIdentity(
            windowID: 88,
            ownerProcessIdentifier: 44001,
            ownerProcessStartIdentity: 77,
            capturedBounds: bounds)
        let route = WindowRoutedPointerDriver.RouteReceipt(
            identity: identity,
            bounds: bounds,
            screenPoint: CGPoint(x: 80, y: 90))
        let driver = WindowRoutedPointerDriver(
            hasPostEventAccess: { true },
            resolveRoute: { _, _, _ in route },
            routeIsCurrent: { _ in recorder.windowCurrent },
            processGenerationIsCurrent: { _ in recorder.types.count < generationLimit },
            makeEvent: { specification, point in
                if let cancelAtMove, specification.type == .leftMouseDragged,
                   recorder.types.filter({ $0 == .leftMouseDragged }).count + 1 == cancelAtMove
                {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                recorder.preparing = specification.type
                return CGEvent(
                    mouseEventSource: nil,
                    mouseType: specification.type,
                    mouseCursorPosition: point,
                    mouseButton: specification.button)
            },
            stampWindowLocation: { _, _ in true },
            postSkyLight: { _, _ in false },
            postPublic: { event, _ in
                recorder.post(event)
                if event.type == .leftMouseUp {
                    watchdogGate?.open()
                    pendingTick?.open()
                    nextTick?.open()
                }
            },
            resolveTransport: { _ in .publicCGEvent },
            sleep: { _ in await primerGate?.enter() })
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drag-phase-tests-\(UUID().uuidString)", isDirectory: true)
        let now = Date(timeIntervalSinceReferenceDate: 10000)
        let monotonic = ContinuousClock.now
        self.lifecycle = ExactWindowHeldPointerLifecycle(
            laneCoordinator: DesktopOperationLaneCoordinator(coordinationRootURL: root),
            pointerDriver: driver,
            processStartIdentityProvider: { pid in pid == 55001 ? 9 : 77 },
            now: { now },
            monotonicNow: { monotonic },
            watchdogSleeper: {
                if let pendingTick, let nextTick {
                    if !recorder.pendingTickDelivered {
                        await pendingTick.enter()
                        try Task.checkCancellation()
                        recorder.pendingTickDelivered = true
                        return
                    }
                    recorder.nextTickStarted = true
                    nextTick.open()
                }
                try await Task.sleep(for: .milliseconds(2))
            },
            dragSleeper: { duration in
                recorder.sleep(duration)
                if recorder.types.count == 3, let pendingTick, let nextTick {
                    pendingTick.open()
                    await nextTick.enter()
                    try Task.checkCancellation()
                }
                if let watchdogGate {
                    // up が届くまで進めず、所要時間ではなく待機タスク自身の取消状態を調べる。
                    await watchdogGate.enter()
                    recorder.sleepInterrupted = Task.isCancelled
                    try Task.checkCancellation()
                }
                if let gate, wholeMilliseconds(duration) == blockOnMilliseconds {
                    await gate.enter()
                    try Task.checkCancellation()
                }
            })
        self.target = try UIAutomationTarget.ExactWindow(identity: identity, bounds: bounds)
    }

    func request(
        to: CGPoint = CGPoint(x: 180, y: 190),
        phases: ExactWindowDragPhases) -> ExactWindowDragRequest
    {
        ExactWindowDragRequest(
            snapshotID: "ps1_0123456789abcdef0123456789abcdef",
            target: self.target,
            from: CGPoint(x: 80, y: 90),
            to: to,
            durationMilliseconds: 100,
            steps: 5,
            phases: phases)
    }
}

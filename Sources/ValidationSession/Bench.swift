import Foundation
import ValidationCore
#if os(macOS)
import Combine
#endif

/// One board under validation, as the interface sees it.
///
/// Built from the events the engine emits, never by touching the engine. In the previous generation
/// this type lived inside the core library and the engine wrote to it directly, which is how it
/// became a main-actor observable object and dragged every board's USB and adb work onto the main
/// thread with it. The engine here does not know this type exists.
@MainActor
package final class Bench: Identifiable {
    #if os(macOS)
    package let objectWillChange = ObservableObjectPublisher()
    package var selection: Selection = .summary { willSet { willChange() } }
    #endif

    /// SwiftUI observes whole events rather than individual field assignments.
    private func willChange() {
        #if os(macOS)
        objectWillChange.send()
        #endif
    }

    /// Sidebar selection within this board's pages.
    package enum Selection: Hashable {
        case item(String)      // by code, so an index cannot drift
        case summary
    }

    package let id = UUID()
    /// Addresses this board in maskrom: the tool's device id, whose first two parts name the socket.
    package let deviceID: String
    /// What to run on it. Handed to the core, which runs exactly one board.
    package let plan: RunPlan
    package let model: BoardModel
    package let flow: ValidationFlow
    package let items: [TestItem]

    /// Read from OTP during the first maskrom item; nil until then.
    package private(set) var serial: String?

    package private(set) var results: [String: ItemResult] = [:]
    /// Code of the running item; nil means nothing is.
    package private(set) var runningCode: String?
    package var isFinished = false
    /// The item the run stopped at, if it did.
    package private(set) var terminatedAt: String?
    /// Whether this board has been seen in maskrom.
    package private(set) var maskromSeen = false

    package var reportURL: URL? { willSet { willChange() } }
    package var reportError: String? { willSet { willChange() } }
    package var runFolder: URL? { willSet { willChange() } }
    package var startedAt: Date?
    package private(set) var finishedAt: Date?
    package private(set) var run: Run?
    /// Set when the board could not be taken at all. Never a verdict.
    package private(set) var refusedWhy: String?

    /// Progress inside a flashing item.
    private var step: StepProgress?
    private var stepChangedAt: Date?
    /// Progress inside a long-running item, including the stretches the board is away.
    private var long: LongTestProgress?
    /// Which item the long progress belongs to.
    private var longCode: String?

    package init(deviceID: String, plan: RunPlan) {
        self.deviceID = deviceID
        self.plan = plan
        self.model = plan.model
        self.flow = plan.flow
        self.items = plan.items
    }

    // MARK: - What the views ask of it

    package var portChain: String { deviceID.split(separator: "-").prefix(2).joined(separator: "-") }
    package var title: String {
        "\(model.displayName) · \(flow.displayName) · \(serial ?? "插座 \(portChain)")"
    }
    package func item(_ code: String) -> TestItem? { items.first { $0.code == code } }
    package func stepProgress(of code: String) -> StepProgress? { step?.code == code ? step : nil }
    package func longProgress(of code: String) -> LongTestProgress? { longCode == code ? long : nil }

    package var totalDuration: TimeInterval? {
        guard let startedAt, let finishedAt else { return nil }
        return finishedAt.timeIntervalSince(startedAt)
    }

    /// Only the write phase reports percent. The boot wait and long tests have their own clocks.
    var stalledFlashDuration: TimeInterval? {
        guard isRunning, let step, step.metric == .percent, step.code == runningCode,
              TestItem.flashCodes.contains(step.code), let stepChangedAt else { return nil }
        let elapsed = Date().timeIntervalSince(stepChangedAt)
        return elapsed > Thresholds.flashIdleLimitSeconds ? elapsed : nil
    }

    package var isFlashStalled: Bool { stalledFlashDuration != nil }

    // MARK: - Derived readings

    package func displayState(of code: String) -> ItemDisplayState {
        if runningCode == code { return .running }
        if let r = results[code], let c = Conclusion.of(r) { return .done(c) }
        // Nothing recorded: either it is still to come, or the run ended before reaching it.
        if terminatedAt != nil || isFinished { return .notRun }
        let mine = items.firstIndex { $0.code == code } ?? 0
        let now = runningCode.flatMap { c in items.firstIndex { $0.code == c } } ?? -1
        return mine < now ? .notRun : .pending
    }

    package var passedItems: [TestItem] {
        items.filter { results[$0.code].flatMap(Conclusion.of) == .passed }
    }
    package var recordOnlyItems: [TestItem] {
        items.filter { results[$0.code].flatMap(Conclusion.of) == .recordOnly }
    }

    /// Shared by the console, batch completion and the Mac quit guard.
    package var isRunning: Bool { !isFinished }

    /// Where the run got to. A manual stop and a defect are never merged: one is the operator's
    /// action, the other a statement about the board.
    package var ending: Ending {
        if let refusedWhy { return .noResult(refusedWhy) }
        guard !isRunning else { return .running }
        if let stopped = run?.stoppedAt {
            return results[stopped]?.condemnsMaterial == true ? .failed(stopped)
                                                              : .noResult(stopped)
        }
        return .completed
    }

    // MARK: - Taking events

    private func clearProgress() {
        step = nil
        stepChangedAt = nil
        long = nil
        longCode = nil
    }

    package func apply(_ event: RunEvent, at now: Date = Date()) {
        willChange()
        switch event {
        case .waitingForBoard:
            startedAt = startedAt ?? now
        case let .boardBound(serial, _):
            self.serial = serial
            // The identity the board reports over adb is not kept here: nothing on screen shows it,
            // and the report takes it from the engine's own record. `rkval` prints it from the event.
            maskromSeen = true
        case let .itemStarted(item):
            runningCode = item.code
            clearProgress()
            startedAt = startedAt ?? now
            maskromSeen = true
        case let .itemFinished(item, result):
            results[item.code] = result
            runningCode = nil
            clearProgress()
        case let .step(s):
            if step != s { stepChangedAt = now }
            step = s
        case let .longTest(code, p):
            longCode = code
            long = p
        case let .finished(run):
            self.run = run
            serial = run.board.serial ?? serial
            terminatedAt = run.stoppedAt
            finishedAt = now
            isFinished = true
            runningCode = nil
            clearProgress()
        }
    }

    /// The session refused to start the board, so it shows with a reason and no record.
    ///
    /// Nothing ran, so there is nothing to write: a report for a board that never started would be
    /// a document about nothing. The console and the summary read this through `ending`.
    package func refuse(_ why: String) {
        willChange()
        refusedWhy = why
        isFinished = true
        finishedAt = Date()
    }
}

/// One click of 开始验证: a configuration and the boards confirmed for it.
///
/// A batch groups work. It is not a unit of result — every board carries its own, and there is no
/// such thing as a batch verdict.
@MainActor
package final class Batch: Identifiable {

    package let id = UUID()
    package let batchID: String
    package let model: BoardModel
    package let flow: ValidationFlow
    package let folder: URL?
    /// Formatted once: the console redraws every second and this cannot change.
    package let startedText: String
    package let benches: [Bench]

    package init(batchID: String, model: BoardModel, flow: ValidationFlow, items: [TestItem],
                 burninPhases: Set<BurninPhase>, deviceIDs: [String], folder: URL?,
                 scale: RunScale = .default, image: PreparedImage? = nil) {
        self.batchID = batchID
        self.model = model
        self.flow = flow
        self.folder = folder
        self.startedText = operatorStamp.string(from: Date())
        self.benches = deviceIDs.map { id in
            Bench(deviceID: id,
                  plan: RunPlan(batchID: batchID, model: model, flow: flow, items: items,
                                burninPhases: burninPhases, deviceID: id,
                                scale: scale, image: image))
        }
    }

    package func bench(_ deviceID: String) -> Bench? {
        benches.first { $0.deviceID == deviceID }
    }

    package var finishedCount: Int { benches.filter(\.isFinished).count }
    package var isRunning: Bool { benches.contains(where: \.isRunning) }

}

#if os(macOS)
extension Bench: ObservableObject {}
extension Batch: ObservableObject {}
#endif

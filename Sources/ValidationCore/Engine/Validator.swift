import Foundation

/// What to validate. Chosen once, then fixed for the run's life.
public struct RunPlan {
    public let batchID: String
    public let runID: String
    public let model: BoardModel
    public let flow: ValidationFlow
    public let items: [TestItem]
    public let burninPhases: Set<BurninPhase>
    /// The maskrom tool's device id — the bus and port chain that addresses this socket.
    public let deviceID: String
    /// Serial of a board that is already running our test firmware, for a sequence that contains no
    /// flashing item. nil in the full flow, where the serial is read out of OTP in maskrom instead.
    public var boardSerial: String?

    /// How much this run asks of the board, and therefore what its items are judged against.
    /// The report states these amounts plainly rather than measuring them against anything.
    public var scale = RunScale.default

    public var burninSeconds: Int {
        get { scale.burninSeconds } set { scale.burninSeconds = newValue }
    }
    public var cycles: Int {
        get { scale.cycles } set { scale.cycles = newValue }
    }
    public var emmcTargetN: Int {
        get { scale.emmcTargetN } set { scale.emmcTargetN = newValue }
    }
    /// The image to flash, when the sequence flashes. Fetched once, before any board is opened.
    public var image: PreparedImage?

    public init(batchID: String, runID: String = UUID().uuidString,
                model: BoardModel, flow: ValidationFlow,
                items: [TestItem], burninPhases: Set<BurninPhase>,
                deviceID: String, boardSerial: String? = nil,
                scale: RunScale = .default,
                image: PreparedImage? = nil) {
        self.batchID = batchID
        self.runID = runID
        self.model = model
        self.flow = flow
        self.items = items
        self.burninPhases = burninPhases
        self.deviceID = deviceID
        self.boardSerial = boardSerial
        self.scale = scale
        self.image = image
    }
}

/// What the engine tells whoever is watching. A caller maps these to whatever it needs —
/// lines on a terminal, observable state in a view — at its own boundary.
///
/// The engine emits and forgets. In the first iteration it drove an `ObservableObject` directly,
/// which is how `@MainActor` spread from a view all the way into the board I/O.
public enum RunEvent {
    case waitingForBoard(deviceID: String)
    case boardBound(serial: String, identity: String)
    case itemStarted(TestItem)
    case itemFinished(TestItem, ItemResult)
    /// Progress inside a flashing item.
    case step(StepProgress)
    /// Progress inside a long-running item.
    case longTest(code: String, LongTestProgress)
    /// The run ended, for whatever reason. Always emitted exactly once.
    case finished(Run)
}

/// Runs one board's sequence.
///
/// Everything it touches is injected, so the whole sequence can be exercised against a declared
/// board — which is the only way the decisions in here are reachable at all: on real hardware one
/// pass costs upwards of sixty hours.
public struct Validator {

    let plan: RunPlan
    let tool: any MaskromTool
    /// Builds the adb session once the board's serial is known, which is only after flashing.
    let boardSession: (String) -> (any BoardSession)?
    let flashTool: (any Flasher)?
    var clock: any RunClock = SystemClock()
    /// Where board-side logs are pulled to. nil skips archiving.
    var archiveFolder: URL?

    /// The bench as it ships: the bundled tools, real adb, real flashing.
    ///
    /// One board, one record. Running several boards at once is the caller's to arrange — the
    /// window does it with a task group over several of these. That used to live in here, which
    /// bought one thing the window already had for free and cost three classes of concurrency
    /// defect; see docs/decisions.md.
    public static func live(plan: RunPlan, archiveFolder: URL?) -> Validator? {
        guard let cli = DdrCli() else { return nil }
        return Validator(plan: plan, tool: cli,
                         boardSession: { Adb(serial: $0) },
                         flashTool: FlashTool(), archiveFolder: archiveFolder)
    }

    // MARK: - Running

    public func run(onEvent: @escaping (RunEvent) -> Void) async -> Run {
        var state = State(plan: plan)

        // A sequence that cannot work is refused before a board is touched, not halfway through.
        if let refusal = sequenceRefusal() {
            state.finish(refusing: refusal, plan: plan)
            let run = state.run(plan: plan)
            onEvent(.finished(run))
            return run
        }

        if plan.items.contains(where: { $0.domain == .maskrom }) {
            onEvent(.waitingForBoard(deviceID: plan.deviceID))
            guard await waitForBoard() else {
                // Cancelled, or the board is not there. Either way nothing was measured, and a board
                // that has gone says nothing about the material on it.
                if !Task.isCancelled {
                    state.finish(refusing: "板卡 \(plan.deviceID) 不在 maskrom。"
                                         + "配置本批次时它在位，现在总线上找不到它 —— "
                                         + "请检查线缆与插座，或重新按入 maskrom。",
                                 plan: plan, asPrecondition: true)
                }
                let run = state.run(plan: plan)
                onEvent(.finished(run))
                return run
            }

            // One `--detect`, kept so T01 reads the same one rather than running its own.
            let detected = await tool.detect(deviceID: plan.deviceID)
            state.detected = detected
            if let identity = DdrCli.Identity(from: detected) {
                state.serial = identity.serial
                state.cpuid = identity.cpuid
                state.chipVariant = identity.variant
            } else if plan.items.contains(where: { $0.domain == .board }) {
                // Before flashing, for the same reason as the gate below: the OTP serial is how this
                // board is found again on adb once it boots, and several boards finish flashing at
                // once. Without it the flash still succeeds and the whole board-side half is then
                // 未得结果 — a wasted write and a wasted run. Refused, never a verdict: not knowing
                // which board this is says nothing about the material on it.
                state.finish(refusing: "读不到芯片 OTP，刷机后无法在多块板里认出这一块。"
                                     + "请检查线缆与插座，或重新按入 maskrom。",
                             plan: plan, asPrecondition: true)
                let run = state.run(plan: plan)
                onEvent(.finished(run))
                return run
            }

            // The OTP marking is recorded and nothing is decided by it. It used to gate flashing:
            // a board whose marking named a *different* model was refused before anything was
            // written to it. That gate only ever reached boards sharing a maskrom PID — the board
            // list and T04 both filter on it, and a PID is a SoC fact — so in practice it separated
            // one pair on one SoC, and the owner's call is that a same-SoC board is not the
            // software's to stop. The marking still reaches the report; nobody compares it here.
        } else {
            // Nothing in this sequence happens in maskrom, so there is no OTP read to take the
            // serial from: the board named here is already running our test firmware, and reports
            // that serial itself over adb. Only a partial selection gets here — `sequenceRefusal`
            // keeps the full sequence starting in maskrom, where the anti-misflash gates live.
            state.serial = plan.boardSerial
        }

        await runItems(&state, onEvent: onEvent)

        state.finishedAt = Date()
        let run = state.run(plan: plan)
        onEvent(.finished(run))
        return run
    }

    /// A sequence that cannot work is refused before a board is touched.
    private func sequenceRefusal() -> String? {
        if plan.items.contains(where: { $0.domain == .board }),
           !plan.items.contains(where: { TestItem.flashCodes.contains($0.code) }),
           plan.boardSerial == nil {
            // Board items need our test firmware on the board. Normally the sequence puts it there
            // itself; naming an already-flashed board is the other way to satisfy that, and it is
            // what makes a board-item selection re-runnable without spending a flash on each try.
            return "序列不自洽：含板载测试项，却既不含刷机项，也没有指定一块已刷好测试固件的板子。"
                 + "板载测试要求板上跑着我们编译的测试固件。"
        }
        // Whether the bundled CLIs are present is the caller's business: the engine is handed the
        // tools it needs, and reaching for a global here is what made it untestable last time.
        return nil
    }

    /// Waits for this bench's own board to be enumerated, briefly.
    ///
    /// Bounded, unlike the first version of this. That one waited without limit, on the reasoning
    /// that putting a board into maskrom is a manual step and the operator is standing there — true
    /// of a flow where you started the program and then pressed the button. A batch does not work
    /// that way: a board is named because it was already listed, and claimed before its bench
    /// started. If it is not on the bus now, it left.
    ///
    /// The unlimited version turned one absent board into a batch that never ends. Its other boards
    /// finished, wrote their reports, released their sockets — and `rkval run` still did not return,
    /// found on a two-board run where one board dropped off the bus mid-way.
    ///
    /// The window only has to cover re-enumeration jitter, so it is the same one a board gets
    /// between items.
    private func waitForBoard() async -> Bool {
        let began = clock.now
        while !Task.isCancelled {
            if await tool.device(id: plan.deviceID) != nil { return true }
            if clock.elapsed(since: began, exceeds: Thresholds.maskromWaitSeconds) { return false }
            await clock.sleep(seconds: 1.5)
        }
        return false
    }

    // MARK: - The sequence

    private func runItems(_ state: inout State,
                          onEvent: @escaping (RunEvent) -> Void) async {
        let power = PowerAssertion()
        // No hours named: T07 and T08 are bounded by a count, so how long a run takes is the
        // board's to determine and is not known when it starts.
        power.begin(reason: "Rockchip 物料验证进行中（长测）")
        defer { power.end() }

        let maskrom = MaskromItems(cli: tool, soc: plan.model.soc, deviceID: plan.deviceID)
        var board: BoardItems?
        var emmc: EmmcItems?

        for item in plan.items {
            if Task.isCancelled { return }
            onEvent(.itemStarted(item))
            let startedAt = Date()

            // A maskrom item waits for its own board to settle first.
            if item.domain == .maskrom, await !tool.settled(deviceID: plan.deviceID, clock: clock) {
                state.record(item, interrupted:
                    "设备 \(plan.deviceID) 未在预期时间内重新枚举回 maskrom",
                    startedAt: startedAt, onEvent: onEvent)
                return
            }

            // After flashing, this board is the one reporting the serial read from its OTP before
            // the run. Other boards are flashing at the same time; only the serial tells them apart.
            if item.domain == .board, board == nil {
                guard let serial = state.serial else {
                    state.record(item, interrupted: "未能在 maskrom 阶段读到芯片 serial，"
                               + "无法在多板并行下确认哪台是本工位的板子。",
                               startedAt: startedAt, onEvent: onEvent)
                    return
                }
                guard let adb = boardSession(serial) else {
                    state.record(item, interrupted: "adb 未随应用打包",
                                 startedAt: startedAt, onEvent: onEvent)
                    return
                }
                // T04 already judged that this board came back, so here it is a bind, not a wait.
                // A sequence with no flashing item addresses an already-running board, and that one
                // still gets the full window.
                let flashes = plan.items.contains { TestItem.flashCodes.contains($0.code) }
                guard await adb.waitOnline(timeout: flashes ? 30 : Double(Thresholds.bootBackSeconds),
                                           clock: clock) else {
                    if Task.isCancelled { return }
                    state.record(item, interrupted:
                        "刷机后板子 \(serial) 未在预期时间内启动并连上 adb。",
                        startedAt: startedAt, onEvent: onEvent)
                    return
                }
                state.boardUptimeAtBind = await adb.uptimeSeconds()
                let reported = await adb.identity().display
                state.boardIdentity = reported
                onEvent(.boardBound(serial: serial, identity: reported))

                board = BoardItems(adb: adb, soc: plan.model.soc,
                                   channels: state.measurementInt("T01", "通道数"),
                                   busBitsPerChannel: state.measurementInt("T01", "每通道位宽"),
                                   clock: clock)
                emmc = EmmcItems(adb: adb, clock: clock)
            }

            var result = await execute(item, maskrom: maskrom, board: board, emmc: emmc,
                                       state: state, onEvent: onEvent)
            result.startedAt = startedAt
            result.finishedAt = Date()

            // Archival happens after the verdict and never changes it: new I/O must not become a
            // new source of misjudgement.
            if !result.criteria.contains(BoardItems.burnInDisconnected),
               result.execution?.boardUnavailable != true {
                await archive(item, adb: board?.adb)
            }

            state.results[item.code] = result
            onEvent(.itemFinished(item, result))

            if Flow.after(result, item: item) == .stop {
                state.stoppedAt = item.code
                return
            }
        }
    }

    private func execute(_ item: TestItem,
                         maskrom: MaskromItems,
                         board: BoardItems?,
                         emmc: EmmcItems?,
                         state: State,
                         onEvent: @escaping (RunEvent) -> Void) async -> ItemResult {
        let long: (LongTestProgress) -> Void = { onEvent(.longTest(code: item.code, $0)) }

        switch item.code {
        case "T01": return await maskrom.runT01(alreadyRead: state.detected)
        case "T02": return await maskrom.runT02()
        case "T03": return await maskrom.runT03()
        case "T04", "E01":
            // One emitter for both halves of this item, so the wait after the write reports the way
            // the write does.
            let stageEvent: (MaskromItems.FlashStage) -> Void = { stage in
                switch stage {
                case let .flashing(pct):
                    onEvent(.step(StepProgress(metric: .percent, code: item.code,
                                               label: "刷入镜像", done: Int64(pct ?? 0),
                                               total: pct == nil ? nil : 100)))
                case let .waitingForBoot(elapsed, limit):
                    onEvent(.step(StepProgress(metric: .seconds, code: item.code,
                                               label: "等待板子启动", done: Int64(elapsed),
                                               total: Int64(limit))))
                }
            }
            var flashed = await maskrom.runFlash(code: item.code, image: plan.image,
                                                 flashTool: flashTool, clock: clock, onStage: stageEvent)
            // Flashing is not finished when the tool exits 0; it is finished when the board it wrote
            // comes back up. Judged here rather than in the first board item, which is record-only
            // and so had no criterion to fail — a board that never booted used to read as "没测出
            // 带宽" instead of "刷完起不来".
            if flashed.verdict == .passed {
                await confirmBootBack(&flashed, state: state, onStage: stageEvent)
            }
            return flashed
        default:
            guard let board else {
                var r = ItemResult(code: item.code)
                r.interrupted("板载测试未就绪（adb 未连上）")
                return r
            }
            switch item.code {
            case "T05": return await board.runT05()
            case "T06": return await board.runT06(durationSeconds: plan.burninSeconds,
                                                  phases: plan.burninPhases, onProgress: long)
            case "T07": return await board.runT07(targetCycles: plan.cycles, onProgress: long)
            case "T08": return await board.runT08(targetBoots: plan.cycles, onProgress: long)
            default:
                guard let emmc else {
                    var r = ItemResult(code: item.code)
                    r.interrupted("eMMC 测试未就绪（adb 未连上）")
                    return r
                }
                switch item.code {
                case "E02": return await emmc.runE02()
                case "E03": return await emmc.runE03()
                case "E04": return await emmc.runE04()
                case "E05": return await emmc.runE05(targetN: plan.emmcTargetN, onProgress: long)
                // The same four cases as E03 with the same parameters, so the pair can be compared.
                // Its baseline is E03's readings, which is why it reads them out of the record
                // rather than measuring twice.
                case "E06": return await emmc.runE06(baseline: state.perfBaseline())
                default:
                    var r = ItemResult(code: item.code)
                    r.interrupted("本引擎不认识测试项 \(item.code)")
                    return r
                }
            }
        }
    }

    /// Waits for the freshly flashed board to report in, and makes that a criterion of the flash.
    ///
    /// Addressed by the serial read from OTP before flashing: several boards finish flashing at once
    /// and all appear on adb together, and only the serial says which one is this bench's.
    private func confirmBootBack(_ r: inout ItemResult, state: State,
                                 onStage: ((MaskromItems.FlashStage) -> Void)? = nil) async {
        guard let serial = state.serial else {
            // Ours, not the material's: without the serial we cannot tell this board from another.
            r.validity.append(.isTrue("已读到芯片 serial", false,
                                      expected: "maskrom 阶段读出 OTP serial"))
            r.conclude()
            return
        }
        guard let adb = boardSession(serial) else {
            r.validity.append(.isTrue("adb 随应用打包", false, expected: "Contents/Helpers/adb"))
            r.conclude()
            return
        }
        let began = clock.now
        let limit = Thresholds.bootBackSeconds
        let deadline = began + Double(limit)
        var online: Bool?
        var elapsed: TimeInterval = 0
        while !Task.isCancelled {
            let remaining = deadline - clock.now
            guard remaining > 0 else {
                // A zero-timeout lookup would discard the last device list.
                onStage?(.waitingForBoot(elapsed: limit, limit: limit))
                break
            }
            let status = await adb.onlineStatus(timeout: min(30, remaining))
            let finished = clock.now
            // The list must be available by the deadline, even if the query started in time.
            online = finished <= deadline ? status : nil
            elapsed = finished - began
            if online == true { break }
            onStage?(.waitingForBoot(elapsed: min(limit, Int(elapsed.rounded())), limit: limit))
            let left = deadline - clock.now
            guard left > 0 else { break }
            await clock.sleep(seconds: min(2, left))
        }
        if Task.isCancelled {
            r.interrupted("刷机后等待设备上线已取消")
            return
        }
        guard let up = online else {
            r.interrupted("未能在 \(limit) s 内通过 ADB 确认设备上线状态")
            return
        }
        r.criteria.append(.isTrue("刷机后设备上线", up,
                                  expected: "\(limit) s 内出现序列号 \(serial) 的设备"))
        if up { r.measurements.append(.num("首次启动耗时", elapsed.rounded(), "s")) }
        r.conclude()
    }

    /// Pulls one item's raw board-side logs, so the report carries what a person would have copied.
    private func archive(_ item: TestItem, adb: (any BoardSession)?) async {
        guard let folder = archiveFolder,
              let src = LongTest.archiveSource(for: item.code),
              let adb else { return }
        _ = await BoardArchive.capture(adb: adb, boardDirectory: src.dir, code: item.code,
                                       runFolder: folder, extraPaths: src.extras)
    }
}

// MARK: - The run being built

extension Validator {

    /// Mutable while the run is in progress; frozen into a `Run` at the end. Not observable: a
    /// caller learns what happened from `RunEvent`, which is what keeps the engine off any actor.
    struct State {
        var results: [String: ItemResult] = [:]
        var serial: String?
        var cpuid: String?
        var chipVariant: String?
        /// The `--detect` envelope read before flashing, handed to T01 so it reads the same one.
        var detected: DdrCli.JSONResult?
        var boardIdentity: String?
        var boardUptimeAtBind: Int?
        var startedAt = Date()
        var finishedAt: Date?
        var stoppedAt: String?

        init(plan: RunPlan) {}

        /// E03's four readings, so E06 can put them side by side with its own.
        func perfBaseline() -> [String: Double] {
            var out: [String: Double] = [:]
            for m in results["E03"]?.measurements ?? [] {
                if case let .number(v, unit) = m.value, unit == "MB/s" { out[m.name] = v }
            }
            return out
        }

        func measurementInt(_ code: String, _ name: String) -> Int? {
            guard let m = results[code]?.measurements.first(where: { $0.name == name }),
                  case let .number(v, _) = m.value else { return nil }
            return Int(v)
        }

        mutating func record(_ item: TestItem, interrupted why: String, startedAt: Date,
                             onEvent: (RunEvent) -> Void) {
            var r = ItemResult(code: item.code)
            r.interrupted(why)
            r.startedAt = startedAt
            r.finishedAt = Date()
            results[item.code] = r
            stoppedAt = item.code
            onEvent(.itemFinished(item, r))
        }

        /// Ends the run before it starts. The class matters: a missing tool is our environment,
        /// while a board that is not the one selected is a precondition, not a fault.
        mutating func finish(refusing why: String, plan: RunPlan, asPrecondition: Bool = false) {
            guard let first = plan.items.first else { return }
            var r = ItemResult(code: first.code)
            if asPrecondition { r.notStarted(why) } else { r.interrupted(why) }
            r.startedAt = Date()
            r.finishedAt = Date()
            results[first.code] = r
            stoppedAt = first.code
            finishedAt = Date()
        }

        func run(plan: RunPlan) -> Run {
            Run(schemaVersion: Run.currentSchema,
                runID: plan.runID, batchID: plan.batchID,
                model: plan.model, flow: plan.flow,
                board: .init(serial: serial, cpuid: cpuid, chipVariant: chipVariant,
                             socket: plan.deviceID, reported: boardIdentity,
                             uptimeAtBind: boardUptimeAtBind),
                burninPhases: BurninPhase.ordered(plan.burninPhases),
                scale: plan.scale,
                items: plan.items, results: results,
                startedAt: startedAt, finishedAt: finishedAt,
                stoppedAt: stoppedAt,
                toolVersions: BundledTools.toolVersions, appVersion: AppVersion.display)
        }
    }
}

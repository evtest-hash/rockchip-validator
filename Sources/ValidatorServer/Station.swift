import Foundation
import ValidationCore
import ValidationSession

@MainActor
final class Station {
    private let session = BatchSession()
    private let receipts: URL
    private let root: URL
    private var scanned: [MaskromScan.Board] = []
    private var batches: [Batch] = []
    private var requests: [UUID: Submission] = [:]
    // Overlapping submissions share the tab status until the next idle-to-busy transition.
    private var recentRequests: Set<UUID> = []
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(root: URL) throws {
        self.root = root
        receipts = root.appendingPathComponent(".requests", isDirectory: true)
        guard SafePath.isContained(receipts, in: root) else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        // Never reconstruct an execution from disk. Only identify unfinished work.
        let files = try FileManager.default.contentsOfDirectory(at: receipts, includingPropertiesForKeys: nil)
        for url in files where url.pathExtension == "json" && SafePath.isContained(url, in: receipts) {
            guard let data = try? Data(contentsOf: url),
                  var prior = try? JSONDecoder().decode(Submission.self, from: data),
                  prior.status == .preparing || prior.status == .running else { continue }
            prior.status = Archive(root: root).completed(prior) ? .finished : .interrupted
            requests[prior.requestID] = prior
            if prior.status == .interrupted { recentRequests.insert(prior.requestID) }
        }
        session.onChange = { [weak self] bench in self?.changed(bench) }
    }

    // Wait for a successful bind before changing receipts left by an earlier process.
    func persistRecovery() {
        for request in requests.values where request.status == .interrupted || request.status == .finished {
            update(request)
        }
    }

    private func receiptURL(_ id: UUID) -> URL {
        receipts.appendingPathComponent(id.uuidString + ".json")
    }

    func receipt(_ id: UUID) throws -> Submission? {
        if let known = requests[id] { return known }
        let url = receiptURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard SafePath.isContained(url, in: receipts) else { throw CocoaError(.fileReadNoPermission) }
        return try JSONDecoder().decode(Submission.self, from: Data(contentsOf: url))
    }

    private func save(_ request: Submission) throws {
        try JSONEncoder().encode(request).write(to: receiptURL(request.requestID), options: .atomic)
        requests[request.requestID] = request
        notify()
    }

    private var busy: Set<String> {
        var ids = session.inUse
        for request in requests.values where request.status == .preparing {
            ids.formUnion(request.deviceIDs)
        }
        return ids
    }

    func draft(_ input: DraftInput) async throws -> Draft {
        if let selection = input.selection { try validate(selection) }
        if input.refresh != false { scanned = await MaskromScan.attached() }
        return Draft(input, attached: scanned, busy: busy)
    }

    private func validate(_ selection: BatchSelection) throws {
        let options = TestItem.optionalItems(for: selection.flow, model: selection.model)
        let scale = selection.scale
        guard selection.picked.isSubset(of: options.map(\.code)),
              BatchSelection.burninAmounts.contains(where: { $0.0 == scale.burninSeconds }),
              BatchSelection.cycleAmounts.contains(where: { $0.0 == scale.cycles }),
              BatchSelection.emmcAmounts.contains(where: { $0.0 == scale.emmcTargetN })
        else { throw BatchSession.Failure.invalidSelection }
    }

    func devices() async -> [Device] {
        let attached = await MaskromScan.attached()
        let held = busy
        return attached.map {
            Device(deviceID: $0.deviceID, socket: $0.socket, pid: $0.pid, inUse: held.contains($0.deviceID))
        }
    }

    func submit(_ input: StartBatch) async throws -> Submission {
        let id = input.requestID
        if let previous = try receipt(id) { return previous }
        let selection = input.selection
        try validate(selection)
        guard !input.deviceIDs.isEmpty else { throw BatchSession.Failure.invalidSelection }
        guard MaskromScan.missingTools.isEmpty else { throw BatchSession.Failure.toolsMissing }

        let attached = await MaskromScan.attached()
        // Another client may have claimed the board while the scan was in flight.
        if let previous = try receipt(id) { return previous }
        let held = busy
        let candidates = selection.boards(attached, excluding: held).candidates
        guard input.deviceIDs.isSubset(of: candidates.map(\.deviceID)) else {
            throw BatchSession.Failure.unavailable
        }
        let request = Submission(requestID: id, deviceIDs: input.deviceIDs, status: .preparing)
        try save(request)
        if held.isEmpty { recentRequests.removeAll() }
        recentRequests.insert(id)
        Task { await launch(input, attached: attached) }
        return request
    }

    private func launch(_ input: StartBatch, attached: [MaskromScan.Board]) async {
        let id = input.requestID
        guard var request = requests[id] else { return }
        do {
            let batch = try await session.start(input.selection, confirmed: input.deviceIDs,
                                                attached: attached, root: root) { [weak self] progress in
                if case let .fetching(asset, done, total) = progress {
                    self?.requests[id]?.asset = asset
                    self?.requests[id]?.done = done
                    self?.requests[id]?.total = total
                    self?.requests[id]?.doneText = ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
                    self?.requests[id]?.totalText = total.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                    self?.notify()
                }
            }
            batches.append(batch)
            request.status = .running
            request.batchID = batch.batchID
        } catch {
            request.status = .failed
            request.error = "\(error.localizedDescription)。验证未开始。"
        }
        update(request)
    }

    private func update(_ request: Submission) {
        do { try save(request) }
        catch {
            requests[request.requestID] = request
            requests[request.requestID]?.error = error.localizedDescription
            notify()
        }
    }

    private func changed(_ bench: Bench) {
        if bench.isFinished,
           let batch = batches.first(where: { $0.batchID == bench.plan.batchID }), !batch.isRunning,
           var request = requests.values.first(where: { $0.batchID == batch.batchID }) {
            request.status = .finished
            update(request)
        } else {
            notify()
        }
    }

    func snapshot() -> Console {
        Console(batches: batches.map(Console.Card.init),
                requests: requests.values.sorted { $0.requestID.uuidString < $1.requestID.uuidString },
                tabStatus: Console.tabStatus(batches, requests: recentRequests.compactMap { requests[$0] }))
    }

    private func bench(_ id: String) -> Bench? {
        for batch in batches {
            if let bench = batch.benches.first(where: { $0.plan.runID == id }) {
                return bench
            }
        }
        return nil
    }

    func details(_ id: String) -> BoardDetails? { bench(id).map(BoardDetails.init) }

    private func notify() {
        for listener in listeners.values { listener.yield(()) }
    }

    // Slow clients only need the latest complete snapshot. A heartbeat also
    // reveals a disconnected client when no boards are running.
    func events() -> AsyncStream<Void> {
        let id = UUID()
        let (events, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listeners[id] = sink
        sink.yield(())
        let timer = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(15))
                sink.yield(())
            }
        }
        sink.onTermination = { [weak self] _ in
            timer.cancel()
            Task { @MainActor [weak self] in self?.listeners[id] = nil }
        }
        return events
    }
}

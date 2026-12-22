import Foundation
import ValidationCore

/// One session owns the process's sockets. Client lifetime never owns a running test.
@MainActor
package final class BatchSession {
    package enum ImageFetch: Equatable {
        case asking
        case fetching(asset: String, done: Int64, total: Int64?)
    }

    package enum Failure: LocalizedError {
        case unavailable, invalidSelection, toolsMissing
        package var errorDescription: String? {
            switch self {
            case .unavailable: return "目标设备不在位或已被占用"
            case .invalidSelection: return "未选择测试项"
            case .toolsMissing: return "程序内嵌工具缺失"
            }
        }
    }

    typealias Prepare = (BoardModel, @escaping (ImageFetch) -> Void) async throws -> PreparedImage
    typealias Execute = (RunPlan, URL, @escaping (RunEvent) -> Void) async throws -> Void

    private let registry = BenchRegistry()
    private let prepare: Prepare
    private let execute: Execute
    package var inUse: Set<String> { registry.inUse }
    package var onChange: ((Bench) -> Void)?
    package var onBatchFinished: (() -> Void)?

    private struct ImageProgress {
        var latest: ImageFetch?
        var listeners: [(ImageFetch) -> Void]
    }

    // The cache keeps only one file per model. Keep that file pinned while any
    // batch is using it, including the interval before its flash item starts.
    private var images: [BoardModel: (task: Task<PreparedImage, Error>, progress: ImageProgress?)] = [:]
    private var imageUsers: [BoardModel: Int] = [:]

    package convenience init() {
        self.init(prepare: { model, update in
            var name = ""
            return try await ImageSupply.prepare(model: model, onAsset: { asset in
                name = asset
                update(.fetching(asset: asset, done: 0, total: nil))
            }, onProgress: { done, total in
                update(.fetching(asset: name, done: done, total: total))
            })
        }, execute: { plan, folder, send in
            guard let validator = Validator.live(plan: plan, archiveFolder: folder) else {
                throw Failure.toolsMissing
            }
            _ = await validator.run(onEvent: send)
        })
    }

    init(prepare: @escaping Prepare, execute: @escaping Execute) {
        self.prepare = prepare
        self.execute = execute
    }

    package func start(_ selection: BatchSelection, confirmed: Set<String>,
                       attached: [MaskromScan.Board], root: URL = ArchiveRoot.default,
                       onImage: @escaping (ImageFetch) -> Void = { _ in }) async throws -> Batch {
        let items = selection.resolvedItems
        guard !items.isEmpty else { throw Failure.invalidSelection }
        let ids = selection.boards(attached, excluding: inUse).candidates
            .map(\.deviceID).filter(confirmed.contains)
        guard ids.count == confirmed.count,
              ids.allSatisfy({ SafePath.component($0) == $0 }), registry.take(ids)
        else { throw Failure.unavailable }

        let model = selection.model
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let base = "\(model.code)-\(selection.flow == .ddr ? "DDR" : "EMMC")-\(stamp.string(from: Date()))"
        do {
            let image = selection.needsImage ? try await image(for: model, onImage) : nil
            let folder = try newFolder(root: root, name: base)
            let batch = Batch(batchID: folder.lastPathComponent, model: model, flow: selection.flow,
                              items: items, burninPhases: selection.burninPhases,
                              deviceIDs: ids, folder: folder, scale: selection.scale, image: image)
            for bench in batch.benches {
                let dir = folder.appendingPathComponent(bench.deviceID, isDirectory: true)
                Task { await self.drive(bench, in: batch, folder: dir) }
            }
            return batch
        } catch {
            ids.forEach(registry.release)
            if selection.needsImage { releaseImage(model) }
            throw error
        }
    }

    private func newFolder(root: URL, name: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var folder = root.appendingPathComponent(name, isDirectory: true)
        var suffix = 1
        while fm.fileExists(atPath: folder.path) {
            suffix += 1
            folder = root.appendingPathComponent("\(name)-\(suffix)", isDirectory: true)
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func image(for model: BoardModel, _ update: @escaping (ImageFetch) -> Void) async throws -> PreparedImage {
        imageUsers[model, default: 0] += 1
        update(.asking)
        if let existing = images[model] {
            images[model]?.progress?.listeners.append(update)
            if let latest = existing.progress?.latest { update(latest) }
            return try await existing.task.value
        }
        let task = Task { [prepare] in
            let (events, sink) = AsyncStream<ImageFetch>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let reader = Task {
                for await event in events {
                    self.images[model]?.progress?.latest = event
                    for notify in self.images[model]?.progress?.listeners ?? [] { notify(event) }
                }
            }
            let result = await Task { try await prepare(model) { sink.yield($0) } }.result
            sink.finish()
            await reader.value
            self.images[model]?.progress = nil
            return try result.get()
        }
        images[model] = (task, ImageProgress(listeners: [update]))
        return try await task.value
    }

    private func releaseImage(_ model: BoardModel) {
        guard let count = imageUsers[model] else { return }
        if count == 1 {
            imageUsers[model] = nil
            images[model] = nil
        } else {
            imageUsers[model] = count - 1
        }
    }

    private func drive(_ bench: Bench, in batch: Batch, folder: URL) async {
        defer {
            registry.release(bench.deviceID)
            if !batch.isRunning {
                if bench.plan.image != nil { releaseImage(batch.model) }
                onBatchFinished?()
            }
            onChange?(bench)
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            bench.runFolder = folder
            let (events, sink) = AsyncThrowingStream<RunEvent, Error>.makeStream()
            Task { [execute] in
                do {
                    try await execute(bench.plan, folder) { sink.yield($0) }
                    sink.finish()
                } catch { sink.finish(throwing: error) }
            }
            // Single consumer preserves engine order, including itemFinished -> itemStarted.
            for try await event in events {
                bench.apply(event)
                if case .finished = event { break }
                onChange?(bench)
            }
            guard let run = bench.run else {
                bench.refuse("未得结果")
                return
            }
            if let url = RunStore.write(run, into: folder) { bench.reportURL = url }
            else { bench.reportError = "无法写入 \(folder.lastPathComponent)" }
        } catch {
            bench.refuse(error.localizedDescription)
        }
    }
}

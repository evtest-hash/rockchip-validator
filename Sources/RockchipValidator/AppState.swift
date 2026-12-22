import Foundation
import ValidationCore
import ValidationSession

/// The Mac window owns navigation, its draft and the Dock. The shared session
/// admits batches and continues driving their boards when the screen changes.
@MainActor
final class AppState: ObservableObject {
    enum Screen: Equatable { case console, newBatch, history }

    @Published var screen: Screen = .console
    @Published var selection = BatchSelection() {
        didSet {
            if selection.model != oldValue.model {
                confirmed.formIntersection(candidates.map(\.deviceID))
            }
        }
    }
    @Published var confirmed: Set<String> = []
    @Published var batches: [Batch] = []
    @Published var openBench: UUID?
    @Published var attached: [MaskromScan.Board] = [] {
        // Preparing the image reserves our own selection, hiding it from candidates.
        didSet { confirmed.formIntersection(attached.map(\.deviceID)) }
    }
    @Published var isScanning = false
    @Published var imageFetch: BatchSession.ImageFetch?
    @Published var fetchError: String?
    @Published var history: [RunStore.PastBatch] = []
    @Published private(set) var historyLoading = false

    let dock = DockAttention.live
    private let session: BatchSession

    convenience init() { self.init(session: BatchSession()) }

    init(session: BatchSession) {
        self.session = session
        session.onBatchFinished = { [weak self] in self?.dock.batchFinished() }
        session.onChange = { [weak self] bench in
            if bench.isFinished { Task { await self?.scan() } }
        }
    }

    var allBenches: [Bench] { batches.flatMap(\.benches) }

    func loadHistory(limit: Int = 50) async {
        historyLoading = true
        history = await Task.detached(priority: .userInitiated) {
            RunStore.past(limit: limit)
        }.value
        historyLoading = false
    }

    var candidates: [MaskromScan.Board] {
        selection.boards(attached, excluding: session.inUse).candidates
    }

    var excludedCounts: (claimed: Int, otherModel: Int) {
        let boards = selection.boards(attached, excluding: session.inUse)
        return (boards.claimed, boards.otherModel)
    }

    func scan() async {
        guard !isScanning else { return }
        isScanning = true
        attached = await MaskromScan.attached()
        isScanning = false
    }

    func newBatch() {
        confirmed = Set(candidates.map(\.deviceID))
        screen = .newBatch
    }

    func cancelNewBatch() {
        confirmed = []
        screen = .console
    }

    func startBatch(root: URL = ArchiveRoot.default) {
        guard imageFetch == nil, !confirmed.isEmpty, !selection.resolvedItems.isEmpty else { return }
        let ids = confirmed.intersection(candidates.map(\.deviceID))
        guard !ids.isEmpty else { return }
        fetchError = nil
        imageFetch = selection.needsImage ? .asking : nil
        Task { [selection, attached] in
            defer { imageFetch = nil }
            do {
                let batch = try await session.start(selection, confirmed: ids, attached: attached,
                                                    root: root) { [weak self] in self?.imageFetch = $0 }
                batches.append(batch)
                confirmed = []
                screen = .console
            } catch {
                fetchError = "\(error.localizedDescription)。验证未开始。"
            }
        }
    }
}

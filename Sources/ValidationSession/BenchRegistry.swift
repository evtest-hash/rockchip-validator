/// One registry per process. A batch reserves all its sockets before preparing
/// its image. A rejected batch must leave every free socket available.
@MainActor
final class BenchRegistry {
    private(set) var inUse: Set<String> = []

    func take(_ keys: [String]) -> Bool {
        let requested = Set(keys)
        guard !requested.isEmpty, requested.count == keys.count,
              inUse.isDisjoint(with: requested) else { return false }
        inUse.formUnion(requested)
        return true
    }

    func release(_ key: String) {
        inUse.remove(key)
    }
}

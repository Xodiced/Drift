import Foundation

/// Works out new queue orders. `queue` is the whole queue, front first.
public enum QueueOrder {
    /// A drag and drop. `rows` is what the list shows, which a filter may have
    /// shortened, and `offset` is where in those rows the drop landed.
    public static func dropping(_ moved: [UUID], at offset: Int, in rows: [UUID], queue: [UUID]) -> [UUID] {
        let moving = Set(moved)
        let block = queue.filter(moving.contains) // keeps their relative order
        var rest = queue.filter { !moving.contains($0) }
        let offset = min(max(offset, 0), rows.count)

        // Land next to a visible neighbor, so hidden torrents stay where they are.
        if let next = rows[offset...].first(where: rest.contains) {
            rest.insert(contentsOf: block, at: rest.firstIndex(of: next)!)
        } else if let previous = rows[..<offset].last(where: rest.contains) {
            rest.insert(contentsOf: block, at: rest.firstIndex(of: previous)! + 1)
        } else {
            return queue
        }
        return rest
    }

    public static func movingToTop(_ ids: Set<UUID>, queue: [UUID]) -> [UUID] {
        queue.filter(ids.contains) + queue.filter { !ids.contains($0) }
    }

    public static func movingToBottom(_ ids: Set<UUID>, queue: [UUID]) -> [UUID] {
        queue.filter { !ids.contains($0) } + queue.filter(ids.contains)
    }
}

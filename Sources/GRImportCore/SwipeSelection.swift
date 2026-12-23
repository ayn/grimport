import Foundation

/// Selection state for one pointer drag across the thumbnail grid.
public struct SwipeSelection {
    private let selecting: Bool
    private var previous: CGPoint

    public init(startID: String, start: CGPoint, selection: inout Set<String>) {
        selecting = !selection.contains(startID)
        previous = start
        apply(startID, to: &selection)
    }

    public mutating func extend(to point: CGPoint, frames: [String: CGRect], selection: inout Set<String>) {
        for (id, frame) in frames where Self.intersects(frame, from: previous, to: point) {
            apply(id, to: &selection)
        }
        previous = point
    }

    private func apply(_ id: String, to selection: inout Set<String>) {
        if selecting { selection.insert(id) }
        else { selection.remove(id) }
    }

    /// Clip the pointer segment to both rectangle axes. This catches tiles
    /// crossed between mouse events without selecting the whole bounding box.
    private static func intersects(_ frame: CGRect, from start: CGPoint, to end: CGPoint) -> Bool {
        guard !frame.isEmpty else { return false }
        var lower: CGFloat = 0
        var upper: CGFloat = 1
        for (origin, delta, minimum, maximum) in [
            (start.x, end.x - start.x, frame.minX, frame.maxX),
            (start.y, end.y - start.y, frame.minY, frame.maxY),
        ] {
            if delta == 0 {
                guard origin >= minimum && origin <= maximum else { return false }
                continue
            }
            let first = (minimum - origin) / delta
            let second = (maximum - origin) / delta
            lower = max(lower, min(first, second))
            upper = min(upper, max(first, second))
            guard lower <= upper else { return false }
        }
        return true
    }
}

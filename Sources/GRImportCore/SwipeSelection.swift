import Foundation

/// Selection state for one rectangular pointer drag across the thumbnail grid.
public struct SwipeSelection {
    private let selecting: Bool
    private let initialSelection: Set<String>
    private let startID: String
    private let start: CGPoint
    public private(set) var rectangle: CGRect

    public init(startID: String, start: CGPoint, selection: inout Set<String>) {
        selecting = !selection.contains(startID)
        initialSelection = selection
        self.startID = startID
        self.start = start
        rectangle = CGRect(origin: start, size: .zero)
        if selecting { selection.insert(startID) }
        else { selection.remove(startID) }
    }

    public mutating func extend(to point: CGPoint, frames: [String: CGRect], selection: inout Set<String>) {
        rectangle = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                           width: abs(start.x - point.x), height: abs(start.y - point.y))
        // Inclusive bounds also cover a perfectly horizontal or vertical drag.
        let affected = Set(frames.compactMap { id, frame in
            !frame.isEmpty && frame.minX <= rectangle.maxX && frame.maxX >= rectangle.minX
                && frame.minY <= rectangle.maxY && frame.maxY >= rectangle.minY ? id : nil
        }).union([startID])
        // Recalculate from the original selection so shrinking the rectangle
        // restores any items that are no longer inside it.
        selection = selecting ? initialSelection.union(affected) : initialSelection.subtracting(affected)
    }
}

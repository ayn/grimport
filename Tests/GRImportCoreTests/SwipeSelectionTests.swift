import Foundation
import XCTest
@testable import GRImportCore

final class SwipeSelectionTests: XCTestCase {
    private let frames = [
        "a": CGRect(x: 0, y: 0, width: 10, height: 10),
        "b": CGRect(x: 12, y: 0, width: 10, height: 10),
        "c": CGRect(x: 24, y: 0, width: 10, height: 10),
        "d": CGRect(x: 12, y: 12, width: 10, height: 10),
    ]

    func testFastSwipeSelectsRowAndShrinksSelectionWhenBacktracking() {
        var selected: Set<String> = ["unrelated"]
        var swipe = SwipeSelection(startID: "a", start: CGPoint(x: 5, y: 5), selection: &selected)
        XCTAssertEqual(selected, ["unrelated", "a"])
        swipe.extend(to: CGPoint(x: 29, y: 5), frames: frames, selection: &selected)
        XCTAssertEqual(selected, ["unrelated", "a", "b", "c"])
        swipe.extend(to: CGPoint(x: 5, y: 5), frames: frames, selection: &selected)
        XCTAssertEqual(selected, ["unrelated", "a"])
    }

    func testStartingOnSelectedTileDeselectsRectangleAndRestoresExcludedTiles() {
        var selected: Set<String> = ["a", "b", "d"]
        var swipe = SwipeSelection(startID: "a", start: CGPoint(x: 5, y: 5), selection: &selected)
        XCTAssertEqual(selected, ["b", "d"])
        swipe.extend(to: CGPoint(x: 29, y: 5), frames: frames, selection: &selected)
        XCTAssertEqual(selected, ["d"])
        swipe.extend(to: CGPoint(x: 5, y: 5), frames: frames, selection: &selected)
        XCTAssertEqual(selected, ["b", "d"])
    }

    func testDiagonalSwipeSelectsAllTilesOverlappingBoundingBox() {
        var selected: Set<String> = []
        var swipe = SwipeSelection(startID: "a", start: CGPoint(x: 5, y: 5), selection: &selected)
        swipe.extend(to: CGPoint(x: 17, y: 17), frames: frames, selection: &selected)
        XCTAssertEqual(selected, ["a", "b", "d"])
    }
    func testReverseDiagonalPreservesExistingSelectionOutsideRectangle() {
        var selected: Set<String> = ["c", "unrelated"]
        var swipe = SwipeSelection(startID: "d", start: CGPoint(x: 17, y: 17), selection: &selected)
        swipe.extend(to: CGPoint(x: 5, y: 5), frames: frames, selection: &selected)
        XCTAssertEqual(selected, ["a", "b", "c", "d", "unrelated"])
        swipe.extend(to: CGPoint(x: 17, y: 17), frames: frames, selection: &selected)
        XCTAssertEqual(selected, ["c", "d", "unrelated"])
    }
}

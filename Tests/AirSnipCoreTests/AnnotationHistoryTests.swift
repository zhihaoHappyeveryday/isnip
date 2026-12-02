import XCTest
@testable import AirSnipCore

final class AnnotationHistoryTests: XCTestCase {
    func testEmptyDocumentInitializerCanStillBePassedAsAFactory() {
        let makeDocument: () -> AnnotationDocument = AnnotationDocument.init
        XCTAssertTrue(makeDocument().isEmpty)
    }

    func testSnapshotPreservesBothBranchesAndOnlyRealEditsClearRedo() throws {
        let document = AnnotationDocument()
        let box = makeBox(1)
        let line = AnnotationObject(style: box.style, kind: .line(from: ASPoint(10, 12), to: ASPoint(30, 15)))
        let shifted = AnnotationObject(id: box.id, style: box.style,
                                       kind: .rect(a: ASPoint(8, 5), b: ASPoint(13, 12), cornerRadius: 2, filled: false))
        let restyled = AnnotationObject(id: line.id, style: .init(color: .init(r: 9, g: 8, b: 7)), kind: line.kind)
        document.add(box)
        document.add(line)
        document.updateObject(id: box.id, recordUndo: true) { $0.translate(dx: 7, dy: 0) }
        document.updateObject(id: line.id, recordUndo: true) { $0.style = restyled.style }
        XCTAssertTrue(document.deleteSelected())
        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.snapshot, .init(objects: [shifted, restyled], undoStack: [[], [box], [box, line], [shifted, line]],
                                                redoStack: [[shifted]]))

        let reopened = AnnotationDocument(snapshot: document.snapshot)
        XCTAssertNil(reopened.selectedID)
        reopened.updateObject(id: line.id, recordUndo: true) { $0.style = restyled.style }
        XCTAssertEqual(reopened.snapshot, document.snapshot)
        XCTAssertTrue(reopened.redo())
        XCTAssertEqual(reopened.objects, [shifted])
        XCTAssertTrue(reopened.undo())
        XCTAssertEqual(reopened.objects, [shifted, restyled])
        XCTAssertTrue(reopened.undo())
        XCTAssertEqual(reopened.objects, [shifted, line])
        reopened.updateObject(id: line.id, recordUndo: true) { $0.translate(dx: 1, dy: 0) }
        XCTAssertFalse(reopened.canRedo)
        XCTAssertTrue(reopened.undo())
        XCTAssertEqual(reopened.objects, [shifted, line])
        XCTAssertEqual(document.objects, [shifted, restyled])
    }

    func testHundredStepLimitKeepsTheEmptyFloorAcrossReopens() {
        for total in [100, 101, 105] {
            let document = AnnotationDocument()
            let boxes = (0..<total).map { makeBox(Double($0)) }
            for box in boxes { document.add(box) }
            let reopened = AnnotationDocument(snapshot: document.snapshot)
            let expectedCounts = total == 105 ? Array((5...104).reversed()) + [0] : Array((0..<total).reversed())
            var undoneCounts: [Int] = []
            while reopened.undo() { undoneCounts.append(reopened.objects.count) }
            XCTAssertEqual(undoneCounts, expectedCounts)
            XCTAssertFalse(reopened.undo())
            var redoneCounts: [Int] = []
            while reopened.redo() { redoneCounts.append(reopened.objects.count) }
            XCTAssertEqual(redoneCounts, Array(expectedCounts.dropLast().reversed()) + [total])
            XCTAssertEqual(reopened.objects, boxes)
            while reopened.undo() {}
            XCTAssertTrue(reopened.isEmpty)
            reopened.add(makeBox(200))
            XCTAssertFalse(reopened.canRedo)
            XCTAssertTrue(reopened.undo())
            XCTAssertTrue(reopened.isEmpty)
            XCTAssertFalse(reopened.undo())
        }
    }

    func testIntermediateEmptyStepRemainsUntilItWouldDuplicateTheFloor() {
        let document = AnnotationDocument()
        document.add(makeBox(100))
        XCTAssertTrue(document.deleteSelected())
        for x in 0..<100 { document.add(makeBox(Double(x))) }
        XCTAssertEqual(document.snapshot.undoStack.filter(\.isEmpty).count, 1)
        XCTAssertEqual(document.snapshot.undoStack.first, [])

        let fresh = AnnotationDocument()
        fresh.add(makeBox(1))
        XCTAssertTrue(fresh.deleteSelected())
        fresh.add(makeBox(2))
        XCTAssertTrue(fresh.undo())
        XCTAssertTrue(fresh.isEmpty)
        XCTAssertTrue(fresh.undo())
        XCTAssertEqual(fresh.objects.count, 1)
        XCTAssertTrue(fresh.undo())
        XCTAssertTrue(fresh.isEmpty)

        let imported = AnnotationDocument(snapshot: .init(objects: [makeBox(-1)]))
        for x in 0..<105 { imported.add(makeBox(Double(x))) }
        XCTAssertEqual(imported.snapshot.undoStack.count, 100)
        while imported.undo() {}
        XCTAssertEqual(imported.objects.count, 6)
    }

    func testDragAndNudgeThatReturnToTheirStartDoNotEraseRedoOrAddAnUndoStop() {
        let document = AnnotationDocument()
        let box = makeBox(1)
        document.add(box)
        document.add(makeBox(20))
        XCTAssertTrue(document.undo())
        document.selectedID = box.id
        let entry = document.snapshot

        document.recordSnapshotForMutation()
        document.updateObject(id: box.id, recordUndo: false) { $0.translate(dx: 9, dy: 0) }
        document.updateObject(id: box.id, recordUndo: false) { $0.translate(dx: -9, dy: 0) }
        XCTAssertEqual(document.snapshot, entry)

        document.nudgeSelected(dx: 1, dy: 0, at: 1)
        document.nudgeSelected(dx: -1, dy: 0, at: 1.1)
        XCTAssertEqual(document.snapshot, entry)
        XCTAssertTrue(document.redo())
        XCTAssertEqual(document.objects.count, 2)
        XCTAssertTrue(document.undo())
        XCTAssertTrue(document.undo())
        XCTAssertTrue(document.isEmpty)
    }

    func testNoOpCommandsDoNotDropTheUndoBaselineOfAnActiveDrag() {
        let document = AnnotationDocument()
        let box = makeBox(1)
        document.add(box)
        document.recordSnapshotForMutation()
        XCTAssertFalse(document.redo())
        document.updateObject(id: box.id, recordUndo: true) { $0.style = box.style }
        document.updateObject(id: box.id, recordUndo: false) { $0.translate(dx: 10, dy: 0) }
        document.endGesture()

        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.objects, [box])
        XCTAssertTrue(document.redo())
        XCTAssertEqual(document.objects.first?.boundingBox.minX, 11)

        let imported = AnnotationDocument(snapshot: .init(objects: [box]))
        imported.recordSnapshotForMutation()
        XCTAssertFalse(imported.undo())
        imported.updateObject(id: box.id, recordUndo: false) { $0.translate(dx: 10, dy: 0) }
        imported.endGesture()
        XCTAssertTrue(imported.undo())
        XCTAssertEqual(imported.objects, [box])
    }

    private func makeBox(_ x: Double) -> AnnotationObject {
        AnnotationObject(style: .init(color: .init(r: 120, g: 0, b: 24)),
                         kind: .rect(a: ASPoint(x, 5), b: ASPoint(x + 5, 12), cornerRadius: 2, filled: false))
    }
}

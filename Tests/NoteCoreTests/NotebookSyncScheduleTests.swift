import XCTest
@testable import NoteCore

final class NotebookSyncScheduleTests: XCTestCase {
    func testNoTypingUsesShortCoalescingDelay() {
        var schedule = NotebookSyncSchedule()
        schedule.request(at: .zero)
        XCTAssertEqual(schedule.delay(at: .zero), .milliseconds(750))
    }

    func testTypingResetsIdleDelay() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)
        schedule.request(at: .zero)
        schedule.noteEdited(at: .milliseconds(500))

        XCTAssertEqual(schedule.delay(at: .milliseconds(500)), .seconds(5))
    }

    func testRepeatedRequestsDoNotExtendMaximumDelay() {
        var schedule = NotebookSyncSchedule()
        schedule.request(at: .zero)
        schedule.request(at: .seconds(50))
        schedule.request(at: .seconds(59))
        schedule.noteEdited(at: .seconds(59))

        XCTAssertEqual(schedule.delay(at: .seconds(59)), .seconds(1))
    }

    func testEditingAloneDoesNotCreatePendingWork() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .seconds(4))

        XCTAssertFalse(schedule.hasPending)
        XCTAssertNil(schedule.delay(at: .seconds(4)))
        XCTAssertFalse(schedule.takePending())
    }

    func testRequestAfterLongIdleWaitsForCoalescing() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)
        schedule.request(at: .seconds(30))

        XCTAssertEqual(schedule.delay(at: .seconds(30)), .milliseconds(750))
        let coalescedTime = Duration.seconds(30) + .milliseconds(750)
        XCTAssertEqual(schedule.delay(at: coalescedTime), .zero)
    }

    func testTakingPendingWorkKeepsLastEditForNextPass() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)
        schedule.request(at: .zero)

        XCTAssertTrue(schedule.takePending())
        XCTAssertFalse(schedule.hasPending)

        schedule.request(at: .seconds(4))
        XCTAssertEqual(schedule.delay(at: .seconds(4)), .seconds(1))
    }

    func testFinishingEditingSkipsIdleDelay() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)
        schedule.request(at: .zero)

        XCTAssertTrue(schedule.finishEditing(at: .seconds(1)))
        // The existing request keeps its earlier deadline.
        XCTAssertEqual(schedule.delay(at: .seconds(1)), .zero)
    }

    func testFinishingEditingRequestsUnsavedEdits() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)

        XCTAssertTrue(schedule.finishEditing(at: .seconds(1)))
        XCTAssertTrue(schedule.hasPending)
        XCTAssertEqual(schedule.delay(at: .seconds(1)), .milliseconds(750))
    }

    func testFinishingEditingWithoutChangesDoesNothing() {
        var schedule = NotebookSyncSchedule()
        XCTAssertFalse(schedule.finishEditing(at: .zero))

        schedule.noteEdited(at: .zero)
        schedule.request(at: .zero)
        XCTAssertTrue(schedule.takePending())
        XCTAssertFalse(schedule.finishEditing(at: .seconds(10)))
        XCTAssertFalse(schedule.hasPending)
    }

    func testTypingAfterFinishingEditingKeepsShortDelay() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)
        schedule.finishEditing(at: .seconds(1))
        schedule.noteEdited(at: .seconds(1))
        schedule.request(at: .seconds(1))

        XCTAssertEqual(schedule.delay(at: .seconds(1)), .milliseconds(750))
    }

    func testNextPassWaitsForIdleAgain() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)
        schedule.finishEditing(at: .zero)
        XCTAssertTrue(schedule.takePending())

        schedule.noteEdited(at: .seconds(2))
        schedule.request(at: .seconds(2))
        XCTAssertEqual(schedule.delay(at: .seconds(2)), .seconds(5))
    }

    func testFinishingEditingIgnoresRequestsWithoutEdits() {
        var schedule = NotebookSyncSchedule()
        schedule.request(at: .zero)

        XCTAssertFalse(schedule.finishEditing(at: .milliseconds(500)))
        XCTAssertEqual(schedule.delay(at: .milliseconds(500)), .milliseconds(250))
    }

    func testRepeatedFinishingDoesNotPostponeThePass() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)
        schedule.finishEditing(at: .zero)

        XCTAssertFalse(schedule.finishEditing(at: .milliseconds(500)))
        XCTAssertEqual(schedule.delay(at: .milliseconds(500)), .milliseconds(250))
    }

    func testEditsDuringTheFlushKeepIdleDelay() {
        var schedule = NotebookSyncSchedule()
        schedule.noteEdited(at: .zero)
        schedule.request(at: .zero)
        schedule.noteEdited(at: .seconds(2))

        XCTAssertFalse(schedule.finishEditing(at: .seconds(3), editedBefore: .seconds(1)))
        XCTAssertEqual(schedule.delay(at: .seconds(3)), .seconds(4))
    }
}

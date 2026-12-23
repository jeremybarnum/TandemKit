import LoopKit
@testable import TandemKit
import XCTest

final class DeviceHandoffTests: XCTestCase {
    private static let pumpSerial: UInt32 = 654_321
    private static let day: UInt32 = 6_926 * 86400

    private var bluetooth: StubPumpBluetooth!
    private var manager: TandemPumpManager!

    override func setUp() {
        super.setUp()
        bluetooth = StubPumpBluetooth()
        var state = TandemPumpManagerState(rawValue: [:])
        state.pumpState.pumpSerial = Self.pumpSerial
        state.pumpState.derivedSecret = Data(repeating: 0x5A, count: 32)
        state.pumpState.peripheralUuid = "11111111-1111-1111-1111-111111111111"
        state.handoff.throughSequenceNum = 0
        manager = TandemPumpManager(state: state, bluetooth: bluetooth)
    }

    override func tearDown() {
        manager = nil
        bluetooth = nil
        super.tearDown()
    }

    private func appTemp(_ seq: UInt32, id: Int) -> HistoryLog {
        SetTempRateResponseHistoryLog(pumpTimeSec: Self.day + 3600 + seq, sequenceNum: seq, status: 0, unknown11: 0, tempRateId: id)
    }

    private func tempEnded(_ seq: UInt32, id: Int, minutesLeft: UInt32) -> HistoryLog {
        TempRateCompletedHistoryLog(pumpTimeSec: Self.day + 3600 + seq, sequenceNum: seq, stopReason: minutesLeft > 0 ? 8 : 3,
                                    tempRateId: id, timeLeft: minutesLeft * 60000)
    }

    private func suspended(_ seq: UInt32) -> HistoryLog {
        PumpingSuspendedHistoryLog(pumpTimeSec: Self.day + 3600 + seq, sequenceNum: seq, preSuspendState: 106, insulinAmount: 100,
                                   reasonId: 0, rpaTimeout: 15)
    }

    func testAnAppTempThePumpGaveThisControllerIsItsOwn() {
        manager.state.handoff.ownDeliveryIds[TandemHandoffState.tempRate(4)] = Date()
        manager.storeHistoryLogs([appTemp(1, id: 4)])

        XCTAssertNil(manager.otherControllerDetectedAt)
        XCTAssertTrue(manager.mayReachPump)
    }

    func testAnAppTempNeitherControllerWasGivenStopsThisOneUntilItTakesControl() {
        manager.storeHistoryLogs([appTemp(1, id: 5)])

        XCTAssertNotNil(manager.otherControllerDetectedAt)
        XCTAssertFalse(manager.mayReachPump)

        manager.takeControl()
        XCTAssertNil(manager.otherControllerDetectedAt)
    }

    func testABorrowerHoldsTheLinkThroughItsBolusUntilAMinutePastItsEnd() {
        XCTAssertFalse(manager.holdsLinkForBolus)
        manager.state.bolusDose = UnfinalizedDose(units: 1.0, duration: 60, activationType: .manualNoRecommendation, insulinType: nil,
                                                  bolusId: 9, now: Date())
        XCTAssertTrue(manager.holdsLinkForBolus)
        manager.state.bolusDose = UnfinalizedDose(units: 1.0, duration: 60, activationType: .manualNoRecommendation, insulinType: nil,
                                                  bolusId: 9, now: Date().addingTimeInterval(-600))
        XCTAssertFalse(manager.holdsLinkForBolus)
    }

    func testABorrowerKeepsTheLinkThroughAHistoryPassAndLetsItGoOnceThePassHasEnded() {
        manager.state.handoff.linkPerCommand = true
        var keptDuringPass: String?
        bluetooth.stub(HistoryLogStatusRequest.self) { _ in
            keptDuringPass = self.manager.linkKeptUntil
            return HistoryLogStatusResponse(numEntries: 0, firstSequenceNum: 0, lastSequenceNum: 0)
        }
        let ended = expectation(description: "the pass ends")
        manager.historyBackfillCoordinator.runTick { _ in ended.fulfill() }
        wait(for: [ended], timeout: 30)
        let letGo = expectation(for: NSPredicate { _, _ in self.bluetooth.letGoCount == 1 }, evaluatedWith: nil)
        wait(for: [letGo], timeout: 5)

        XCTAssertEqual(keptDuringPass, "the history pass under way has ended")
        XCTAssertNil(manager.linkKeptUntil)
    }

    func testOnlyAnAppTempAfterTheTakeIsAnotherControllersUse() {
        manager.takeControl()
        manager.storeHistoryLogs([appTemp(1, id: 5)])
        manager.noteHistoryStatus(newest: 2, readAt: Date())
        manager.storeHistoryLogs([appTemp(2, id: 6)])
        XCTAssertNil(manager.otherControllerDetectedAt)

        manager.storeHistoryLogs([appTemp(3, id: 7)])
        XCTAssertNotNil(manager.otherControllerDetectedAt)
    }

    func testATempStoppedEarlyByAnotherAppIsAnotherControllersUse() {
        manager.storeHistoryLogs([tempEnded(1, id: 5, minutesLeft: 20)])

        XCTAssertNotNil(manager.otherControllerDetectedAt)
    }

    func testItsOwnStopATempThatRanOutOrOneASuspendEndedIsNot() {
        manager.noteDelivery(StopTempRateResponse(status: 0, tempRateId: 5))
        manager.storeHistoryLogs([tempEnded(1, id: 5, minutesLeft: 20), tempEnded(2, id: 6, minutesLeft: 0),
                                  tempEnded(3, id: 7, minutesLeft: 20), suspended(4)])

        XCTAssertNil(manager.otherControllerDetectedAt)
    }

    func testTheExportCarriesTheKeyButNotThisControllersRelationship() {
        manager.state.handoff.controlReleased = true
        manager.state.handoff.ownDeliveryIds[TandemHandoffState.bolus(7)] = Date()

        let exported = TandemPumpManagerState(rawValue: manager.exportConfiguration().state)
        XCTAssertFalse(exported.handoff.controlReleased)
        XCTAssertNotNil(exported.handoff.ownDeliveryIds[TandemHandoffState.bolus(7)])
        XCTAssertEqual(exported.pumpState.derivedSecret, manager.state.pumpState.derivedSecret)

        let reported = (manager.exportStateReport().state["pump"] as? [String: Any]).map(TandemPumpManagerState.init(rawValue:))
        XCTAssertNotNil(reported)
        XCTAssertNil(reported?.pumpState.derivedSecret)
    }

    func testAnAdopterWithoutAHandleOfItsOwnKeepsTheExportersAndSearches() {
        let configuration = manager.exportConfiguration()

        let adopted = TandemPumpManagerState.adopted(configuration, localState: nil)
        XCTAssertEqual(adopted?.pumpState.peripheralUuid, "11111111-1111-1111-1111-111111111111")
        XCTAssertTrue(TandemPumpManager.takeControlNeedsSearch(adopting: configuration, localState: nil))

        let own: [String: Any] = ["pumpSerial": NSNumber(value: Self.pumpSerial), "peripheralUuid": "22222222-2222-2222-2222-222222222222"]
        XCTAssertEqual(TandemPumpManagerState.adopted(configuration, localState: own)?.pumpState.peripheralUuid,
                       "22222222-2222-2222-2222-222222222222")
        XCTAssertFalse(TandemPumpManager.takeControlNeedsSearch(adopting: configuration, localState: own))
    }

    func testAnAdopterWithoutAHandleOfItsOwnFindsThePumpByItsNameAndKeepsItsOwnHandle() {
        manager.state.noteHandshake(handle: "11111111-1111-1111-1111-111111111111", advertisedName: "Tandem Mobi 123")
        var adopted = TandemPumpManagerState.adopted(manager.exportConfiguration(), localState: nil)!

        XCTAssertTrue(adopted.isPump(handle: "33333333-3333-3333-3333-333333333333", advertisedName: "Tandem Mobi 123"))
        XCTAssertFalse(adopted.isPump(handle: "33333333-3333-3333-3333-333333333333", advertisedName: "Tandem Mobi 456"))
        XCTAssertFalse(adopted.isPump(handle: "33333333-3333-3333-3333-333333333333", advertisedName: nil))

        adopted.noteHandshake(handle: "33333333-3333-3333-3333-333333333333", advertisedName: nil)
        XCTAssertEqual(adopted.pumpState.peripheralUuid, "33333333-3333-3333-3333-333333333333")
        XCTAssertEqual(adopted.handoff.pumpName, "Tandem Mobi 123")
        XCTAssertFalse(adopted.isPump(handle: "44444444-4444-4444-4444-444444444444", advertisedName: "Tandem Mobi 123"),
                       "with a handle of its own, a controller does not go by the name")
    }

    func testABorrowedHandleIsNotKeptAsThisControllersOwn() {
        manager.state.noteHandshake(handle: "11111111-1111-1111-1111-111111111111", advertisedName: "Tandem Mobi 123")
        let configuration = manager.exportConfiguration()
        let borrower = TandemPumpManager(
            state: TandemPumpManagerState.adopted(configuration, localState: nil)!,
            bluetooth: StubPumpBluetooth()
        )

        XCTAssertNil(borrower.localState, "the exporter's handle is not this controller's to keep")
        XCTAssertTrue(TandemPumpManager.takeControlNeedsSearch(adopting: configuration, localState: borrower.localState),
                      "until it has met the pump, the next adopt searches by name again")

        borrower.state.noteHandshake(handle: "33333333-3333-3333-3333-333333333333", advertisedName: nil)
        XCTAssertEqual(borrower.localState?["peripheralUuid"] as? String, "33333333-3333-3333-3333-333333333333")
        XCTAssertFalse(TandemPumpManager.takeControlNeedsSearch(adopting: configuration, localState: borrower.localState))
    }

    func testAnAdopterThatHasMetThePumpGoesByItsOwnHandleOnly() {
        manager.state.noteHandshake(handle: "11111111-1111-1111-1111-111111111111", advertisedName: "Tandem Mobi 123")
        let own: [String: Any] = ["pumpSerial": NSNumber(value: Self.pumpSerial), "peripheralUuid": "22222222-2222-2222-2222-222222222222"]
        let adopted = TandemPumpManagerState.adopted(manager.exportConfiguration(), localState: own)!

        XCTAssertTrue(adopted.isPump(handle: "22222222-2222-2222-2222-222222222222", advertisedName: nil))
        XCTAssertFalse(adopted.isPump(handle: "33333333-3333-3333-3333-333333333333", advertisedName: "Tandem Mobi 123"))
    }

    func testAnAdopterOfAnotherPumpDoesNotUseTheHandleItHasForThisOne() {
        manager.state.noteHandshake(handle: "11111111-1111-1111-1111-111111111111", advertisedName: "Tandem Mobi 123")
        let otherPump: [String: Any] = ["pumpSerial": NSNumber(value: Self.pumpSerial + 1),
                                        "peripheralUuid": "22222222-2222-2222-2222-222222222222"]
        let adopted = TandemPumpManagerState.adopted(manager.exportConfiguration(), localState: otherPump)!

        XCTAssertTrue(adopted.handoff.handleFromExporter)
        XCTAssertTrue(adopted.isPump(handle: "33333333-3333-3333-3333-333333333333", advertisedName: "Tandem Mobi 123"))
    }

    func testTheNameTravelsButTheSearchDoesNot() {
        manager.state.noteHandshake(handle: "11111111-1111-1111-1111-111111111111", advertisedName: "Tandem Mobi 123")
        manager.state.handoff.handleFromExporter = true

        let exported = TandemPumpManagerState(rawValue: manager.exportConfiguration().state)
        XCTAssertEqual(exported.handoff.pumpName, "Tandem Mobi 123")
        XCTAssertFalse(exported.handoff.handleFromExporter)
        let restored = TandemPumpManagerState(rawValue: manager.state.rawValue)
        XCTAssertTrue(restored.handoff.handleFromExporter, "a controller's own state keeps it across a relaunch")
    }

    func testTakingBackTheBorrowersReportKeepsThisControllersKeyAndHandle() async {
        let borrower = TandemPumpManager(
            state: TandemPumpManagerState.adopted(manager.exportConfiguration(), localState: nil)!,
            bluetooth: StubPumpBluetooth()
        )
        borrower.state.pumpState.peripheralUuid = "22222222-2222-2222-2222-222222222222"
        borrower.noteHistoryStatus(newest: 0, readAt: Date())
        borrower.storeHistoryLogs([appTemp(1, id: 9)])
        XCTAssertNotNil(borrower.otherControllerDetectedAt, "the borrower was not given temp 9 either")
        borrower.state.handoff.otherControllerDetectedAt = nil
        borrower.state.handoff.ownDeliveryIds[TandemHandoffState.tempRate(9)] = Date()

        manager.releaseControl()
        await manager.syncDeviceState(from: borrower.exportStateReport())

        XCTAssertTrue(manager.isControlReleased)
        XCTAssertEqual(manager.state.handoff.throughSequenceNum, 1)
        XCTAssertNotNil(manager.state.handoff.ownDeliveryIds[TandemHandoffState.tempRate(9)])
        XCTAssertNotNil(manager.state.pumpState.derivedSecret)
        XCTAssertEqual(manager.state.pumpState.peripheralUuid, "11111111-1111-1111-1111-111111111111")
    }
}

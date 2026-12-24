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
        state.handoff.countedAt = Date(timeIntervalSince1970: 0)
        state.handoff.countedMilliunits = 0
        manager = TandemPumpManager(state: state, bluetooth: bluetooth)
    }

    override func tearDown() {
        manager = nil
        bluetooth = nil
        super.tearDown()
    }

    private func dailyBasal(_ seq: UInt32, _ units: Float) -> HistoryLog {
        DailyBasalHistoryLog(pumpTimeSec: Self.day + 3600 + seq, sequenceNum: seq, dailyTotalBasal: units, lastBasalRate: 0.85,
                             iob: 0, finalEventForDay: false, batteryChargeRaw: 80, lipoMv: 4000)
    }

    /// A 5-minute basal cycle that delivers `units`
    private func cycle(_ seq: UInt32, _ units: Double, at pumpTimeSec: UInt32? = nil) -> HistoryLog {
        let rate = Int((units * 12000).rounded())
        return BasalDeliveryHistoryLog(pumpTimeSec: pumpTimeSec ?? Self.day + 3600 + seq, sequenceNum: seq, commandedRateSource: 1,
                                       commandedRate: rate, profileBasalRate: rate, algorithmRate: 0xFFFF, tempRate: 0xFFFF)
    }

    private func bolus(_ seq: UInt32, id: Int, _ units: Float) -> HistoryLog {
        BolusCompletedHistoryLog(pumpTimeSec: Self.day + 3600 + seq, sequenceNum: seq, completionStatusId: 3, bolusId: id,
                                 iob: 0, insulinDelivered: units, insulinRequested: units)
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

    /// The total as a history pass that read the pump's log to its end dates it.
    private func countedUnits() -> Double? {
        let through = manager.state.handoff.throughSequenceNum ?? 0
        manager.noteHistoryPass(pass(startedAt: Date(), pumpEnd: through, readTo: through))
        return manager.deliveredUnits?.units
    }

    func testHistoryStreamedNewestFirstIsCountedInFull() {
        manager.storeHistoryLogs([cycle(3, 0.1)])
        manager.storeHistoryLogs([bolus(2, id: 7, 0.5)])
        manager.storeHistoryLogs([cycle(1, 0.1)])

        XCTAssertEqual(countedUnits() ?? 0, 0.7, accuracy: 0.0001)
        XCTAssertEqual(manager.state.handoff.throughSequenceNum, 3)
    }

    private func pass(startedAt: Date, pumpEnd: UInt32, readTo: UInt32) -> HistoryBackfillCoordinator.TickOutcome {
        HistoryBackfillCoordinator.TickOutcome(
            bookkeeping: HistoryBackfillState(firstSeenPumpSerial: Self.pumpSerial, now: startedAt), rangesRead: [],
            sessionCovered: 1 ... readTo, isDeepBackfillComplete: true, emitFloor: .distantPast, startedAt: startedAt,
            pumpSequenceRange: 1 ... pumpEnd
        )
    }

    func testTheTotalIsDatedByTheLastPassThatReadThePumpsLogToItsEnd() {
        manager.storeHistoryLogs([cycle(1, 0.1), cycle(2, 0.1)])
        let read = Date(timeIntervalSince1970: 1_000)

        manager.noteHistoryPass(pass(startedAt: read, pumpEnd: 3, readTo: 3))
        XCTAssertEqual(manager.deliveredUnits?.at, Date(timeIntervalSince1970: 0), "record 3 is not counted yet")

        manager.noteHistoryPass(pass(startedAt: read, pumpEnd: 2, readTo: 2))
        XCTAssertEqual(manager.deliveredUnits?.at, read)
    }

    func testARecordReadDuringAPassIsNotInTheTotalUntilThePassDatesIt() {
        manager.storeHistoryLogs([cycle(1, 0.1)])
        let first = Date(timeIntervalSince1970: 1_000)
        manager.noteHistoryPass(pass(startedAt: first, pumpEnd: 1, readTo: 1))

        manager.storeHistoryLogs([bolus(2, id: 7, 0.5)])
        XCTAssertEqual(manager.deliveredUnits?.units ?? 0, 0.1, accuracy: 0.0001)
        XCTAssertEqual(manager.deliveredUnits?.at, first)

        let second = Date(timeIntervalSince1970: 2_000)
        manager.noteHistoryPass(pass(startedAt: second, pumpEnd: 2, readTo: 2))
        XCTAssertEqual(manager.deliveredUnits?.units ?? 0, 0.6, accuracy: 0.0001)
        XCTAssertEqual(manager.deliveredUnits?.at, second)
    }

    func testTheTotalIsUnknownUntilABasalCycleIsRead() {
        manager.storeHistoryLogs([bolus(1, id: 7, 0.5)])

        XCTAssertNil(countedUnits())
    }

    /// A Mobi writes DailyBasal about every other cycle, and at each bolus's end
    func testTheTotalFollowsEachCycleWhateverTheDailyRecordSays() {
        var totals: [Double] = []
        for records in [[cycle(1, 0.25), dailyBasal(2, 0.25)], [cycle(3, 0.25)],
                        [cycle(4, 0.25), dailyBasal(5, 0.75)], [cycle(6, 0.25)]]
        {
            manager.storeHistoryLogs(records)
            totals.append(countedUnits() ?? 0)
        }

        for (total, expected) in zip(totals, [0.25, 0.5, 0.75, 1.0]) {
            XCTAssertEqual(total, expected, accuracy: 0.0001)
        }
    }

    private func units(readAt pumpTimeSec: UInt32, through: UInt32) -> Double? {
        let read = Date(timeIntervalSince1970: TimeInterval(pumpTimeSec))
        var outcome = pass(startedAt: read, pumpEnd: through, readTo: through)
        // The clock is read a little before the pass is dated
        outcome.clock = .anchor(PumpClockAnchor(sequenceNum: through, pumpTimeSec: pumpTimeSec - 2, phoneDate: read.addingTimeInterval(-2)))
        manager.noteHistoryPass(outcome)
        return manager.deliveredUnits?.units
    }

    func testTheCycleUnderWayCountsAsFarAsItHasRun() {
        let began = Self.day + 3600
        manager.storeHistoryLogs([cycle(1, 0.3, at: began - 300), cycle(2, 0.3, at: began)])

        XCTAssertEqual(units(readAt: began + 100, through: 2) ?? 0, 0.4, accuracy: 0.0011)
        XCTAssertEqual(units(readAt: began + 200, through: 2) ?? 0, 0.5, accuracy: 0.0011)
        XCTAssertEqual(units(readAt: began + 320, through: 2) ?? 0, 0.6, accuracy: 0.0011, "a late cycle leaves a gap, not more insulin")
    }

    func testACycleThatBeganAfterTheReadIsNotCountedYet() {
        let began = Self.day + 3600
        manager.storeHistoryLogs([cycle(1, 0.3, at: began - 300), cycle(2, 0.3, at: began)])

        XCTAssertEqual(units(readAt: began - 1, through: 2) ?? 0, 0.3, accuracy: 0.0011)
    }

    /// Read at uneven moments, the total still grows by the rate times the time between the reads
    func testTheTotalGrowsWithTheTimeBetweenReadsAtAHighBasalRate() {
        let start = Self.day + 3600
        var last: (at: UInt32, units: Double)?
        var seq: UInt32 = 0
        for (index, late) in [UInt32(20), 280, 10, 290, 150].enumerated() {
            let began = start + UInt32(index) * 300
            seq += 1
            manager.storeHistoryLogs([cycle(seq, 0.25, at: began)])
            guard let units = units(readAt: began + late, through: seq) else { return XCTFail("no total") }
            if let last {
                XCTAssertEqual(units - last.units, 3.0 * Double(began + late - last.at) / 3600, accuracy: 0.003)
            }
            last = (began + late, units)
        }
    }

    func testATotalKeptBeforeCyclesWereCountedGoesOnFromWhereItStood() {
        var raw = TandemHandoffState().rawValue
        raw["bolusMilliunits"] = nil
        raw["closedMilliunits"] = 4000
        raw["basalTodayMilliunits"] = 500
        raw["throughSequenceNum"] = NSNumber(value: 9)
        manager.state.handoff = TandemHandoffState(rawValue: raw)!
        manager.storeHistoryLogs([cycle(10, 0.25)])

        XCTAssertEqual(countedUnits() ?? 0, 4.75, accuracy: 0.0001)
    }

    /// The host rounds each temp down to whole `deliveryPulseUnits` and takes 0.2 U it can't explain for insulin
    /// nobody recorded: eight hours of 5-minute temps must stay inside that, even if every one loses a whole unit
    func testRoundingEachTempStaysInsideWhatTheHostAllows() {
        XCTAssertLessThan(8 * 12 * manager.deliveryPulseUnits, 0.1)
    }

    func testTheTotalSurvivesBeingSaved() {
        manager.storeHistoryLogs([cycle(1, 0.25), bolus(2, id: 7, 0.5)])

        XCTAssertEqual(TandemHandoffState(rawValue: manager.state.handoff.rawValue), manager.state.handoff)
    }

    /// Tandem's apps call the disconnect message Unpair: the pairing must outlast a release
    func testReleasingControlDropsTheLinkWithoutTellingThePump() {
        manager.releaseControl()

        XCTAssertEqual(bluetooth.dropLinkCount, 1)
        XCTAssertEqual(bluetooth.disconnectCount, 0)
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

    private func passThrough(_ seq: UInt32, at date: Date) -> HistoryBackfillCoordinator.TickOutcome {
        HistoryBackfillCoordinator.TickOutcome(
            bookkeeping: HistoryBackfillState(pumpSerial: Self.pumpSerial, watermark: seq),
            rangesRead: [1 ... seq],
            sessionCovered: 1 ... seq,
            isDeepBackfillComplete: true,
            emitFloor: .distantPast,
            startedAt: date,
            pumpSequenceRange: 1 ... seq
        )
    }

    /// The batches the host had been given when a sync waiting on this pass completed, beyond those before it.
    private func batchesWhenTheSyncCompletes() -> Int {
        manager.state.featureFlags[.historyBackfill] = true
        let delegate = MockPumpManagerDelegate()
        manager.pumpManagerDelegate = delegate
        manager.waitForDelegateCalls()
        let before = delegate.pumpEventBatches.count
        manager.storeHistoryLogs([cycle(1, 2.0)])
        let outcome = passThrough(1, at: Date())
        manager.noteHistoryPass(outcome)
        let completed = expectation(description: "the sync completes")
        var batches = 0
        manager.afterHistoryIsReported {
            batches = delegate.pumpEventBatches.count - before
            completed.fulfill()
        }
        manager.reportHistoryDoses(after: outcome, now: outcome.startedAt)
        wait(for: [completed], timeout: 5)
        return batches
    }

    func testAfterATakeAPassThatDatesTheTotalReachesTheHostBeforeTheSyncCompletes() {
        manager.state.handoff.controlTakenAt = Date()

        XCTAssertEqual(batchesWhenTheSyncCompletes(), 1)
    }

    func testATotalDatedByAPassWhoseReportCannotConnectStillReachesTheHost() {
        manager.state.handoff.controlTakenAt = Date()
        manager.state.featureFlags[.historyBackfill] = true
        let delegate = MockPumpManagerDelegate()
        manager.pumpManagerDelegate = delegate
        manager.waitForDelegateCalls()
        let before = delegate.pumpEventBatches.count
        manager.storeHistoryLogs([cycle(1, 2.0)])
        let outcome = passThrough(1, at: Date())
        manager.noteHistoryPass(outcome)
        bluetooth.connectError = PumpCommError.pumpNotConnected

        manager.reportHistoryDoses(after: outcome, now: outcome.startedAt)
        manager.waitForDelegateCalls()

        XCTAssertEqual(delegate.pumpEventBatches.count, before + 1)
    }

    func testAPumpNeverHandedOffSendsNoBatchForItsTotal() {
        XCTAssertEqual(batchesWhenTheSyncCompletes(), 0)
    }

    func testNoTotalIsDatedWhileThisControllersBolusIsUnfinalized() {
        manager.storeHistoryLogs([cycle(1, 2.0)])
        manager.state.bolusDose = UnfinalizedDose(units: 1.0, duration: 60, activationType: .manualNoRecommendation, insulinType: nil,
                                                  bolusId: 9, now: Date())
        manager.noteHistoryPass(passThrough(1, at: Date()))
        XCTAssertEqual(manager.deliveredUnits?.at, Date(timeIntervalSince1970: 0))

        manager.state.bolusDose = nil
        let after = Date()
        manager.noteHistoryPass(passThrough(1, at: after))
        XCTAssertEqual(manager.deliveredUnits?.at, after)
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

    private func bolusStatus(_ status: CurrentBolusStatusResponse.CurrentBolusStatus, _ units: Double, startedAt: Date) -> CurrentBolusStatusResponse {
        CurrentBolusStatusResponse(statusId: status.rawValue, bolusId: 9, timestamp: UInt32(Dates.fromInstantToJan12008EpochSeconds(startedAt)),
                                   requestedVolume: UInt32(units * 1000), bolusSourceId: 8, bolusTypeBitmask: 1)
    }

    func testABolusThePumpReportsIsUnderWayWhoeverStartedIt() throws {
        XCTAssertNil(manager.bolusUnderWayEndsAt)
        let start = Date().addingTimeInterval(-10)
        manager.noteDelivery(bolusStatus(.delivering, 1.0, startedAt: start))
        let end = start.addingTimeInterval(manager.estimatedDuration(toBolus: 1.0))
        XCTAssertEqual(try XCTUnwrap(manager.bolusUnderWayEndsAt).timeIntervalSince(end), 0, accuracy: 1.5)

        manager.noteDelivery(bolusStatus(.alreadyDeliveredOrInvalid, 1.0, startedAt: start))
        XCTAssertNil(manager.bolusUnderWayEndsAt)
    }

    func testABolusThePumpIsStillGivingPastItsEstimatedEndIsUnderWay() {
        manager.noteDelivery(bolusStatus(.delivering, 1.0, startedAt: Date().addingTimeInterval(-600)))
        XCTAssertNotNil(manager.bolusUnderWayEndsAt)
    }

    func testABolusThePumpHasNotStartedYetIsUnderWay() {
        manager.noteDelivery(bolusStatus(.requesting, 1.0, startedAt: Date()))
        XCTAssertNotNil(manager.bolusUnderWayEndsAt)
    }

    func testATotalIsNotDatedBeforeTheBookedEndOfABolusItCounts() {
        let passStart = Date()
        let bookedEnd = passStart.addingTimeInterval(6)
        let dose = DoseEntry(type: .bolus, startDate: passStart.addingTimeInterval(-30), endDate: bookedEnd, value: 1.05,
                             unit: .units, deliveredUnits: 1.05)
        manager.emitPumpEvents([NewPumpEvent(date: dose.startDate, dose: dose, raw: Data([9]), title: "bolus", type: .bolus)],
                               replacePendingEvents: false)
        XCTAssertEqual(manager.state.handoff.bolusBookedThrough, bookedEnd)

        manager.state.handoff.throughSequenceNum = 1
        manager.noteHistoryPass(pass(startedAt: passStart, pumpEnd: 1, readTo: 1))
        XCTAssertEqual(manager.state.handoff.countedAt, bookedEnd)

        manager.noteHistoryPass(pass(startedAt: bookedEnd.addingTimeInterval(60), pumpEnd: 1, readTo: 1))
        XCTAssertEqual(manager.state.handoff.countedAt, bookedEnd.addingTimeInterval(60))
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

    // The pump's records of a request carry the time value it was signed with (pumpX2 #142, #145)

    private func requested(_ seq: UInt32, _ opCode: UInt8, signedWith: UInt32) -> HistoryLog {
        ControlRequestHistoryLog(pumpTimeSec: Self.day + 3600 + seq, sequenceNum: seq, requestTimestamp: signedWith, requestOpCode: Int(opCode))
    }

    private func appBolusGrant(_ seq: UInt32, id: Int) -> HistoryLog {
        BolusPermissionChangeHistoryLog(pumpTimeSec: Self.day + 3600 + seq, sequenceNum: seq, bolusId: id, unknownU8At12: 1,
                                        unknownU8At13: 0, changeReasonId: 0)
    }

    private func bolusRequested(_ seq: UInt32, signedWith: UInt32) -> HistoryLog {
        BolusPermissionRequestHistoryLog(pumpTimeSec: Self.day + 3600 + seq, sequenceNum: seq, requestTimestamp: signedWith)
    }

    func testCommandsWhoseAnswersWereLostAreItsOwn() {
        manager.noteUnanswered(StopTempRateRequest(), signedWith: 700)
        manager.noteUnanswered(SetTempRateRequest(minutes: 30, percent: 150), signedWith: 700)
        manager.noteUnanswered(BolusPermissionRequest(), signedWith: 705)
        // Newest first, one record at a time, as the pump streams a read
        for record in [bolusRequested(6, signedWith: 705), appBolusGrant(5, id: 9), appTemp(4, id: 8),
                       requested(3, SetTempRateRequest.props.opCode, signedWith: 700),
                       requested(2, StopTempRateRequest.props.opCode, signedWith: 700), tempEnded(1, id: 7, minutesLeft: 20)]
        {
            manager.storeHistoryLogs([record])
        }

        XCTAssertNil(manager.otherControllerDetectedAt)
        XCTAssertEqual(manager.state.handoff.throughSequenceNum, 6)
    }

    func testAnUnansweredCommandDoesNotExcuseAnotherAppsOfTheSameKind() {
        manager.noteUnanswered(SetTempRateRequest(minutes: 30, percent: 150), signedWith: 700)
        manager.storeHistoryLogs([requested(1, SetTempRateRequest.props.opCode, signedWith: 700), appTemp(2, id: 8)])
        XCTAssertNil(manager.otherControllerDetectedAt)

        manager.storeHistoryLogs([requested(3, SetTempRateRequest.props.opCode, signedWith: 960), appTemp(4, id: 9)])
        XCTAssertNotNil(manager.otherControllerDetectedAt)
    }

    func testAStopIsJudgedOnceTheRecordOfItsRequestIsRead() {
        manager.noteUnanswered(StopTempRateRequest(), signedWith: 700)
        manager.storeHistoryLogs([cycle(1, 0.1), tempEnded(2, id: 7, minutesLeft: 20)])
        XCTAssertNil(manager.otherControllerDetectedAt)
        XCTAssertEqual(manager.state.handoff.throughSequenceNum, 1)

        manager.storeHistoryLogs([requested(3, StopTempRateRequest.props.opCode, signedWith: 960)])
        XCTAssertNotNil(manager.otherControllerDetectedAt, "signed with a time value this controller did not use")
    }

    func testAnUnansweredCommandTravelsWithTheState() {
        manager.noteUnanswered(SetTempRateRequest(minutes: 30, percent: 150), signedWith: 700)
        manager.state.handoff = TandemHandoffState(rawValue: manager.state.handoff.shared.rawValue)!
        manager.storeHistoryLogs([requested(1, SetTempRateRequest.props.opCode, signedWith: 700), appTemp(2, id: 8)])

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
        borrower.storeHistoryLogs([appTemp(1, id: 9), cycle(2, 0.3)])
        XCTAssertNotNil(borrower.otherControllerDetectedAt, "the borrower was not given temp 9 either")
        borrower.state.handoff.otherControllerDetectedAt = nil
        borrower.state.handoff.ownDeliveryIds[TandemHandoffState.tempRate(9)] = Date()
        borrower.noteHistoryPass(pass(startedAt: Date(), pumpEnd: 2, readTo: 2))

        manager.releaseControl()
        await manager.syncDeviceState(from: borrower.exportStateReport())

        XCTAssertTrue(manager.isControlReleased)
        XCTAssertEqual(manager.state.handoff.throughSequenceNum, 2)
        XCTAssertNotNil(manager.state.handoff.ownDeliveryIds[TandemHandoffState.tempRate(9)])
        XCTAssertNotNil(manager.state.pumpState.derivedSecret)
        XCTAssertEqual(manager.state.pumpState.peripheralUuid, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(manager.deliveredUnits?.units ?? 0, 0.3, accuracy: 0.0001)
    }
}

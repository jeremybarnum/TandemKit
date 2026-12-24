//
//  TandemPumpManager+DeviceHandoff.swift
//  TandemKit
//
//  Sharing the pump with another controller: export, adopt, release, take, report, the delivered total both
//  controllers audit against, and telling that another controller used the pump.
//
//  A Mobi takes one app at a time and lets in whoever holds the secret pairing derived: the export carries it, so the
//  adopter connects without pairing again. The host keeps one controller at a time (one releases before the other
//  takes). The state travels whole, ledgers and history cursor included, so a controller taking the pump back books
//  nothing the other booked: that history is behind the cursor, and its doses are in the ledgers as reported. A bolus
//  under way stays with the controller that started it.
//
//  The pump keeps no running total. The delivered total is built from its history: the basal from its BasalDelivery
//  records, one for each 5-minute basal cycle at the rate it runs, and each bolus's delivered amount from
//  BolusCompleted. Not from DailyBasal, the pump's own total for the day: a Mobi writes that about every other cycle.
//
//  Another controller: the pump records each temp rate an app sets (SetTempRateResponse, with the temp's id) and each
//  bolus an app starts (the BolusPermissionChange grant, with the bolus id and its source). A controller remembers the
//  ids the pump gave it, and they travel with the state; an app's id in the history that neither controller was given
//  is another controller's. A temp or bolus set on the pump's own screen is not an app's and is not counted.
//
//  A command whose answer was lost gave no id. The pump records each request with the time value the app signed it
//  with, next to what the request did, so a controller remembers that value and knows its own command by it.
//

import Foundation
import LoopKit

/// What sharing the pump needs kept, beside the driver's own state.
public struct TandemHandoffState: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    /// This controller has let the pump go: it does not connect until it takes control
    var controlReleased = false
    /// When this controller last took control: ready once the pump has answered since
    var controlTakenAt: Date?
    /// The pump's newest record at the first history read after that: up to it, the pump was the other controller's,
    /// whose temps and boluses are counted but are not another controller's use
    var takenThroughSequenceNum: UInt32?
    /// When this controller found that another had used the pump; it does not connect until it takes control
    var otherControllerDetectedAt: Date?
    /// This controller adopted the pump: it holds the pump's one link only while its own commands run, so the
    /// controller that lent the pump can reach it between them to take it back
    var linkPerCommand = false
    /// The temp-rate and bolus ids the pump gave this controller or the one it shared with ("t12", "b7"), the temp
    /// rates either stopped ("x12"), the commands either sent that went unanswered ("r164@1764775", the request's
    /// opcode and the time value it was signed with), and when
    var ownDeliveryIds: [String: Date] = [:]
    /// The last history record counted, by sequence number
    var throughSequenceNum: UInt32?
    /// The delivered total: the boluses, in milliunits, and the basal cycles, each whole, in milliunits per hour times
    /// seconds, since a cycle's share of an hour is no whole number of milliunits
    var bolusMilliunits = 0
    var basalMilliunitSeconds = 0
    /// The last basal cycle counted: when it began, on the pump's clock, and its rate in milliunits per hour
    var lastCycleTimeSec: UInt32?
    var lastCycleRate = 0
    /// When the pump's log stood at the last record counted, by a history pass that read it to its end, and the total
    /// then, the last cycle counted only as far as it had run. Taken together at the pass's end: the running total
    /// moves as the pass reads, ahead of the pass's date.
    var countedAt: Date?
    var countedMilliunits: Int?
    /// The latest end of a bolus booked in the host's ledger. A total that counts a bolus is dated no earlier: the
    /// ledger has the bolus ending there, the pump's own end being up to seconds earlier.
    var bolusBookedThrough: Date?
    /// The name the pump advertises, by which a controller without a Bluetooth handle of its own finds it
    var pumpName: String?
    /// This controller holds only the exporter's Bluetooth handle, which means nothing on another device: it finds the
    /// pump by its name until a handshake with the paired secret gives it a handle of its own
    var handleFromExporter = false
    /// When the bolus the pump was giving at its last bolus status read ends, whoever started it. Not saved: read again
    var reportedBolusEndsAt: Date?

    /// This controller's own relationship to the pump, which never travels
    static let localKeys = ["controlReleased", "controlTakenAt", "takenThroughSequenceNum", "otherControllerDetectedAt", "linkPerCommand",
                            "handleFromExporter"]

    init() {}

    public init?(rawValue: RawValue) {
        controlReleased = rawValue["controlReleased"] as? Bool ?? false
        controlTakenAt = rawValue["controlTakenAt"] as? Date
        takenThroughSequenceNum = (rawValue["takenThroughSequenceNum"] as? NSNumber)?.uint32Value
        otherControllerDetectedAt = rawValue["otherControllerDetectedAt"] as? Date
        linkPerCommand = rawValue["linkPerCommand"] as? Bool ?? false
        ownDeliveryIds = rawValue["ownDeliveryIds"] as? [String: Date] ?? [:]
        throughSequenceNum = (rawValue["throughSequenceNum"] as? NSNumber)?.uint32Value
        // A total kept before the cycles were counted goes on from where it stood
        bolusMilliunits = rawValue["bolusMilliunits"] as? Int
            ?? (rawValue["closedMilliunits"] as? Int ?? 0) + (rawValue["basalTodayMilliunits"] as? Int ?? 0)
        basalMilliunitSeconds = rawValue["basalMilliunitSeconds"] as? Int ?? 0
        lastCycleTimeSec = (rawValue["lastCycleTimeSec"] as? NSNumber)?.uint32Value
        lastCycleRate = rawValue["lastCycleRate"] as? Int ?? 0
        countedAt = rawValue["countedAt"] as? Date
        countedMilliunits = rawValue["countedMilliunits"] as? Int
        bolusBookedThrough = rawValue["bolusBookedThrough"] as? Date
        pumpName = rawValue["pumpName"] as? String
        handleFromExporter = rawValue["handleFromExporter"] as? Bool ?? false
    }

    public var rawValue: RawValue {
        var raw: RawValue = ["controlReleased": controlReleased, "linkPerCommand": linkPerCommand, "ownDeliveryIds": ownDeliveryIds,
                             "bolusMilliunits": bolusMilliunits, "basalMilliunitSeconds": basalMilliunitSeconds,
                             "lastCycleRate": lastCycleRate]
        raw["controlTakenAt"] = controlTakenAt
        raw["takenThroughSequenceNum"] = takenThroughSequenceNum.map { NSNumber(value: $0) }
        raw["otherControllerDetectedAt"] = otherControllerDetectedAt
        raw["throughSequenceNum"] = throughSequenceNum.map { NSNumber(value: $0) }
        raw["lastCycleTimeSec"] = lastCycleTimeSec.map { NSNumber(value: $0) }
        raw["countedAt"] = countedAt
        raw["countedMilliunits"] = countedMilliunits
        raw["bolusBookedThrough"] = bolusBookedThrough
        raw["pumpName"] = pumpName
        raw["handleFromExporter"] = handleFromExporter
        return raw
    }

    /// The handoff facts for another controller: the ids, cursor and total, none of this controller's relationship
    var shared: TandemHandoffState {
        var shared = self
        shared.controlReleased = false
        shared.controlTakenAt = nil
        shared.takenThroughSequenceNum = nil
        shared.otherControllerDetectedAt = nil
        shared.linkPerCommand = false
        shared.handleFromExporter = false
        return shared
    }

    /// An id is remembered as long as its temp can run and its cycles be reconciled
    static let idMemory: TimeInterval = .hours(72 + 24)

    mutating func remember(_ id: String, at now: Date) {
        ownDeliveryIds = ownDeliveryIds.filter { now.timeIntervalSince($0.value) < Self.idMemory }
        ownDeliveryIds[id] = now
    }

    mutating func countCycle(_ cycle: BasalDeliveryHistoryLog) {
        // A cycle delivers whole, whatever cuts it short: so the pump's own total for the day counts it
        lastCycleTimeSec = cycle.pumpTimeSec
        lastCycleRate = cycle.commandedRate == PumpBasalTimeline.notAvailable ? 0 : cycle.commandedRate
        basalMilliunitSeconds += lastCycleRate * Int(PumpBasalTimeline.cycle)
    }

    /// The total with the last cycle counted as far as it had run at `pumpTimeSec`: not at all, had it yet to begin.
    /// Whole when the pump's clock then is not known, or reads more than a cycle from its start.
    func deliveredMilliunits(atPumpTime pumpTimeSec: UInt32?) -> Int {
        let cycle = Int(PumpBasalTimeline.cycle)
        var basal = basalMilliunitSeconds
        if let pumpTimeSec, let began = lastCycleTimeSec {
            let run = Int(pumpTimeSec) - Int(began)
            if run > -cycle, run < cycle {
                basal -= lastCycleRate * (cycle - max(0, run))
            }
        }
        return bolusMilliunits + Int((Double(basal) / .hours(1)).rounded())
    }

    static func tempRate(_ id: Int) -> String { "t\(id)" }
    static func bolus(_ id: Int) -> String { "b\(id)" }
    static func stop(_ id: Int) -> String { "x\(id)" }
    static func unanswered(_ requestOpCode: Int, _ signedWith: UInt32) -> String { "r\(requestOpCode)@\(signedWith)" }

    var hasUnansweredCommand: Bool { ownDeliveryIds.keys.contains { $0.hasPrefix("r") } }

    /// Whether `record` is the pump's record of a command either controller sent and got no answer to
    func isOwnUnanswered(_ record: HistoryLog?, _ requestOpCode: UInt8) -> Bool {
        let signedWith: UInt32
        switch record {
        case let request as ControlRequestHistoryLog where request.requestOpCode == Int(requestOpCode): signedWith = request.requestTimestamp
        case let request as BolusPermissionRequestHistoryLog where requestOpCode == BolusPermissionRequest.props.opCode:
            signedWith = request.requestTimestamp
        default: return false
        }
        return ownDeliveryIds[Self.unanswered(Int(requestOpCode), signedWith)] != nil
    }
}

extension TandemPumpManagerState {
    /// For another controller: the pump's facts, its ledgers and the means to connect, none of this controller's
    /// relationship to it. The Bluetooth handle travels, as a stand-in, for an adopter without one of its own.
    var shared: [String: Any] {
        var shared = TandemPumpManagerState(rawValue: rawValue)
        shared.handoff = handoff.shared
        shared.bolusDose = nil
        shared.pendingBolusFinalization = nil
        shared.bolusState = .noBolus
        shared.issuedAlertIdentifiers = []
        return shared.rawValue
    }

    /// For the controller that let the pump go: the shared facts without the means to connect.
    var reported: [String: Any] {
        var reported = TandemPumpManagerState(rawValue: shared)
        reported.pumpState.derivedSecret = nil
        reported.pumpState.pincode = nil
        reported.pumpState.serverNonce = nil
        return reported.rawValue
    }

    static func adopted(_ configuration: SharedPluginConfiguration, localState: [String: Any]?) -> TandemPumpManagerState? {
        guard configuration.managerIdentifier == TandemPumpManager.pluginIdentifier else { return nil }
        var state = TandemPumpManagerState(rawValue: configuration.state)
        guard state.pumpState.derivedSecret != nil, let serial = state.pumpState.pumpSerial else { return nil }
        // This controller's own handle, when it has met this pump; else the exporter's, and a search by name
        if let own = handle(in: localState, forSerial: serial) {
            state.pumpState.peripheralUuid = own
        } else {
            state.handoff.handleFromExporter = true
        }
        state.handoff.controlReleased = false
        state.handoff.controlTakenAt = Date()
        state.handoff.otherControllerDetectedAt = nil
        state.handoff.linkPerCommand = true
        return state
    }

    static func handle(in localState: [String: Any]?, forSerial serial: UInt32) -> String? {
        guard let localState, (localState["pumpSerial"] as? NSNumber)?.uint32Value == serial else { return nil }
        return localState["peripheralUuid"] as? String
    }

    /// Whether a pump a scan found is this one: by this controller's handle or, holding only the exporter's, by the
    /// pump's name. A different pump of the same name then fails the handshake with the paired secret.
    func isPump(handle: String, advertisedName: String?) -> Bool {
        if handle == pumpState.peripheralUuid { return true }
        guard handoff.handleFromExporter, let name = handoff.pumpName else { return false }
        return advertisedName == name
    }

    /// After a handshake with the paired secret: the handle is this controller's own, and the pump's name the one it
    /// advertised, which every device hears alike. Not the connected peripheral's name: a device that has met a Mac
    /// standing in for the pump names it after the Mac. Connected without a scan, the name is kept.
    mutating func noteHandshake(handle: String, advertisedName: String?) {
        pumpState.peripheralUuid = handle
        handoff.handleFromExporter = false
        handoff.pumpName = advertisedName ?? handoff.pumpName
    }
}

// MARK: - Configuration sharing

extension TandemPumpManager: PluginConfigurationSharing {
    // `init(adopting:localState:)` is in the class itself (a required initializer): TandemPumpManager.swift

    public func exportConfiguration() -> SharedPluginConfiguration {
        SharedPluginConfiguration(managerIdentifier: pluginIdentifier, asOf: state.lastReconciliation ?? Date(),
                                  state: state.shared)
    }

    /// Only a handle of this controller's own: a borrowed one, kept, would end every later adopt's search by name.
    public var localState: [String: Any]? {
        guard let serial = state.pumpState.pumpSerial, let handle = state.pumpState.peripheralUuid,
              !state.handoff.handleFromExporter else { return nil }
        return ["pumpSerial": NSNumber(value: serial), "peripheralUuid": handle]
    }
}

// MARK: - Exclusive control

extension TandemPumpManager: ExclusiveDeviceControl {
    /// Whether this controller may connect to the pump: the Bluetooth manager's every connect and reconnect asks.
    var mayReachPump: Bool {
        let handoff = state.handoff
        return !handoff.controlReleased && handoff.otherControllerDetectedAt == nil
    }

    var holdsLinkPerCommand: Bool {
        state.handoff.linkPerCommand
    }

    /// A bolus this controller started and has not seen end. Bounded past its estimated end, should the pump's
    /// notice be lost: the next command's sync reads the bolus then.
    var holdsLinkForBolus: Bool {
        guard state.bolusDose != nil || state.bolusState != .noBolus else { return false }
        guard let end = state.bolusDose?.estimatedEndDate else { return true }
        return now < end.addingTimeInterval(60)
    }

    /// Why a borrower keeps the pump's link between commands, if it does: its own bolus, whose end the pump tells only
    /// over a live link, or a history pass under way, whose reads would each connect again and lose the pass to the
    /// link going down between them. The lender's take-back cannot reach the pump meanwhile.
    var linkKeptUntil: String? {
        if holdsLinkForBolus { return "this controller's bolus has ended" }
        if historyBackfillCoordinator.isPassUnderWay { return "the history pass under way has ended" }
        return nil
    }

    public var isControlReleased: Bool {
        state.handoff.controlReleased
    }

    public var hasDevice: Bool {
        isOnboarded
    }

    public var otherControllerDetectedAt: Date? {
        state.handoff.otherControllerDetectedAt
    }

    /// Stops connecting to the pump and ends the link it has; the secret and the handle are kept.
    public func releaseControl() {
        guard !state.handoff.controlReleased else { return }
        state.handoff.controlReleased = true
        notifyDelegateStateUpdated()
        bluetooth.dropLink()
        logger.info("[release] control released; the link is dropped and not reconnected")
    }

    /// Lifts a release, or a stop after another controller was found, and reads the pump.
    public func takeControl() {
        logger.info("[take] taking control\(state.handoff.controlReleased ? " again" : "")")
        state.handoff.controlReleased = false
        state.handoff.otherControllerDetectedAt = nil
        state.handoff.controlTakenAt = now
        state.handoff.takenThroughSequenceNum = nil
        notifyDelegateStateUpdated()
        bluetooth.pumpManagerWasAdopted()
        syncPumpData { [weak self] lastSync in
            guard let self else { return }
            self.logger.info("[take] \(self.isControlReady ? "pump answered" : "no answer yet")")
            guard self.isControlReady else { return }
            self.pumpDelegate.notify { delegate in
                await delegate?.deviceManagerControlDidBecomeReady(self)
            }
        }
    }

    /// The pump has answered since control was taken
    public var isControlReady: Bool {
        guard mayReachPump else { return false }
        guard let takenAt = state.handoff.controlTakenAt else { return true }
        return (state.lastReconciliation ?? .distantPast) >= takenAt
    }

    public static func takeControlNeedsSearch(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) -> Bool {
        guard let serial = TandemPumpManagerState(rawValue: configuration.state).pumpState.pumpSerial else { return false }
        return TandemPumpManagerState.handle(in: localState, forSerial: serial) == nil
    }

    public func exportStateReport() -> DeviceStateReport {
        DeviceStateReport(managerIdentifier: pluginIdentifier, asOf: state.lastReconciliation ?? Date(),
                          state: isOnboarded ? ["pump": state.reported] : [:])
    }

    /// The borrower's latest report, taken on whole while released: its ledgers and history cursor, so nothing it
    /// booked is booked again here, and the ids it was given. This controller keeps its means to connect, its handle,
    /// and its own relationship to the pump.
    public func syncDeviceState(from report: DeviceStateReport) async {
        guard state.handoff.controlReleased, report.managerIdentifier == pluginIdentifier else { return }
        guard let raw = report.state["pump"] as? [String: Any] else {
            logger.info("[release] the other controller reports no pump; this copy is kept")
            return
        }
        var reported = TandemPumpManagerState(rawValue: raw)
        let current = state
        guard reported.pumpState.pumpSerial == current.pumpState.pumpSerial else {
            logger.info("[release] the other controller reports a different pump; this copy is kept")
            return
        }
        reported.pumpState.derivedSecret = current.pumpState.derivedSecret
        reported.pumpState.pincode = current.pumpState.pincode
        reported.pumpState.serverNonce = current.pumpState.serverNonce
        reported.pumpState.peripheralUuid = current.pumpState.peripheralUuid
        reported.handoff.controlReleased = true
        reported.handoff.controlTakenAt = current.handoff.controlTakenAt
        reported.handoff.takenThroughSequenceNum = current.handoff.takenThroughSequenceNum
        reported.handoff.otherControllerDetectedAt = current.handoff.otherControllerDetectedAt
        reported.handoff.linkPerCommand = current.handoff.linkPerCommand
        reported.handoff.ownDeliveryIds.merge(current.handoff.ownDeliveryIds) { max($0, $1) }
        reported.issuedAlertIdentifiers = current.issuedAlertIdentifiers
        reported.bolusDose = nil
        reported.pendingBolusFinalization = nil
        reported.bolusState = .noBolus
        state = reported
        notifyDelegateStateUpdated()
        logger.info("[release] pump state taken on from the other controller's report, history through \(reported.handoff.throughSequenceNum.map { "\($0)" } ?? "none")")
    }

    // MARK: Reading what the pump says

    /// A temp rate or bolus the pump gave this controller, and any bolus it says it is giving: from every response.
    func noteDelivery<R>(_ response: R?) {
        if let temp = response as? SetTempRateResponse, temp.status == 0, temp.tempRateId > 0 {
            state.handoff.remember(TandemHandoffState.tempRate(temp.tempRateId), at: now)
        } else if let permission = response as? BolusPermissionResponse, permission.isPermissionGranted {
            state.handoff.remember(TandemHandoffState.bolus(permission.bolusId), at: now)
        } else if let stop = response as? StopTempRateResponse, stop.status == 0, stop.tempRateId > 0 {
            state.handoff.remember(TandemHandoffState.stop(stop.tempRateId), at: now)
        } else if let bolus = response as? CurrentBolusStatusResponse {
            state.handoff.reportedBolusEndsAt = estimatedEnd(of: bolus)
        }
    }

    /// A command that starts or stops a delivery and got no answer: the pump may have carried it out.
    func noteUnanswered<R>(_ request: R, signedWith: UInt32?) {
        guard let signedWith else { return }
        let opCode: UInt8
        switch request {
        case is SetTempRateRequest: opCode = SetTempRateRequest.props.opCode
        case is StopTempRateRequest: opCode = StopTempRateRequest.props.opCode
        case is BolusPermissionRequest: opCode = BolusPermissionRequest.props.opCode
        default: return
        }
        state.handoff.remember(TandemHandoffState.unanswered(Int(opCode), signedWith), at: now)
    }

    private func estimatedEnd(of bolus: CurrentBolusStatusResponse) -> Date? {
        let start: Date
        switch bolus.status {
        case .requesting: start = now.addingTimeInterval(TandemPumpCapabilities.bolusInitiationDelay)
        case .delivering: start = bolus.timestamp == 0 ? now : min(hostDate(forPumpDate: bolus.timestampDate), now)
        case .alreadyDeliveredOrInvalid, nil: return nil
        }
        let end = start.addingTimeInterval(estimatedDuration(toBolus: Double(bolus.requestedVolume) / 1000))
        // A pump slower than the estimate is still giving the bolus when that runs out
        return max(end, now.addingTimeInterval(10))
    }

    /// A history pass's status read, which gives the pump's newest record.
    func noteHistoryStatus(newest: UInt32, readAt: Date) {
        guard let takenAt = state.handoff.controlTakenAt, readAt >= takenAt, state.handoff.takenThroughSequenceNum == nil else { return }
        state.handoff.takenThroughSequenceNum = newest
    }

    /// Every history record read lands here; they are counted once each from the session's store, in sequence and
    /// only as far as the store has them without a gap: the pump streams a read newest first, one record at a time.
    func observeHandoffHistory(_ logs: [HistoryLog]) {
        guard !logs.isEmpty, let serial = historyLogStoreSerial?.rawValue else { return }
        var handoff = state.handoff
        let through = handoff.throughSequenceNum
        guard let first = through.map({ $0 + 1 }) ?? (try? historyLogStore.oldest(pumpSerial: serial))?.sequenceNum,
              let newest = (try? historyLogStore.newest(pumpSerial: serial))?.sequenceNum, newest >= first,
              let stored = try? historyLogStore.logs(pumpSerial: serial, in: first ... newest)
        else { return }
        var fresh: [HistoryLog] = []
        for record in stored.sorted(by: { $0.sequenceNum < $1.sequenceNum }) {
            guard record.sequenceNum == first + UInt32(fresh.count) else { break }
            fresh.append(record.parsed())
        }
        let recorded = { (sequenceNum: UInt32) -> HistoryLog? in
            (try? self.historyLogStore.logs(pumpSerial: serial, in: sequenceNum ... sequenceNum))?.first?.parsed()
        }
        // The pump records a stop or a bolus grant just before the request for it, so with a command unanswered the
        // last record waits for the next, should it be one of those
        if handoff.hasUnansweredCommand, let last = fresh.last, last is TempRateCompletedHistoryLog || last is BolusPermissionChangeHistoryLog,
           recorded(last.sequenceNum &+ 1) == nil
        {
            fresh.removeLast()
        }
        guard let last = fresh.last else { return }

        // Nothing is judged before the first count, nor from before this controller's take
        let judges = { (sequenceNum: UInt32) -> Bool in
            guard through != nil else { return false }
            guard handoff.controlTakenAt != nil else { return true }
            return handoff.takenThroughSequenceNum.map { sequenceNum > $0 } ?? false
        }
        // A suspend ends the temp rate running, in the record just before its own
        let suspensions = Set(fresh.compactMap { ($0 as? PumpingSuspendedHistoryLog)?.sequenceNum })
        var foreign: [String] = []
        for log in fresh {
            switch log {
            case let cycle as BasalDeliveryHistoryLog:
                handoff.countCycle(cycle)
            case let completed as BolusCompletedHistoryLog:
                handoff.bolusMilliunits += TandemPumpCapabilities.milliunits(Double(completed.insulinDelivered))
            case let temp as SetTempRateResponseHistoryLog where judges(temp.sequenceNum):
                let id = TandemHandoffState.tempRate(temp.tempRateId)
                if temp.status == 0, temp.tempRateId > 0, handoff.ownDeliveryIds[id] == nil,
                   !handoff.isOwnUnanswered(recorded(temp.sequenceNum &- 1), SetTempRateRequest.props.opCode)
                {
                    foreign.append("temp \(temp.tempRateId)")
                }
            case let completed as TempRateCompletedHistoryLog where judges(completed.sequenceNum):
                let stopped = TandemHandoffState.stop(completed.tempRateId)
                if completed.timeLeft > 0, completed.tempRateId > 0, handoff.ownDeliveryIds[stopped] == nil,
                   !suspensions.contains(completed.sequenceNum + 1),
                   !handoff.isOwnUnanswered(recorded(completed.sequenceNum &+ 1), StopTempRateRequest.props.opCode)
                {
                    foreign.append("stop of temp \(completed.tempRateId)")
                }
            case let grant as BolusPermissionChangeHistoryLog where judges(grant.sequenceNum):
                // The grant record names its source: 1 an app over Bluetooth, 2 Control-IQ, 3 the pump's screen
                let id = TandemHandoffState.bolus(grant.bolusId)
                if grant.unknownU8At12 == 1, grant.bolusId > 0, handoff.ownDeliveryIds[id] == nil,
                   !handoff.isOwnUnanswered(recorded(grant.sequenceNum &+ 1), BolusPermissionRequest.props.opCode)
                {
                    foreign.append("bolus \(grant.bolusId)")
                }
            default:
                break
            }
        }
        handoff.throughSequenceNum = last.sequenceNum

        let detected = !foreign.isEmpty && handoff.otherControllerDetectedAt == nil
        if detected {
            handoff.otherControllerDetectedAt = now
        }
        state.handoff = handoff
        logger.info("[odometer] history through \(last.sequenceNum): \(Double(handoff.deliveredMilliunits(atPumpTime: nil)) / 1000) U\(handoff.lastCycleTimeSec == nil ? " (no basal cycle yet)" : "")")
        if detected {
            logger.warning("[other controller] the pump's history shows another app's \(foreign.joined(separator: ", ")); stopped until control is taken")
            notifyDelegateStateUpdated()
            bluetooth.dropLink()
        }
    }
}

// MARK: - Delivered-total odometer

extension TandemPumpManager: PumpDeliveryOdometer {
    /// Every basal cycle and bolus delivered since the count began, as of the last history read. Unknown until a basal
    /// cycle has been read.
    public var deliveredUnits: (units: Double, at: Date)? {
        let handoff = state.handoff
        guard let at = handoff.countedAt, let milliunits = handoff.countedMilliunits, handoff.lastCycleTimeSec != nil else { return nil }
        return (Double(milliunits) / 1000, at)
    }

    /// The pump's history counts in thousandths. The host rounds each temp basal down to a whole number of these, and
    /// the total counts a temp's rate by its time, so a coarser figure leaves a little insulin unexplained at every temp
    public var deliveryPulseUnits: Double { 0.001 }

    /// A controller that has taken the pump in a hand-off: its host checks the delivered total at each batch, and
    /// the total is dated by the history pass, which runs after the sync's own batch. So its syncs complete only once
    /// a pass that moved the total has sent a batch and the host has taken it.
    var awaitsHistoryTotal: Bool {
        state.handoff.controlTakenAt != nil
    }

    /// The pump counts a bolus whole at its BolusCompleted record, while the host counts this controller's own bolus
    /// from its start over the span it was told, so no reading is dated while the host still holds it unfinalized.
    func noteHistoryPass(_ outcome: HistoryBackfillCoordinator.TickOutcome) {
        guard state.bolusDose == nil, state.pendingBolusFinalization == nil else { return }
        let dated = max(outcome.startedAt, state.handoff.bolusBookedThrough ?? .distantPast)
        guard outcome.readsThroughPumpEnd, let end = outcome.pumpSequenceRange?.upperBound,
              let through = state.handoff.throughSequenceNum, through >= end,
              state.handoff.countedAt.map({ $0 < dated }) ?? true
        else { return }
        state.handoff.countedAt = dated
        state.handoff.countedMilliunits = state.handoff.deliveredMilliunits(atPumpTime: Self.pumpTime(at: dated, from: outcome.clock))
    }

    private static func pumpTime(at date: Date, from clock: HistoryBackfillCoordinator.TickOutcome.ClockRead) -> UInt32? {
        guard case let .anchor(anchor) = clock else { return nil }
        return PumpClockReading(pumpTimeSec: anchor.pumpTimeSec, phoneDate: anchor.phoneDate).carried(to: date).pumpTimeSec
    }

    public func refreshDeliveredUnits() async -> Bool {
        let synced = await withCheckedContinuation { done in
            syncPumpData { lastSync in done.resume(returning: lastSync != nil) }
        }
        guard synced else { return false }
        let pass = await withCheckedContinuation { done in
            historyBackfillCoordinator.afterPass { done.resume(returning: $0) }
        }
        return pass?.readsThroughPumpEnd == true
    }

    /// Its own bolus counts from the pump's acceptance: a sync reads no bolus status while that runs.
    public var bolusUnderWayEndsAt: Date? {
        [state.bolusDose?.estimatedEndDate, state.handoff.reportedBolusEndsAt].compactMap { $0 }.filter { $0 > now }.max()
    }
}

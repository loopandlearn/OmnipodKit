//
//  DeviceHandoffTests.swift
//  OmniTests
//
//  The hand-off contract as OmnipodKit keeps it: what an export leaves out, what an adopter
//  inherits, what a released controller drops when it takes control back, and that delivery
//  this manager did not command is never booked under a new identity.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopKit
@testable import OmnipodKit

final class DeviceHandoffTests: XCTestCase {

    let address: UInt32 = 0x17A6219A
    let ltk = Data(hexadecimalString: "fedcba98765432100123456789abcdef")!
    let bolusStart = Date(timeIntervalSinceNow: -30)
    let measuredAt = Date(timeIntervalSinceNow: -60)
    let watchHandle = "0B1D2C3E-0000-4000-8000-00000000B002"

    /// What an adopter that met this pod before saved: its own handle for it.
    var watchLocalState: [String: Any] { ["podAddress": address, "bleIdentifier": watchHandle] }

    /// A DASH pod mid-session: a handle, live session keys, a pending command and a bolus running.
    func makePodState() -> PodState {
        var pod = PodState(address: address, firmwareVersion: "4.10.0", iFirmwareVersion: "1.1.0",
                           lotNo: 43620, lotSeq: 560313, insulinType: .novolog, podType: dashType,
                           bleMessageTransportState: BleMessageTransportState(
                               ck: Data(repeating: 0xAB, count: 16), noncePrefix: Data(repeating: 0xCD, count: 8),
                               eapSeq: 41, msgSeq: 7, nonceSeq: 9, messageNumber: 3),
                           ltk: ltk, bleIdentifier: "0B1D2C3E-0000-4000-8000-00000000A001")
        pod.setupProgress = .completed
        pod.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 2.0, startTime: bolusStart,
                                               scheduledCertainty: .certain, insulinType: .novolog)
        pod.unacknowledgedCommand = .stopProgram(.tempBasal, 3, Date(), false)
        pod.lastInsulinMeasurements = PodInsulinMeasurements(insulinDelivered: 12.35, reservoirLevel: nil,
                                                             validTime: measuredAt)
        return pod
    }

    /// The manager's state. A manager itself cannot be built here: its BLE central needs a host
    /// app with the bluetooth-central background mode.
    func makeState(released: Bool = false, pod: PodState? = nil) -> OmniPumpManagerState {
        var state = OmniPumpManagerState(isOnboarded: true, podState: pod ?? makePodState(), timeZone: .current,
                                         basalSchedule: BasalSchedule(entries: [BasalScheduleEntry(rate: 1.0, startTime: 0, podType: dashType)]),
                                         maxBasalRateUnitsPerHour: 3, maxBolusUnits: 5, insulinType: .novolog,
                                         podType: dashType, podKeepAlive: .disabled,
                                         controllerId: 0x1234_5678, podId: 0x1234_5679)
        state.podConnectionReleased = released
        return state
    }

    func export(_ state: OmniPumpManagerState) -> SharedPluginConfiguration {
        state.sharedConfiguration(managerIdentifier: "Omni")
    }

    func adopt(_ configuration: SharedPluginConfiguration, localState: [String: Any]? = nil) throws -> OmniPumpManagerState {
        let raw = try XCTUnwrap(OmniPumpManager.adoptedRawState(from: configuration, localState: localState))
        return try XCTUnwrap(OmniPumpManagerState(rawValue: raw))
    }

    func exportedPod(_ configuration: SharedPluginConfiguration) -> [String: Any]? {
        configuration.state["podState"] as? [String: Any]
    }

    // MARK: - Export

    func testExportLeavesOutLocalStateSessionMaterialAndThePendingCommand() {
        var state = makeState(released: true)
        state.configuredByAnotherController = true
        let configuration = export(state)
        let pod = exportedPod(configuration)
        let transport = pod?["bleMessageTransportState"] as? [String: Any]

        XCTAssertNil(pod?["bleIdentifier"], "the handle is this controller's")
        XCTAssertNotNil(state.localState, "it stays behind in this controller's local state")
        XCTAssertEqual(configuration.state["podConnectionReleased"] as? Bool, false, "the released flag is this controller's")
        XCTAssertEqual(configuration.state["configuredByAnotherController"] as? Bool, false)
        XCTAssertNil(pod?["unacknowledgedCommand"], "no pending command travels")
        XCTAssertEqual(transport?["ck"] as? String, "", "no session key travels")
        XCTAssertEqual(transport?["noncePrefix"] as? String, "", "no nonce prefix travels")
        XCTAssertEqual(transport?["nonceSeq"] as? Int, 0)
        XCTAssertEqual(transport?["msgSeq"] as? Int, 0)
    }

    func testExportKeepsTheFactsAboutThePod() {
        let configuration = export(makeState())
        let pod = exportedPod(configuration)
        let transport = pod?["bleMessageTransportState"] as? [String: Any]

        XCTAssertEqual(configuration.managerIdentifier, "Omni")
        XCTAssertEqual(pod?["address"] as? UInt32, address)
        XCTAssertEqual(pod?["ltk"] as? String, ltk.hexadecimalString)
        XCTAssertEqual(transport?["eapSeq"] as? Int, 41, "the pod resyncs the EAP sequence; it still travels")
        XCTAssertEqual(transport?["messageNumber"] as? Int, 3)
        XCTAssertNotNil(pod?["unfinalizedBolus"], "in-flight doses travel with the export")
        XCTAssertEqual(configuration.asOf, measuredAt, "the export is as of the pod's last reading")
    }

    // MARK: - Adopt

    func testAdoptRoundTripsIdentityKeysAndInFlightDoses() throws {
        let exporter = makeState()
        let configuration = try XCTUnwrap(SharedPluginConfiguration(rawValue: export(exporter).rawValue))

        let adopter = try adopt(configuration)
        let pod = try XCTUnwrap(adopter.podState)

        XCTAssertTrue(adopter.configuredByAnotherController)
        XCTAssertFalse(adopter.podConnectionReleased)
        XCTAssertEqual(pod.address, address)
        XCTAssertEqual(pod.ltk, ltk)
        XCTAssertEqual(adopter.controllerId, exporter.controllerId)
        XCTAssertEqual(adopter.podId, exporter.podId)
        XCTAssertNil(pod.unacknowledgedCommand)
        XCTAssertNil(pod.bleMessageTransportState.ck, "no session falls through from the exporter")
        XCTAssertNil(pod.bleMessageTransportState.noncePrefix)

        // The delivered total travels in the pod's own state, with the time it was read.
        XCTAssertEqual(pod.lastInsulinMeasurements?.delivered, 12.35)
        XCTAssertEqual(pod.lastInsulinMeasurements?.validTime, measuredAt)

        // The same dose reported under the same identity, from either manager.
        let theirs = NewPumpEvent(try XCTUnwrap(exporter.podState?.unfinalizedBolus))
        let ours = NewPumpEvent(try XCTUnwrap(pod.unfinalizedBolus))
        XCTAssertEqual(ours.raw, theirs.raw)
        XCTAssertEqual(ours.dose?.syncIdentifier, theirs.dose?.syncIdentifier)
    }

    /// A missing session key, saved and loaded, is still missing: an empty one would reach the pod's encryption.
    func testMissingSessionKeysSurviveASaveAndLoad() throws {
        let saved = BleMessageTransportState(ck: nil, noncePrefix: nil, eapSeq: 41, messageNumber: 3)
        let loaded = try XCTUnwrap(BleMessageTransportState(rawValue: saved.rawValue))
        XCTAssertNil(loaded.ck)
        XCTAssertNil(loaded.noncePrefix)
        XCTAssertEqual(loaded.eapSeq, 41)
    }

    func testAnAdopterThatNeverMetThePodSearches() throws {
        let adopter = try adopt(export(makeState()))
        XCTAssertNil(adopter.podState?.bleIdentifier, "the exporter's handle means nothing here")
    }

    func testAnAdopterThatMetThePodUsesItsOwnHandle() throws {
        let adopter = try adopt(export(makeState()), localState: watchLocalState)
        XCTAssertEqual(adopter.podState?.bleIdentifier, watchHandle)
        XCTAssertEqual(adopter.localState?["bleIdentifier"] as? String, watchHandle, "and hands it back to the host")
    }

    func testAHandleForAnotherPodIsIgnored() throws {
        let otherPod: [String: Any] = ["podAddress": address &+ 1, "bleIdentifier": watchHandle]
        XCTAssertNil(try adopt(export(makeState()), localState: otherPod).podState?.bleIdentifier)
        XCTAssertTrue(OmniPumpManager.takeControlNeedsSearch(adopting: export(makeState()), localState: otherPod))
    }

    func testTheLocalStateSurvivesAPropertyListRoundTrip() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: watchLocalState, format: .binary, options: 0)
        let saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(try adopt(export(makeState()), localState: saved).podState?.bleIdentifier, watchHandle)
    }

    /// Asked of a standing copy before Start: only a pod this controller holds no handle for.
    func testAnExportSaysWhetherAdoptingItWillSearch() {
        XCTAssertTrue(OmniPumpManager.takeControlNeedsSearch(adopting: export(makeState()), localState: nil))
        XCTAssertFalse(OmniPumpManager.takeControlNeedsSearch(adopting: export(makeState()), localState: watchLocalState))
        XCTAssertFalse(OmniPumpManager.takeControlNeedsSearch(
            adopting: SharedPluginConfiguration(managerIdentifier: "Omni", asOf: Date(), state: [:]), localState: nil))
    }

    /// What `releaseControl()` does with an unproven handle, through the pod comms as it does it.
    func testAHandleThatNeverConnectedIsDroppedAtRelease() throws {
        var adopter = try adopt(export(makeState()), localState: watchLocalState)
        let podComms = PodComms(podState: adopter.podState, podType: dashType)
        let clock = ConnectClock()
        clock.beginAttempt(adoptedHandle: adopter.podState?.bleIdentifier)   // as `init(adopting:)` does
        XCTAssertEqual(clock.adoptedHandleThatNeverConnected(), watchHandle)
        podComms.forgetHandle()
        adopter.updatePodStateFromPodComms(podComms.podState)
        XCTAssertNil(adopter.localState, "the host saves nil, so the next adopt searches")
        XCTAssertTrue(OmniPumpManager.takeControlNeedsSearch(adopting: export(makeState()), localState: adopter.localState))
    }

    func testAHandleThatConnectedIsKept() throws {
        let adopted = try adopt(export(makeState()), localState: watchLocalState)
        let clock = ConnectClock()
        clock.beginAttempt(adoptedHandle: adopted.podState?.bleIdentifier)
        clock.noteConnect(appState: "fg")
        XCTAssertNil(clock.adoptedHandleThatNeverConnected())
    }

    func testAHandleFoundBySearchingIsNotDroppedAtRelease() throws {
        let adopted = try adopt(export(makeState()))
        let clock = ConnectClock()
        clock.beginAttempt(adoptedHandle: adopted.podState?.bleIdentifier)
        XCTAssertNil(clock.adoptedHandleThatNeverConnected(), "only a handle the adopt attached is on trial")
    }

    /// Each manager has its own clock: a re-adopt on the watch never reads the previous manager's attempt.
    func testEachManagersConnectClockIsItsOwn() {
        let first = ConnectClock(), second = ConnectClock()
        first.beginAttempt(adoptedHandle: watchHandle)
        second.beginAttempt(adoptedHandle: nil)
        second.noteConnect(appState: "fg")
        XCTAssertEqual(first.adoptedHandleThatNeverConnected(), watchHandle, "the second manager's connect is not the first's")
    }

    /// A command the pod has not confirmed, sent or still being sent, keeps the pod with this controller.
    func testControlIsNotReleasedWhileACommandIsUnconfirmed() {
        var pod = makePodState()
        pod.unacknowledgedCommand = .stopProgram(.tempBasal, 3, Date(), false)
        XCTAssertFalse(makeState(pod: pod).mayReleaseControl, "an answer that never arrived")
        pod.unacknowledgedCommand = .stopProgram(.tempBasal, 3, Date(), true)
        XCTAssertFalse(makeState(pod: pod).mayReleaseControl, "a command still being sent")
        pod.unacknowledgedCommand = nil
        XCTAssertTrue(makeState(pod: pod).mayReleaseControl)
    }

    func testAnAdopterBooksNoUntrackedBolusAsItsOwn() throws {
        var pod = makePodState()
        pod.unfinalizedBolus = nil
        var adopted = try XCTUnwrap(try adopt(export(makeState(pod: pod))).podState)

        adopted.updateFromStatusResponse(status(.bolusInProgress, bolusNotDelivered: 1.5))

        XCTAssertNil(adopted.unfinalizedBolus, "a bolus the adopter did not command gets no identity of its own")
    }

    // MARK: - Coming back from another controller

    /// The other controller's copy of the same pod after it ran it: faulted, more delivered, its own
    /// records finished, its own handle.
    func makeReportedPod(from released: OmniPumpManagerState) throws -> PodState {
        var watch = try adopt(export(released), localState: watchLocalState)
        var pod = try XCTUnwrap(watch.podState)
        let fault = try PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0000000508001800640000006900001900000000")!)
        pod.fault = try XCTUnwrap(fault.podInfo as? DetailedStatus)
        pod.lastInsulinMeasurements = PodInsulinMeasurements(insulinDelivered: 14.05, reservoirLevel: nil, validTime: Date())
        pod.finalizedDoses = [UnfinalizedDose(suspendStartTime: Date(), scheduledCertainty: .certain)]
        pod.unfinalizedTempBasal = UnfinalizedDose(doseId: nil, tempBasalRate: 1, startTime: Date(), duration: .minutes(30),
                                                   isHighTemp: false, automatic: true, scheduledCertainty: .certain, insulinType: .novolog)
        watch.updatePodStateFromPodComms(pod)
        // As it travels: through the other controller's report, as a property list.
        return try XCTUnwrap(PodState(rawValue: try XCTUnwrap(reportedPod(try travelled(watch.stateReport(managerIdentifier: "Omni"))))))
    }

    func reportedPod(_ report: DeviceStateReport) -> PodState.RawValue? {
        report.state[OmniPumpManagerState.reportedPodKey] as? PodState.RawValue
    }

    func travelled(_ report: DeviceStateReport) throws -> DeviceStateReport {
        let data = try PropertyListSerialization.data(fromPropertyList: report.rawValue, format: .binary, options: 0)
        let raw = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return try XCTUnwrap(DeviceStateReport(rawValue: raw))
    }

    func testTheReportCarriesThePodsFactsAndNoKeys() throws {
        let watch = try adopt(export(makeState()), localState: watchLocalState)
        XCTAssertEqual(watch.podState?.ltk, ltk, "the controller holding the pod has the key")

        let report = try travelled(watch.stateReport(managerIdentifier: "Omni"))
        let raw = try XCTUnwrap(reportedPod(report))
        let reported = try XCTUnwrap(PodState(rawValue: raw))

        XCTAssertEqual(report.managerIdentifier, "Omni")
        XCTAssertEqual(Set(report.state.keys), [OmniPumpManagerState.reportedPodKey], "the pod alone, none of the manager's settings")
        XCTAssertNil(raw["ltk"], "no long-term key")
        XCTAssertNil(raw["signingKey"])
        XCTAssertNil(raw["bleIdentifier"], "no handle")
        XCTAssertNil(reported.ltk)
        XCTAssertEqual(reported.bleMessageTransportState, BleMessageTransportState(), "no session keys or counters")
        XCTAssertEqual(reported.address, address, "the pod's identity")
        XCTAssertEqual(12.35, try XCTUnwrap(reported.lastInsulinMeasurements).delivered, accuracy: 0.001)
    }

    func testAReportWithoutAPodHasAnEmptyState() throws {
        var state = makeState()
        state.updatePodStateFromPodComms(nil)

        let report = try travelled(state.stateReport(managerIdentifier: "Omni"))

        XCTAssertNil(reportedPod(report))
        XCTAssertTrue(report.state.isEmpty)
    }

    func testSyncKeepsThisControllersKeys() throws {
        var state = makeState()
        state.releaseControl()
        let ours = try XCTUnwrap(state.podState)

        let synced = ours.synced(from: try makeReportedPod(from: state))

        XCTAssertEqual(synced.ltk, ltk, "the report brings none, and this controller's is kept")
        XCTAssertEqual(synced.bleMessageTransportState, ours.bleMessageTransportState)
    }

    func testSyncTakesTheOtherControllersFactsAboutThePod() throws {
        var state = makeState()
        state.releaseControl()
        let ours = try XCTUnwrap(state.podState)

        let synced = ours.synced(from: try makeReportedPod(from: state))

        XCTAssertNotNil(synced.fault, "the fault the other controller read")
        XCTAssertEqual(14.05, try XCTUnwrap(synced.lastInsulinMeasurements).delivered, accuracy: 0.001)
        XCTAssertTrue(synced.sharedWithAnotherController)
    }

    func testSyncKeepsWhatIsThisControllersOwn() throws {
        var pod = makePodState()
        let ownRecord = UnfinalizedDose(doseId: nil, bolusAmount: 0.5, startTime: Date(timeIntervalSinceNow: -600),
                                        scheduledCertainty: .certain, insulinType: .novolog)
        pod.finalizedDoses = [ownRecord]
        var state = makeState(pod: pod)
        state.releaseControl()
        let ours = try XCTUnwrap(state.podState)

        let synced = ours.synced(from: try makeReportedPod(from: state))

        XCTAssertEqual(ours.bleIdentifier, synced.bleIdentifier, "this controller's handle, not the other's")
        XCTAssertEqual(ours.bleMessageTransportState, synced.bleMessageTransportState, "and its own session")
        XCTAssertEqual([ownRecord], synced.finalizedDoses, "its finished records not yet stored, and none of the other's")
    }

    func testSyncBooksNothing() throws {
        var state = makeState()
        state.releaseControl()
        let ours = try XCTUnwrap(state.podState)

        let synced = ours.synced(from: try makeReportedPod(from: state))

        XCTAssertNil(synced.unfinalizedBolus, "this controller's frozen copy is dead")
        XCTAssertNil(synced.unfinalizedTempBasal, "and the other controller's records carry its own")
        XCTAssertTrue(synced.dosesToStore.isEmpty)
    }

    // MARK: - Release and take

    func testReleaseHandsInFlightDosesToTheOtherController() {
        var state = makeState()
        state.releaseControl()

        XCTAssertTrue(state.podConnectionReleased)
        XCTAssertTrue(state.inFlightDosesInheritedAway)
        XCTAssertNotNil(state.podState?.unfinalizedBolus, "kept until take: nothing reports while released")
    }

    func testTakeDropsInFlightCopiesAndResolvesFromThePodsStatus() throws {
        var state = makeState()
        state.releaseControl()
        var pod = try XCTUnwrap(state.podState)
        pod.resolveAfterForeignControl(dropInFlight: state.inFlightDosesInheritedAway)

        XCTAssertNil(pod.unfinalizedBolus, "the frozen copy is dead")
        XCTAssertNil(pod.lastDeliveryStatusReceived, "read before writing")
        XCTAssertTrue(pod.untrackedDeliveryIsForeign)

        // The pod still bolusing (the other controller's bolus) books nothing here.
        pod.updateFromStatusResponse(status(.bolusInProgress, bolusNotDelivered: 0.8))
        XCTAssertNil(pod.unfinalizedBolus)
        XCTAssertTrue(pod.finalizedDoses.isEmpty, "nor is the dropped copy finalized from the frozen view")

        // Once the pod shows no bolus, this controller books its own again.
        pod.updateFromStatusResponse(status(.scheduledBasal))
        XCTAssertFalse(pod.untrackedDeliveryIsForeign)
    }

    /// A controller taking the pod back asks whether the pod is giving a bolus. Its own record has
    /// none (the other controller started it); the pod's status says so, and when it ends.
    func testAfterATakeThePodsStatusSaysWhenAnotherControllersBolusEnds() throws {
        var state = makeState()
        state.releaseControl()
        var pod = try XCTUnwrap(state.podState)
        pod.resolveAfterForeignControl(dropInFlight: state.inFlightDosesInheritedAway)
        XCTAssertNil(pod.reportedBolusEndsAt, "nothing known until the pod is read")

        let readAt = Date()
        pod.updateFromStatusResponse(status(.bolusInProgress, bolusNotDelivered: 0.8), at: readAt)
        XCTAssertNil(pod.unfinalizedBolus, "still not booked as this controller's")
        let endsAt = try XCTUnwrap(pod.reportedBolusEndsAt)
        XCTAssertEqual(endsAt.timeIntervalSince(readAt), 0.8 / Pod.bolusDeliveryRate, accuracy: 0.01, "the pod's own rate")

        pod.updateFromStatusResponse(status(.scheduledBasal))
        XCTAssertNil(pod.reportedBolusEndsAt, "finished")
    }

    func testAReleaseWithNothingInFlightKeepsTheFinishedRecords() throws {
        var pod = makePodState()
        pod.unfinalizedBolus = nil
        pod.finalizedDoses = [UnfinalizedDose(doseId: nil, bolusAmount: 1.0, startTime: Date(timeIntervalSinceNow: -3600),
                                              scheduledCertainty: .certain, insulinType: .novolog)]
        var state = makeState(pod: pod)
        state.releaseControl()
        XCTAssertFalse(state.inFlightDosesInheritedAway)

        pod.resolveAfterForeignControl(dropInFlight: state.inFlightDosesInheritedAway)
        XCTAssertEqual(pod.finalizedDoses.count, 1, "finished doses are still this controller's to report")
    }

    func testTheHandOffFlagsSurviveARelaunch() throws {
        var state = makeState()
        state.releaseControl()
        state.configuredByAnotherController = true
        var pod = try XCTUnwrap(state.podState)
        pod.untrackedDeliveryIsForeign = true
        pod.sharedWithAnotherController = true
        state.updatePodStateFromPodComms(pod)

        let relaunched = try XCTUnwrap(OmniPumpManagerState(rawValue: state.rawValue))
        XCTAssertTrue(relaunched.podConnectionReleased)
        XCTAssertTrue(relaunched.inFlightDosesInheritedAway)
        XCTAssertTrue(relaunched.configuredByAnotherController)
        XCTAssertEqual(relaunched.podState?.untrackedDeliveryIsForeign, true)
        XCTAssertEqual(relaunched.podState?.sharedWithAnotherController, true)
    }

    // MARK: - Session resync

    func testExportingOrAdoptingMarksThePodShared() throws {
        let comms = PodComms(podState: makePodState(), podType: dashType)
        XCTAssertEqual(comms.podState?.sharedWithAnotherController, false)
        comms.markSharedWithAnotherController()
        XCTAssertEqual(comms.podState?.sharedWithAnotherController, true, "this controller handed out a copy")

        let adopted = try adopt(export(makeState()))
        XCTAssertEqual(adopted.podState?.sharedWithAnotherController, true, "this one started from a copy")
    }

    /// A newly started app handshakes before sending on a shared pod: the handshake is where it learns that
    /// the other controller has used the pod. Saved keys still serve a pod never shared, as before.
    func testOnASharedPodANewlyStartedAppHandshakesFirst() {
        var pod = makePodState()
        XCTAssertTrue(pod.savedSessionKeysUsableAtLaunch, "a pod never shared keeps its saved keys")
        pod.sharedWithAnotherController = true
        XCTAssertFalse(pod.savedSessionKeysUsableAtLaunch)
        XCTAssertFalse(pod.sharedFacts.savedSessionKeysUsableAtLaunch, "an exported copy carries no keys")
    }

    /// This controller's command was unconfirmed when another started from its copy. The pod's status
    /// now answers for the other controller's commands, so the command is dropped with nothing booked.
    func testOnASharedPodAResyncDropsTheUnconfirmedCommandAndBooksNothing() {
        var pod = makePodState()
        pod.unfinalizedBolus = nil
        pod.sharedWithAnotherController = true
        pod.unacknowledgedCommand = .program(.bolus(volume: 1.0, automatic: true), 5, Date(), false)
        pod.lastDeliveryStatusReceived = .scheduledBasal

        XCTAssertEqual(pod.resolveAfterSessionResync(), .anotherController)

        XCTAssertNil(pod.unacknowledgedCommand, "nobody can settle it now")
        XCTAssertTrue(makeState(pod: pod).mayReleaseControl, "so it no longer keeps the pod")
        XCTAssertNil(pod.lastDeliveryStatusReceived, "read before writing")
        // The status a matching message number would once have taken as this controller's bolus.
        pod.updateFromStatusResponse(status(.bolusInProgress, bolusNotDelivered: 0.8))
        XCTAssertNil(pod.unfinalizedBolus, "the other controller's bolus is not booked here")
    }

    /// Normal looping: only this controller's own counter, saved late, can be behind, so the pod's
    /// status still settles the command, as before.
    func testOnAPodNeverSharedAResyncChangesNothing() {
        var pod = makePodState()
        pod.lastDeliveryStatusReceived = .scheduledBasal
        let before = pod

        XCTAssertEqual(pod.resolveAfterSessionResync(), .ownCounter)
        XCTAssertEqual(pod, before)
        XCTAssertNotNil(pod.unacknowledgedCommand)
    }

    /// A take after a release, or an adopt, expects one resync, from the other controller's sessions
    /// before it: the command is dropped as before, and sessions go on.
    func testTheResyncATakeExpectsDoesNotStopThisController() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true
        pod.allowSessionsAfterTake(afterRelease: true)

        XCTAssertEqual(pod.resolveAfterSessionResync(), .expected)
        XCTAssertFalse(pod.refusesSessions)
        XCTAssertNil(pod.foreignSessionDetectedAt)
    }

    /// Any other resync on a shared pod: another controller is using it now. This controller stops
    /// and keeps when it found out, for its host.
    func testAResyncNobodyExpectedStopsThisControllerUntilItTakesControl() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true
        let at = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertEqual(pod.resolveAfterSessionResync(at: at), .anotherController)
        XCTAssertTrue(pod.refusesSessions)
        XCTAssertEqual(pod.foreignSessionDetectedAt, at)

        pod.allowSessionsAfterTake(afterRelease: false)
        XCTAssertFalse(pod.refusesSessions, "a take is the host's claim")
        XCTAssertNil(pod.foreignSessionDetectedAt)
        XCTAssertFalse(pod.expectsSessionResync, "this controller never let the pod go: a resync is not expected")
        XCTAssertEqual(pod.resolveAfterSessionResync(), .anotherController, "another controller's next session stops it again")
        XCTAssertTrue(pod.refusesSessions)
    }

    /// A take after this controller let the pod go: the other controller ran it meanwhile, and the
    /// first session may meet its sessions.
    func testATakeAfterAReleaseExpectsOneResync() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true
        pod.allowSessionsAfterTake(afterRelease: true)
        XCTAssertTrue(pod.expectsSessionResync)
        XCTAssertEqual(pod.resolveAfterSessionResync(), .expected)
    }

    /// An adopt's expected resync is not undone by the take that follows it (a watch's Start: adopt,
    /// then take, with no release on this device).
    func testATakeKeepsTheResyncAnAdoptExpects() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true
        pod.expectsSessionResync = true
        pod.allowSessionsAfterTake(afterRelease: false)
        XCTAssertTrue(pod.expectsSessionResync)
    }

    /// The stop survives a relaunch, and the copy handed to another controller carries none of it.
    func testTheStopIsKeptAcrossARelaunchAndNotExported() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        _ = pod.resolveAfterSessionResync(at: at)

        let restored = PodState(rawValue: pod.rawValue)
        XCTAssertEqual(restored?.refusesSessions, true)
        XCTAssertEqual(restored?.foreignSessionDetectedAt, at)

        let exported = pod.sharedFacts
        XCTAssertFalse(exported.refusesSessions)
        XCTAssertNil(exported.foreignSessionDetectedAt)
        XCTAssertFalse(exported.expectsSessionResync)
    }

    /// This controller's own counter, saved late (the app was killed before its host saved the pod
    /// state): the pod's counter is the last one it accepted from this controller. Not another
    /// controller: nothing stops, and the unconfirmed command is still this controller's to settle.
    func testAResyncToTheCounterThePodLastAcceptedFromThisControllerIsItsOwn() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true

        XCTAssertEqual(pod.resolveAfterSessionResync(podSqn: 60, acceptedSqn: 60), .ownCounter)
        XCTAssertFalse(pod.refusesSessions)
        XCTAssertNil(pod.foreignSessionDetectedAt)
        XCTAssertNotNil(pod.unacknowledgedCommand, "still this controller's command")
    }

    /// Another controller's session moves the pod's counter past the last one this controller sent.
    func testAResyncPastTheCounterThePodLastAcceptedIsAnotherController() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true

        XCTAssertEqual(pod.resolveAfterSessionResync(podSqn: 61, acceptedSqn: 60), .anotherController)
        XCTAssertTrue(pod.refusesSessions)
    }

    /// Nothing saved for this pod (a first adopt, or a pod this device never ran): the rule is as before.
    func testWithoutASavedCounterAResyncNobodyExpectedStillStopsThisController() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true

        XCTAssertEqual(pod.resolveAfterSessionResync(podSqn: 61, acceptedSqn: nil), .anotherController)
    }

    /// A take's own counter, saved late, does not use up the one resync the take expects from the
    /// other controller.
    func testAnOwnCounterResyncLeavesTheTakesExpectedResync() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true
        pod.allowSessionsAfterTake(afterRelease: true)

        XCTAssertEqual(pod.resolveAfterSessionResync(podSqn: 60, acceptedSqn: 60), .ownCounter)
        XCTAssertTrue(pod.expectsSessionResync)
        XCTAssertEqual(pod.resolveAfterSessionResync(podSqn: 75, acceptedSqn: 60), .expected)
    }

    /// The accepted counter is kept per pod on this device; another pod's entry is not read.
    func testTheAcceptedCounterIsKeptForOnePodOnly() throws {
        let suite = "DeviceHandoffTests.acceptedEapSqn"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = AcceptedEapSqn(defaults: defaults)
        let pod = makePodState()
        let other = try XCTUnwrap(PodState(rawValue: pod.rawValue.merging(["lotSeq": UInt32(560314)]) { $1 }))

        XCTAssertNil(saved.value(for: pod))
        saved.record(60, for: pod)
        XCTAssertEqual(AcceptedEapSqn(defaults: defaults).value(for: pod), 60, "read back as after a relaunch")
        XCTAssertNil(saved.value(for: other))

        saved.record(5, for: other)
        XCTAssertNil(saved.value(for: pod), "a new pod replaces the entry")
        XCTAssertNil(pod.rawValue["acceptedEapSqn"], "never part of the pod state the host saves or exports")
    }

    /// An adopter expects the one resync its first session may meet.
    func testAnAdopterExpectsOneResync() {
        var pod = makePodState()
        pod.sharedWithAnotherController = true
        let adopted = makeState(pod: pod).adopted(handle: nil)
        XCTAssertEqual(adopted.podState?.expectsSessionResync, true)
    }

    // MARK: - Untracked delivery (stock behaviour unchanged)

    func testAnUntrackedBolusIsStillBookedWhenNoOtherControllerIsInPlay() {
        var pod = makePodState()
        pod.unfinalizedBolus = nil
        pod.updateFromStatusResponse(status(.bolusInProgress, bolusNotDelivered: 1.5))
        XCTAssertEqual(pod.unfinalizedBolus?.units, 1.5)
    }

    // MARK: - Key and handle

    func testTheKeyDecodesWithoutAHandle() throws {
        var raw = makePodState().rawValue
        raw.removeValue(forKey: "bleIdentifier")
        let pod = try XCTUnwrap(PodState(rawValue: raw))
        XCTAssertEqual(pod.ltk, ltk, "dropping the per-device handle must not drop the pod's key")
        XCTAssertNil(pod.bleIdentifier)
    }

    func testTheAdoptersKeyComesThroughAnExportWithNoHandle() throws {
        XCTAssertEqual(try adopt(export(makeState())).podState?.ltk, ltk)
    }

    // MARK: - Whether there is a pod (`hasDevice`)

    func testAPodIsADeviceOnceItsSetupIsCompleteWhateverHasBeenReadFromIt() throws {
        var unread = makePodState()
        unread.lastInsulinMeasurements = nil
        XCTAssertTrue(makeState(pod: unread).hasSetupPod, "a pod whose total has not been read yet is still a pod")
        XCTAssertTrue(makeState(pod: try faulted(code: 0x14)).hasSetupPod, "a faulted pod is still there to deactivate")

        var inSetup = makePodState()
        inSetup.setupProgress = .priming
        XCTAssertFalse(makeState(pod: inSetup).hasSetupPod, "a pod still in setup is not one to hand over")

        var forgotten = makeState()
        forgotten.updatePodStateFromPodComms(nil)
        XCTAssertFalse(forgotten.hasSetupPod)
    }

    // MARK: - Fault text for the host

    func faulted(code: UInt8) throws -> PodState {
        var pod = makePodState()
        let hex = String(format: "020d000000060000%02x000003ff0000000003a20386a0", code)
        pod.fault = try DetailedStatus(encodedData: Data(hexadecimalString: hex)!)
        return pod
    }

    func testTheFaultTextIsTheFaultAlarmsTitle() throws {
        XCTAssertNil(makePodState().localizedFaultDescription, "a working pod has no fault text")
        XCTAssertEqual(try faulted(code: 0x14).localizedFaultDescription, "Occlusion Detected")
        XCTAssertEqual(try faulted(code: 0x18).localizedFaultDescription, "Empty Reservoir")
        XCTAssertEqual(try faulted(code: 0x1C).localizedFaultDescription, "Pod Expired")
        XCTAssertEqual(try faulted(code: 0x8F).localizedFaultDescription, "Critical Pod Fault 143",
                       "the fault code the pod reported")
    }

    func testAFaultWithNoCodeStillHasText() {
        var pod = makePodState()
        pod.setupProgress = .activationTimeout
        XCTAssertEqual(pod.localizedFaultDescription, "Pod Error")
    }

    // MARK: - The fault alert's Deactivate Pod

    func testTheFaultAlertOffersDeactivatePod() throws {
        let fault = try XCTUnwrap(faulted(code: 0x14).fault)
        let alert = OmniPumpManager.podFaultAlert(managerIdentifier: "Omni", fault: fault, repeating: false)

        XCTAssertEqual(alert.identifier.managerIdentifier, "Omni", "the manager's own, so the host finds it as the responder")
        XCTAssertEqual(alert.trigger, .immediate)
        XCTAssertEqual(alert.backgroundContent.title, "Occlusion Detected")
        XCTAssertEqual(alert.backgroundContent.actions.map(\.identifier), ["acknowledge", OmniPumpManager.deactivatePodAlertAction])
        XCTAssertEqual(alert.backgroundContent.actions.last?.label, "Deactivate Pod")
        XCTAssertEqual(alert.backgroundContent.actions.last?.style, .destructive)
        XCTAssertEqual(alert.foregroundContent, alert.backgroundContent)
    }

    func testTheFaultAlertRepeatsUnderItsOwnIdentifierUntilThePodIsForgotten() throws {
        let fault = try XCTUnwrap(faulted(code: 0x14).fault)
        let alert = OmniPumpManager.podFaultAlert(managerIdentifier: "Omni", fault: fault, repeating: false)
        let reminder = OmniPumpManager.podFaultAlert(managerIdentifier: "Omni", fault: fault, repeating: true)

        XCTAssertEqual(reminder.trigger, .repeating(repeatInterval: OmniPumpManager.podFaultAlertRepeatInterval))
        XCTAssertNotEqual(reminder.identifier, alert.identifier, "dismissing the alert leaves the reminder scheduled")
        XCTAssertEqual(reminder.identifier.managerIdentifier, "Omni")
        XCTAssertEqual(reminder.backgroundContent, alert.backgroundContent, "the same words and the same Deactivate Pod")

        // Forgetting the pod retracts all it can have showing or scheduled.
        let failed = OmniPumpManager.podDeactivationFailedAlert(managerIdentifier: "Omni", error: OmniPumpManagerError.noPodPaired)
        XCTAssertEqual(Set(OmniPumpManager.podFaultAlertIdentifiers(managerIdentifier: "Omni", fault: fault)),
                       [alert.identifier, reminder.identifier, failed.identifier])
    }

    func testAFailedDeactivationSaysWhyAndOffersItAgain() {
        let alert = OmniPumpManager.podDeactivationFailedAlert(managerIdentifier: "Omni", error: OmniPumpManagerError.noPodPaired)
        XCTAssertEqual(alert.identifier.managerIdentifier, "Omni")
        XCTAssertEqual(alert.backgroundContent.title, "Pod Not Deactivated")
        XCTAssertEqual(alert.backgroundContent.body, OmniPumpManagerError.noPodPaired.localizedDescription)
        XCTAssertEqual(alert.backgroundContent.actions.map(\.identifier), ["acknowledge", OmniPumpManager.deactivatePodAlertAction])
        XCTAssertEqual(alert.backgroundContent.actions.last?.label, "Try Again")
    }

    // MARK: - One Deactivate Pod at a time

    /// Work that waits until the test lets it end, counting its runs.
    private final class HeldWork {
        let runs = Locked(0)
        private let waiting = Locked<[CheckedContinuation<Void, Never>]>([])
        var error: Error?

        func run() async throws {
            runs.mutate { $0 += 1 }
            await withCheckedContinuation { continuation in waiting.mutate { $0.append(continuation) } }
            if let error { throw error }
        }

        /// Lets a run that has started end; false when none is waiting yet.
        func letEnd() -> Bool {
            var held: [CheckedContinuation<Void, Never>] = []
            waiting.mutate { held = $0; $0 = [] }
            held.forEach { $0.resume() }
            return !held.isEmpty
        }

        func letEndWhenStarted() async {
            while !letEnd() { await Task.yield() }
        }
    }

    func testADeactivationAskedForAgainWhileOneRunsIsTheSameRun() async throws {
        let deactivation = SharedRun()
        let work = HeldWork()

        // The fault alert's Deactivate Pod, then the watch's button while it is still running.
        let first = deactivation.start(work.run)
        let second = deactivation.start(work.run)
        XCTAssertEqual(first, second, "the second request got the run under way")

        await work.letEndWhenStarted()
        try await first.value
        try await second.value
        XCTAssertEqual(work.runs.value, 1, "the pod was deactivated once")
    }

    func testAFailedDeactivationFailsEveryRequestThatWaitedOnIt() async {
        let deactivation = SharedRun()
        let work = HeldWork()
        work.error = OmniPumpManagerError.noPodPaired

        let first = deactivation.start(work.run)
        let second = deactivation.start(work.run)
        await work.letEndWhenStarted()

        for request in [first, second] {
            do {
                try await request.value
                XCTFail("each request hears that the pod was not deactivated")
            } catch {
                XCTAssertEqual(error.localizedDescription, OmniPumpManagerError.noPodPaired.localizedDescription)
            }
        }
        XCTAssertEqual(work.runs.value, 1)
    }

    func testADeactivationAskedForAfterOneEndedRunsAgain() async throws {
        let deactivation = SharedRun()
        let work = HeldWork()
        work.error = OmniPumpManagerError.noPodPaired

        // Try Again, after a failure: a new run, not the ended one.
        let failed = deactivation.start(work.run)
        await work.letEndWhenStarted()
        _ = await failed.result

        work.error = nil
        let again = deactivation.start(work.run)
        XCTAssertNotEqual(again, failed)
        await work.letEndWhenStarted()
        try await again.value
        XCTAssertEqual(work.runs.value, 2)
    }

    // MARK: -

    func status(_ deliveryStatus: DeliveryStatus, bolusNotDelivered: Double = 0) -> StatusResponse {
        StatusResponse(deliveryStatus: deliveryStatus, podProgressStatus: .aboveFiftyUnits, timeActive: .hours(10),
                       reservoirLevel: Pod.reservoirLevelAboveThresholdMagicNumber, insulinDelivered: 13,
                       bolusNotDelivered: bolusNotDelivered, lastProgrammingMessageSeqNum: 5, alerts: AlertSet(slots: []))
    }
}

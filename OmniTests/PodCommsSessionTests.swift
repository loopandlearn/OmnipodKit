//
//  PodCommsSessionTests.swift
//  OmniTests
//
//  From OmniBLE/OmniBLETests/PodCommsSessionTests.swift
//  Created by Pete Schwamb on 3/25/19.
//  Copyright © 2019 Pete Schwamb. All rights reserved.
//

import Foundation

import XCTest
import LoopKit
@testable import OmnipodKit

class MockMessageTransport: MessageTransport {
    var delegate: MessageTransportDelegate?

    var messageNumber: Int

    var responseMessageBlocks = [MessageBlock]()
    var sentMessages = [Message]()

    var address: UInt32

    var sentMessageHandler: ((Message) -> Void)?

    init(address: UInt32, messageNumber: Int) {
        self.address = address
        self.messageNumber = messageNumber
    }

    func sendMessage(_ message: Message) throws -> Message {
        sentMessages.append(message)
        if responseMessageBlocks.isEmpty {
            throw PodCommsError.noResponse
        }
        return Message(address: address, messageBlocks: [responseMessageBlocks.removeFirst()], sequenceNum: messageNumber)
    }

    func addResponse(_ messageBlock: MessageBlock) {
        responseMessageBlocks.append(messageBlock)
    }

    func assertOnSessionQueue() {
        // Do nothing in tests
    }
}

class PodCommsSessionTests: XCTestCase, PodCommsSessionDelegate {

    var lastPodStateUpdate: PodState?

    let address: UInt32 = 521580830
    let fakeLtk = Data(hexadecimalString: "fedcba98765432100123456789abcdef")!
    var mockTransport: MockMessageTransport! = nil
    var podState: PodState! = nil

    override func setUp() {
        mockTransport = MockMessageTransport(address: address, messageNumber: 1)
        podState = PodState(address: address, firmwareVersion: "2.7.0", iFirmwareVersion: "2.7.0", lotNo: 43620, lotSeq: 560313, insulinType: .novolog, podType: dashType, ltk: fakeLtk, bleIdentifier: "0000-0000")
    }

    var podStateUpdates: [PodState] = []

    func podCommsSession(_ podCommsSession: PodCommsSession, didChange state: PodState) {
        lastPodStateUpdate = state
        podStateUpdates.append(state)
    }

    func testSetupUnitsDeliveredIsSetWhenSetupCompletes() throws {
        podState.setupProgress = .cannulaInserting
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        mockTransport.addResponse(StatusResponse(
            deliveryStatus: .scheduledBasal,
            podProgressStatus: .aboveFiftyUnits,
            timeActive: .minutes(60),
            reservoirLevel: Pod.reservoirLevelAboveThresholdMagicNumber,
            insulinDelivered: 2.95,
            bolusNotDelivered: 0,
            lastProgrammingMessageSeqNum: 5,
            alerts: AlertSet(slots: [])))

        try session.checkInsertionCompleted()

        let completed = try XCTUnwrap(podStateUpdates.first { $0.setupProgress == .completed })
        XCTAssertEqual(completed.setupUnitsDelivered, 2.95)
    }

    func testBolusFinishedEarlyOnPodIsMarkedNonMutable() {
         let mockStart = Date()
         podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 4.45, startTime: mockStart, scheduledCertainty: .certain, insulinType: .novolog)
         let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)

         // Simulate a status request a bit before the bolus is expected to finish
         let statusRequestTime = podState.unfinalizedBolus!.finishTime!.addingTimeInterval(-5)
         session.mockCurrentDate = statusRequestTime

         let statusResponse = StatusResponse(
             deliveryStatus: .scheduledBasal,
             podProgressStatus: .aboveFiftyUnits,
             timeActive: .minutes(10),
             reservoirLevel: Pod.reservoirLevelAboveThresholdMagicNumber,
             insulinDelivered: 25,
             bolusNotDelivered: 0,
             lastProgrammingMessageSeqNum: 5,
             alerts: AlertSet(slots: []))

         mockTransport.addResponse(statusResponse)

         let _ = try! session.getStatus()

         XCTAssertEqual(1, lastPodStateUpdate!.finalizedDoses.count)

         let finalizedBolus = lastPodStateUpdate!.finalizedDoses[0]

         XCTAssertTrue(finalizedBolus.isFinished(at: statusRequestTime))
         XCTAssertFalse(finalizedBolus.isMutable(at: statusRequestTime))
     }

    func testFaultSeenAfterScheduledBolusEndRecordsUndeliveredBolus() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        let bolusStart = activatedAt + .minutes(98.5)
        podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 4, startTime: bolusStart, scheduledCertainty: .certain, insulinType: .novolog)
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(105)

        // 0x18 empty reservoir fault at 100 minutes with 1.8 U (36 pulses) of the bolus not delivered
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0000240508001800640000006900001900000000")!)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let bolus = lastPodStateUpdate!.finalizedDoses.first { $0.doseType == .bolus }!
        XCTAssertEqual(2.2, bolus.units, accuracy: 0.01)
        XCTAssertEqual(activatedAt + .minutes(100), bolus.finishTime)
    }

    func testFaultAfterUnacknowledgedCancelSubtractsBolusNotDeliveredOnce() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        let bolusStart = activatedAt + .minutes(98.5)
        podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 4, startTime: bolusStart, scheduledCertainty: .certain, insulinType: .novolog)

        // 0x18 empty reservoir fault at 100 minutes with 1.8 U (36 pulses) of the bolus not delivered
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0000240508001800640000006900001900000000")!)
        let sequence = Int((fault.podInfo as! DetailedStatus).lastProgrammingMessageSeqNum)

        // A bolus cancel the pod received, but whose response was lost
        podState.unacknowledgedCommand = .stopProgram(.all, sequence, activatedAt + .minutes(101))

        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(105)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let bolus = lastPodStateUpdate!.finalizedDoses.first { $0.doseType == .bolus }!
        XCTAssertEqual(2.2, bolus.units, accuracy: 0.01)
        XCTAssertEqual(activatedAt + .minutes(100), bolus.finishTime)
    }

    func testCancelAnsweredWithFaultRecordsUndeliveredBolusOnce() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        podState.setupProgress = .completed
        let bolusStart = activatedAt + .minutes(98.5)
        podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 4, startTime: bolusStart, scheduledCertainty: .certain, insulinType: .novolog)

        // 0x18 empty reservoir fault at 100 minutes with 1.8 U (36 pulses) of the bolus not delivered
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0000240508001800640000006900001900000000")!)

        // The bolus cancel is sent before the bolus's scheduled end, and the pod answers with the fault
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(100.5)
        XCTAssertLessThan(session.mockCurrentDate!, podState.unfinalizedBolus!.finishTime!)
        mockTransport.addResponse(fault)

        guard case .certainFailure = session.cancelDelivery(deliveryType: .all) else {
            return XCTFail("expected the cancel to fail with the fault")
        }

        let state = lastPodStateUpdate!
        XCTAssertNotNil(state.fault)
        XCTAssertNil(state.unacknowledgedCommand)
        let bolus = state.finalizedDoses.first { $0.doseType == .bolus }!
        XCTAssertEqual(2.2, bolus.units, accuracy: 0.01)
        XCTAssertEqual(activatedAt + .minutes(100), bolus.finishTime)
    }

    func testBolusStartedInTheFaultMinuteEndsWhenItsPulsesStopped() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        // A 2 U bolus started 5 s into the fault's minute, so the fault time (minute 100) is before it started
        let bolusStart = activatedAt + .minutes(100) + 5
        podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 2, startTime: bolusStart, scheduledCertainty: .certain, insulinType: .novolog)
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(105)

        // 0x18 fault at 100 minutes with 1.0 U (20 pulses) of the bolus not delivered: 1.0 U went in, 40 s after it started
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0000140508001800640000006900001900000000")!)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let state = lastPodStateUpdate!
        let stoppedAt = bolusStart + 40
        XCTAssertEqual(stoppedAt.timeIntervalSince1970, state.deliveryStoppedAt!.timeIntervalSince1970, accuracy: 0.01)
        let bolus = state.finalizedDoses.first { $0.doseType == .bolus }!
        XCTAssertEqual(1.0, bolus.units, accuracy: 0.01)
        XCTAssertEqual(stoppedAt.timeIntervalSince1970, bolus.finishTime!.timeIntervalSince1970, accuracy: 0.01)
        let suspend = state.finalizedDoses.first { $0.doseType == .suspend }!
        XCTAssertEqual(stoppedAt.timeIntervalSince1970, suspend.startTime.timeIntervalSince1970, accuracy: 0.01)
    }

    func testBolusStoppedPastTheFaultMinuteKeepsItsStopTime() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        // A slow pod clock: the bolus started 50 s into the fault's minute and stopped after that minute
        let bolusStart = activatedAt + .minutes(100) + 50
        podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 2, startTime: bolusStart, scheduledCertainty: .certain, insulinType: .novolog)
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(105)

        // 0x18 fault at 100 minutes with 0.5 U (10 pulses) not delivered: 1.5 U went in, 60 s after it started
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d00000a0508001800640000006900001900000000")!)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let state = lastPodStateUpdate!
        let stoppedAt = bolusStart + 60
        XCTAssertEqual(stoppedAt.timeIntervalSince1970, state.deliveryStoppedAt!.timeIntervalSince1970, accuracy: 0.01)
        let bolus = state.finalizedDoses.first { $0.doseType == .bolus }!
        XCTAssertEqual(1.5, bolus.units, accuracy: 0.001)
        XCTAssertEqual(stoppedAt.timeIntervalSince1970, bolus.finishTime!.timeIntervalSince1970, accuracy: 0.01)
    }

    func testFaultWithoutInterruptedBolusKeepsTheFaultMinute() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        let tempBasalStart = activatedAt + .minutes(90)
        podState.unfinalizedTempBasal = UnfinalizedDose(doseId: nil, tempBasalRate: 1, startTime: tempBasalStart, duration: .minutes(30), isHighTemp: false, automatic: true, scheduledCertainty: .certain, insulinType: .novolog)
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(105)

        // 0x18 fault at 100 minutes, no bolus running
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0000000508001800640000006900001900000000")!)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let state = lastPodStateUpdate!
        let stoppedAt = activatedAt + .minutes(100)
        XCTAssertEqual(stoppedAt, state.deliveryStoppedAt)
        let tempBasal = state.finalizedDoses.first { $0.doseType == .tempBasal }!
        XCTAssertEqual(stoppedAt, tempBasal.finishTime)
    }

    func testFaultMinuteBeforeThePodsLastAnswerStopsDeliveryAtThatAnswer() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        // The pod accepted a temp basal 40 s into the fault's minute, so the fault time (minute 100) is before it started
        let tempBasalStart = activatedAt + .minutes(100) + 40
        let lastAnswer = tempBasalStart + 1
        podState.unfinalizedTempBasal = UnfinalizedDose(doseId: nil, tempBasalRate: 1, startTime: tempBasalStart, duration: .minutes(30), isHighTemp: false, automatic: true, scheduledCertainty: .certain, insulinType: .novolog)
        podState.podTimeUpdated = lastAnswer
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(105)

        // 0x18 fault at 100 minutes, no bolus running
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0000000508001800640000006900001900000000")!)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let state = lastPodStateUpdate!
        XCTAssertEqual(lastAnswer, state.deliveryStoppedAt)
        let tempBasal = state.finalizedDoses.first { $0.doseType == .tempBasal }!
        XCTAssertEqual(lastAnswer, tempBasal.finishTime)
        let suspend = state.finalizedDoses.first { $0.doseType == .suspend }!
        XCTAssertEqual(lastAnswer, suspend.startTime)
        // The suspend is the last record: nothing after it reads as delivery starting again
        XCTAssertGreaterThan(suspend.startTime, tempBasal.startTime)
    }

    func testResetFaultBeforeBolusEndAssumesDeliveryUntilNow() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        let bolusStart = activatedAt + .minutes(100)
        podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 2, startTime: bolusStart, scheduledCertainty: .certain, insulinType: .novolog)
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        let now = bolusStart + 45
        session.mockCurrentDate = now

        /// O5 0x22 reset fault with illegal $07ff bolus not delivered, should decode as 0 with bolus dose limited by end time
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0007ff00000022000003ff000000008800000000")!)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let state = lastPodStateUpdate!
        XCTAssertEqual(now, state.deliveryStoppedAt)
        let bolus = state.finalizedDoses.first { $0.doseType == .bolus }!
        // 45 s is 22.5 pulses, rounded up to 23
        XCTAssertEqual(1.15, bolus.units, accuracy: 0.001)
        XCTAssertEqual(now, bolus.finishTime)
    }

    func testResetFaultAfterBolusEndAssumesFullDelivery() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        let bolusStart = activatedAt + .minutes(100)
        podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 2, startTime: bolusStart, scheduledCertainty: .certain, insulinType: .novolog)
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(105)

        // DASH 0x10 reset fault: no fault time and nothing not delivered
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d00000000000010000003ff000000008800000000")!)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let bolus = lastPodStateUpdate!.finalizedDoses.first { $0.doseType == .bolus }!
        XCTAssertEqual(2, bolus.units, accuracy: 0.001)
        XCTAssertEqual(bolusStart + 80, bolus.finishTime)
    }

    func testPrimeAfterThePodHasMovedOnSendsNoPrime() {
        for progress: PodProgressStatus in [.basalInitialized, .insertingCannula, .aboveFiftyUnits] {
            mockTransport = MockMessageTransport(address: address, messageNumber: 1)
            podState.setupProgress = .settingInitialBasalSchedule
            podState.primeFinishTime = Date().addingTimeInterval(.minutes(-2))
            let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)

            mockTransport.addResponse(StatusResponse(
                deliveryStatus: .scheduledBasal,
                podProgressStatus: progress,
                timeActive: .minutes(5),
                reservoirLevel: Pod.reservoirLevelAboveThresholdMagicNumber,
                insulinDelivered: 2.6,
                bolusNotDelivered: 0,
                lastProgrammingMessageSeqNum: 3,
                alerts: AlertSet(slots: [])))

            XCTAssertEqual(0, try session.prime(), "\(progress)")
            XCTAssertEqual(1, mockTransport.sentMessages.count, "\(progress)")
            XCTAssertEqual(.settingInitialBasalSchedule, lastPodStateUpdate?.setupProgress ?? podState.setupProgress, "\(progress)")
        }
    }

    func testFaultBolusNotDeliveredLargerThanTheBolusCountsItDelivered() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        let bolusStart = activatedAt + .minutes(99.5)
        podState.unfinalizedBolus = UnfinalizedDose(doseId: nil, bolusAmount: 2, startTime: bolusStart, scheduledCertainty: .certain, insulinType: .novolog)
        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(100.5)

        // 0x18 fault at 100 minutes with a $7FF bolus not delivered word, more than the 2 U bolus
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0007ff0508001800640000006900001900000000")!)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let state = lastPodStateUpdate!
        XCTAssertEqual(activatedAt + .minutes(100), state.deliveryStoppedAt)
        let bolus = state.finalizedDoses.first { $0.doseType == .bolus }!
        XCTAssertEqual(2, bolus.units, accuracy: 0.001)
        XCTAssertEqual(activatedAt + .minutes(100), bolus.finishTime)
    }

    func testFaultAfterUnacknowledgedBolusSubtractsBolusNotDelivered() {
        let activatedAt = Date().addingTimeInterval(.hours(-3))
        podState.expiresAt = activatedAt + Pod.nominalPodLife
        podState.setupProgress = .completed

        // 0x18 empty reservoir fault at 100 minutes with 1.8 U (36 pulses) not delivered
        let fault = try! PodInfoResponse(encodedData: Data(hexadecimalString: "0216020d0000240508001800640000006900001900000000")!)
        let sequence = Int((fault.podInfo as! DetailedStatus).lastProgrammingMessageSeqNum)

        // A 4 U bolus the pod received, but whose response was lost
        let bolusStart = activatedAt + .minutes(98.5)
        podState.unacknowledgedCommand = .program(.bolus(volume: 4, automatic: false), sequence, bolusStart)

        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = activatedAt + .minutes(105)
        mockTransport.addResponse(fault)

        XCTAssertThrowsError(try session.getStatus())

        let bolus = lastPodStateUpdate!.finalizedDoses.first { $0.doseType == .bolus }!
        XCTAssertEqual(2.2, bolus.units, accuracy: 0.01)
    }

    private func recoverUnacknowledgedResume(statusSequence: UInt8, commandSequence: Int) throws {
        let suspendedAt = Date().addingTimeInterval(.hours(-1))
        let resumedAt = suspendedAt + .minutes(30)
        podState.setupProgress = .completed
        podState.suspendState = .suspended(suspendedAt)
        let schedule = BasalSchedule(entries: [BasalScheduleEntry(rate: 1, startTime: 0, podType: dashType)])
        podState.unacknowledgedCommand = .program(.basalProgram(schedule: schedule), commandSequence, resumedAt)

        let session = PodCommsSession(podState: podState, transport: mockTransport, delegate: self)
        session.mockCurrentDate = resumedAt + .minutes(5)
        mockTransport.addResponse(StatusResponse(
            deliveryStatus: .scheduledBasal,
            podProgressStatus: .aboveFiftyUnits,
            timeActive: .hours(10),
            reservoirLevel: Pod.reservoirLevelAboveThresholdMagicNumber,
            insulinDelivered: 20,
            bolusNotDelivered: 0,
            lastProgrammingMessageSeqNum: statusSequence,
            alerts: AlertSet(slots: [])))

        _ = try session.getStatus()

        let state = try XCTUnwrap(lastPodStateUpdate)
        XCTAssertNil(state.unacknowledgedCommand)
        XCTAssertFalse(state.isSuspended)
        let resume = try XCTUnwrap(state.finalizedDoses.first { $0.doseType == .resume })
        XCTAssertEqual(resumedAt, resume.startTime)
    }

    func testUnacknowledgedResumeReceivedRecordsResume() throws {
        try recoverUnacknowledgedResume(statusSequence: 7, commandSequence: 7)
    }

    func testUnacknowledgedResumeMatchedByStatusRecordsResume() throws {
        try recoverUnacknowledgedResume(statusSequence: 6, commandSequence: 7)
    }

}

//
//  BlePodComms.swift
//  OmnipodKit
//
//  Based on OmniBLE/PumpManager/PodComms.swift
//  Created by Joe Moran on 4/15/25.
//  Copyright © 2025 LoopKit Authors. All rights reserved.
//

import Foundation
import CoreBluetooth
import LoopKit
import os.log

fileprivate var skipO5AID9 = true // skips the 9th & slightly problematic O5 AID command that isn't even needed

class BlePodComms: PodComms {

    var manager: PeripheralManager? {
        didSet {
            if oldValue !== manager {
                oldValue?.delegate = nil
            }
            manager?.delegate = self
        }
    }

    private var hasLTK: Bool {
        get {
            return (self.podState?.ltk?.count ?? 0) > 0
        }
    }

    private var needsSessionEstablishment: Bool = false

    /// PODLOAN: see AcceptedEapSqn.
    private let acceptedEapSqn = AcceptedEapSqn()

    /// Internal, not private: OmniPumpManager+DeviceHandoff reads `loanBleDiagnostics` off it.
    private(set) var bluetoothManager: BluetoothManager!

    /// Whether a host has asked the pump to provide the BLE heartbeat (see
    /// OmniPumpManager.bleHeartbeatUnsupportedForThisPod).
    var isBLEHeartbeatRequested: Bool { bluetoothManager?.isBLEHeartbeatRequested ?? false }

    override init(podState: PodState?, podType: PodType, myId: UInt32 = 0, podId: UInt32 = 0) {
        super.init(podState: podState, podType: podType, myId: myId, podId: podId)
        // A pod handed over by another controller carries no session keys (PodState.sharedFacts):
        // nothing runs on it until a handshake makes them. PODLOAN: on a shared pod, saved keys wait
        // for a handshake too (PodState.savedSessionKeysUsableAtLaunch).
        if hasLTK, !(podState?.savedSessionKeysUsableAtLaunch ?? false) {
            needsSessionEstablishment = true
        }
        bluetoothManager = BluetoothManager(podType: podType)
        bluetoothManager.connectionDelegate = self
        if podState != nil && myId != 0 {
            bluetoothManager.setUuidPdmId(myId)
        } else {
            bluetoothManager.setUuidPdmId(nil)
        }
        if let podState = podState, let bleIdentifier = podState.bleIdentifier {
            bluetoothManager.connectToDevice(uuidString: bleIdentifier)
        }
    }

    /// Find the pod by its advertised address and adopt the peripheral this device sees. For a
    /// pod this device holds no handle for: CoreBluetooth handles are per device.
    func beginTakeoverSearch(podId: UInt32) {
        bluetoothManager.beginLoanTakeover(podId: podId)
    }

    /// After `delay`, scan for the pod by address if `stillWaiting` still returns the link's
    /// diagnostics (nil: the pod answered or control was released). A later take replaces it.
    func scheduleTakeEscalation(podId: UInt32, after delay: TimeInterval, stillWaiting: @escaping () -> String?) {
        bluetoothManager.scheduleTakeEscalation(podId: podId, after: delay) { [weak self] in
            guard let diagnostics = stillWaiting() else { return false }
            self?.omnipodLogDeviceEvent("take: the pod has not answered after \(Int(delay)) s — scanning for it by address · \(diagnostics)")
            return true
        }
    }

    /// The takeover search adopted the pod as this device's own peripheral: record it as the pod's
    /// handle. The manager's `localState` carries it to the next adopt of this pod.
    func omnipodDidAdoptLoanPod(uuidString: String) {
        log.default("adopted pod bleIdentifier %{public}@", uuidString)
        // Safe to lock: adoption is strictly pre-connect, and every other mutator runs in a session.
        podStateLock.lock()
        let stale = podState?.bleIdentifier
        podState?.bleIdentifier = uuidString
        podStateLock.unlock()
        // A stale handle left in autoConnectIDs would keep the radio scanning for the whole session.
        if let stale = stale, stale != uuidString {
            bluetoothManager.disconnectFromDevice(uuidString: stale)
        }
    }

    /// Stop bidding for the pod's single BLE connection so another controller holds it
    /// uncontested. Pod state, pairing and keys untouched. Reverse: rearmConnection().
    func releaseConnection() {
        // A release that finds no handle drops no link; log which way it went.
        if let bleIdentifier = podState?.bleIdentifier {
            log.default("releaseConnection -> disconnect %{public}@", bleIdentifier)
            bluetoothManager.releaseConnectionForLoan(uuidString: bleIdentifier)
        } else {
            log.default("releaseConnection: no bleIdentifier, no link to drop")
        }
        // An escalation's scan must not outlive the release.
        bluetoothManager.cancelLoanScan()
    }

    /// See PodState.resolveAfterForeignControl. Safe to lock: called only while released, when no
    /// session can run.
    func resolveAfterForeignControl(dropInFlight: Bool) {
        podStateLock.lock()
        podState?.resolveAfterForeignControl(dropInFlight: dropInFlight)
        podStateLock.unlock()
    }

    /// Resume bidding after a release; the session re-establishes on next contact (EAP SQN resync).
    func rearmConnection() {
        if let bleIdentifier = podState?.bleIdentifier {
            bluetoothManager.connectToDevice(uuidString: bleIdentifier)
            // Under connect-on-demand, connectToDevice does not dial a known peripheral, so dial here;
            // not one already connected (a take-back's link): its didConnect would drop the session.
            if BluetoothManager.connectOnDemandEnabled,
               let pm = bluetoothManager.peripheralManager(forIdentifier: bleIdentifier),
               pm.peripheral.state != .connected {
                bluetoothManager.connectOnDemand(pm.peripheral)
            }
        }
    }

    /// A connection queues a status read, which runs after the session that asked for the connection.
    override func afterQueuedSessions(_ block: @escaping () -> Void) {
        guard let manager else {
            block()
            return
        }
        manager.afterQueuedSessions(block)
    }

    override func forgetPod() {
        bluetoothManager.setUuidPdmId(nil)
        if let manager = manager {
            log.default("Removing %{public}@ from auto-connect ids", manager.peripheral)
            bluetoothManager.disconnectFromDevice(uuidString: manager.peripheral.identifier.uuidString)
        }
        manager = nil
        needsSessionEstablishment = false
        super.forgetPod()
    }

    /// Enable/disable and schedule the pump-provided BLE heartbeat (delayed-connect loop). Driven by
    /// OmniPumpManager.setBLEHeartbeatRequest — used only when the CGM can't provide a heartbeat.
    func setHeartbeatRequest(_ request: PumpHeartbeatRequest?) {
        bluetoothManager?.setHeartbeatRequest(request)
    }

    // Removes references to the bluetoothManager to avoid future
    // "Bluetooth use unsupported on this device" errors on the
    // next BlePodComms instantiation and subsequent usage.
    func forgetBluetoothManager() {
        if bluetoothManager != nil {
            bluetoothManager.connectionDelegate = nil
            bluetoothManager = nil
        }
    }

    /// False for a pod handed over by another controller (see BluetoothManager.holdsConnectionBetweenCommands).
    func setHoldsConnectionBetweenCommands(_ holds: Bool) {
        bluetoothManager?.holdsConnectionBetweenCommands = holds
    }

    /// Sets bluetoothManager's podKeepAlive value to drive the pod connection policy.
    func setPodKeepAliveKeepsConnectedInBackground(_ keepConnectedInBackground: Bool) {
        if bluetoothManager != nil {
            print("@@@ setting bluetoothManager.podKeepAliveKeepsConnectedInBackground to \(keepConnectedInBackground)")
            bluetoothManager.podKeepAliveKeepsConnectedInBackground = keepConnectedInBackground
        }
    }

    func connectToNewPod(_ completion: @escaping (Result<Omni, Error>) -> Void) {
        let discoveryStartTime = Date()

        bluetoothManager.discoverPods { error in
            if let error = error {
                completion(.failure(error))
                return
            }
            // The discoverPods completion can run on a caller thread with no active
            // run loop (e.g. a pairing auto-retry from a background queue), where a
            // Timer scheduled on the current thread would never fire and discovery
            // would hang without ever timing out. Always schedule on the main run loop.
            DispatchQueue.main.async {
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
                    let devices = self.bluetoothManager.getConnectedPairingCandidates()

                    if devices.count > 1 {
                        self.log.default("Multiple pods found while scanning")
                        self.bluetoothManager.endPodDiscovery()
                        completion(.failure(PodCommsError.tooManyPodsFound))
                        timer.invalidate()
                        return
                    }

                    let elapsed = Date().timeIntervalSince(discoveryStartTime)

                    // If we've found a pod by 2 seconds, let's go.
                    if elapsed > TimeInterval(seconds: 2) && devices.count > 0 {
                        let targetPod = devices.first!
                        let uuidString = targetPod.manager.peripheral.identifier.uuidString
                        self.log.default("Found pod UUID %{public}@!", uuidString)
                        self.bluetoothManager.connectToDevice(uuidString: uuidString)
                        self.manager = targetPod.manager
                        targetPod.manager.delegate = self
                        self.bluetoothManager.endPodDiscovery()
                        completion(.success(targetPod))
                        timer.invalidate()
                        return
                    }

                    if elapsed > TimeInterval(seconds: 10) {
                        self.log.default("No pods found while scanning")
                        self.bluetoothManager.endPodDiscovery()
                        completion(.failure(PodCommsError.noPodsFound))
                        timer.invalidate()
                    }
                }
            }
        }
        /* NOTREACHED */
    }

    // A specialized send message function for the two pairing pod commands,
    // AssignAddress and SetupPod, which return 2 VersionResponses variations.
    private func bleSendPairMessage(transport: BlePodMessageTransport, message: Message) throws -> VersionResponse {

        // We should already be holding podStateLock during calls to this function, so try() should fail
        assert(!podStateLock.try(), "\(#function) should be invoked while holding podStateLock")

        defer {
            if self.podState != nil {
                log.debug("bleSendPairMessage saving current message transport state %{public}@", transport.state.inlineDescription)
                self.podState!.bleMessageTransportState = BleMessageTransportState(ck: transport.ck, noncePrefix: transport.noncePrefix, msgSeq: transport.msgSeq, nonceSeq: transport.nonceSeq, messageNumber: transport.messageNumber)
            }
        }

        log.debug("bleSendPairMessage: attempting to use transport state %{public}@ to send message %{public}@",
            transport.state.inlineDescription, String(describing: message))
        let podMessageResponse = try transport.sendMessage(message)

        if let fault = podMessageResponse.fault {
            log.error("bleSendPairMessage pod fault: %{public}@", String(describing: fault))
            if let podState = self.podState, podState.fault == nil {
                self.podState!.fault = fault
            }
            throw PodCommsError.podFault(fault: fault)
        }

        // Got an error response which could be a result of sending a duplicate
        // SetupPod command on a pairing retry if the response wasn't seen.
        if let errorResponse = podMessageResponse.messageBlocks[0] as? ErrorResponse {
            switch errorResponse.errorResponseType {
            case .nonretryableError(let errorCode, let faultEventCode, let podProgress):
                log.error("@@@ Pairing command error: code %u, %{public}@, pod progress %{public}@", errorCode, String(describing: faultEventCode), String(describing: podProgress))
                if podState != nil, podState!.setupProgress != .podPaired {
                    log.info("@@@ bleSendPairMessage: setting podPaired to avoid duplicate SetupPod command attempts")
                    podState!.setupProgress = .podPaired
                }
            default:
                break
            }
        }

        guard let versionResponse = podMessageResponse.messageBlocks[0] as? VersionResponse else {
            log.error("bleSendPairMessage unexpected response: %{public}@", String(describing: podMessageResponse))
            let responseType = podMessageResponse.messageBlocks[0].blockType
            throw PodCommsError.unexpectedResponse(response: responseType)
        }

        log.debug("bleSendPairMessage: returning versionResponse %@", String(describing: versionResponse))
        return versionResponse
    }

    // Handles negotiating the LTK (if needed), establishing the session and transport,
    // running the AssignVesion command, and then creating the PodState for the pod.
    private func pairPod(insulinType: InsulinType, acceptingNonInsuletCertificate: Bool) throws {
        // We should already be holding podStateLock during calls to this function, so try() should fail
        assert(!podStateLock.try(), "\(#function) should be invoked while holding podStateLock")

        guard let manager = manager else { throw PodCommsError.podNotConnected }

        let ids: Ids
        let response: PairResult
        let ltk: Data
        let eapSeq: Int
        let signingKey: Data?

        ids = Ids(myId: self.myId, podId: self.podId)
        log.bleDebug("@@@ Calling LKExchanger for myId 0x%x podId 0x%x", ids.myIdAddr, ids.podIdAddr)
        switch podType {
        case dashType:
            let dashLTKExchanger = DashLTKExchanger(manager: manager, ids: ids)
            response = try dashLTKExchanger.negotiateLTK()
            ltk = response.ltk
            signingKey = nil
        case omnipod5Type:
            if acceptingNonInsuletCertificate {
                log.default("User chose to pair with a pod whose certificate is not Insulet's")
            }
            let o5LTKExchanger = try O5LTKExchanger(manager: manager, ids: ids, acceptsNonInsuletCertificate: acceptingNonInsuletCertificate)
            response = try o5LTKExchanger.o5negotiateLTK()
            ltk = response.ltk
            signingKey = try? O5CertificateStore(controllerId: myId).signingKey.rawRepresentation
        default:
            throw OmniPumpManagerError.podTypeNotConfigured
        }
        eapSeq = 1

        guard podId == response.address else {
            log.error("@@@ podId 0x%x doesn't match response value!: %{public}@", podId, String(describing: response))
            throw PodCommsError.invalidAddress(address: response.address, expectedAddress: podId)
        }

        log.info("Establish an Eap Session")
        let msgSeq = Int(response.msgSeq)
        guard let bleMessageTransportState = try establishSession(on: manager, ltk: ltk, eapSeq: eapSeq, msgSeq: msgSeq) else {
            log.error("@@@ pairPod: failed to establish session!")
            throw PodCommsError.noPodPaired
        }

        log.info("LTK and encrypted transport now ready, messageTransportState: %{public}@", bleMessageTransportState.inlineDescription)

        // If we get here, we have the LTK all set up and we should be able use encrypted pod messages
        let transport = BlePodMessageTransport(manager: manager, myId: myId, podId: podId, state: bleMessageTransportState, signingKey: signingKey)
        transport.messageLogger = messageLogger

        // This command doesn't actually assign the address (podId) any more for
        // BLE pod types as this is done earlier when the LTK was being negotiated.
        // For BLE pods this command is still required, albiet using 0xffffffff for the
        // address while for Eros pods this command actually sets the 0x1f0xxxxx pod ID.
        let assignAddress = AssignAddressCommand(address: 0xffffffff)
        let message = Message(address: 0xffffffff, messageBlocks: [assignAddress], sequenceNum: transport.messageNumber)

        let versionResponse = try bleSendPairMessage(transport: transport, message: message)

        // Now create the real PodState using the current transport state and the versionResponse info
        log.bleDebug("@@@ pairPod: creating PodState for versionResponse %{public}@ and transport state %{public}@", String(describing: versionResponse), transport.state.inlineDescription)

        self.podState = PodState(
            address: podId,
            firmwareVersion: String(describing: versionResponse.firmwareVersion),
            iFirmwareVersion: String(describing: versionResponse.iFirmwareVersion),
            lotNo: versionResponse.lot,
            lotSeq: versionResponse.tid,
            insulinType: insulinType,
            podType: versionResponse.podType,
            bleMessageTransportState: transport.state,
            ltk: ltk,
            bleIdentifier: manager.peripheral.identifier.uuidString,
            signingKey: signingKey,
            podAuthenticity: versionResponse.podType.isO5 ? response.podAuthenticity : nil,
        )
        // Pairing established this connection's session.
        needsSessionEstablishment = false

        // podState setupProgress state should be addressAssigned

        // After the SetupPod command has been run and the pod is finished pairing,
        // O5 pods changes its service advertisement to use the pdm id in its uuid.
        bluetoothManager.setUuidPdmId(myId)

        // Now that we have podState, check for an activation timeout condition that can be noted in setupProgress
        guard versionResponse.podProgressStatus != .activationTimeExceeded else {
            // The 2 hour window for the initial pairing has expired
            self.podState?.setupProgress = .activationTimeout
            throw PodCommsError.activationTimeExceeded
        }

        log.bleDebug("@@@ pairPod: podState transport state is %{public}@", self.podState!.bleMessageTransportState.inlineDescription)
    }

    private func establishSession(on manager: PeripheralManager, ltk: Data, eapSeq: Int, msgSeq: Int = 1) throws -> BleMessageTransportState? {
        // We should already be holding podStateLock during calls to this function, so try() should fail
        assert(!podStateLock.try(), "\(#function) should be invoked while holding podStateLock")

        // PRIMARY mode (controller initiates challenge).
        // SECONDARY mode was tested for O5 post-pairing reconnections (tests #24, #25)
        // but the pod never initiates an EAP-AKA challenge — it expects PRIMARY always.
        let sessionMode: SessionKeyMode = .PRIMARY
        let eapAkaExchanger = try SessionEstablisher(manager: manager, ltk: ltk, eapSqn: eapSeq, myId: myId, podId: podId, msgSeq: msgSeq, podType: podType, mode: sessionMode)

        let result = try eapAkaExchanger.negotiateSessionKeys()

        switch result {
        case .SessionNegotiationResynchronization(let keys):
            log.bleDebug("@@@ Received EAP SQN resynchronization: %@", keys.synchronizedEapSqn.data.hexadecimalString)
            if podState != nil {
                let podSqn = try keys.synchronizedEapSqn.toInt()
                log.bleDebug("@@@ Updating EAP SQN to: %d", podSqn)
                podState!.bleMessageTransportState.eapSeq = podSqn
                // Any resync counts: after a single foreign session the pod's counter equals the one just sent.
                let pending = podState!.unacknowledgedCommand
                let dropped = pending.map { " · unconfirmed \($0) dropped, nothing booked" } ?? ""
                // PODLOAN: a counter the pod already accepted from this controller is its own, saved late.
                switch podState!.resolveAfterSessionResync(podSqn: podSqn, acceptedSqn: acceptedEapSqn.value(for: podState!)) {
                case .ownCounter:
                    if podState!.sharedWithAnotherController {
                        omnipodLogDeviceEvent("[trust] EAP SQN RESYNC — pod=\(podSqn) ours=\(eapSeq): this controller's own sessions, saved late [sqn-resync]")
                    }
                case .expected:
                    omnipodLogDeviceEvent("[trust] EAP SQN RESYNC — pod=\(podSqn) ours=\(eapSeq): the other controller's sessions before this take [sqn-resync]\(dropped)")
                case .anotherController:
                    // No second handshake: this controller leaves the pod's counter where the other one has it.
                    omnipodLogDeviceEvent("[trust] EAP SQN RESYNC — pod=\(podSqn) ours=\(eapSeq): another controller has used this pod; sending nothing until control is taken again [sqn-resync]\(dropped)")
                    throw PodCommsError.podUsedByAnotherController
                }
            }
            return nil
        case .SessionKeys(let keys):
            log.bleDebug("@@@ Session Established, msgSequenceNumber: %{public}@", String(keys.msgSequenceNumber))
            //log.bleDebug("@@@ CK: %{public}@", keys.ck.hexadecimalString)
            //log.bleDebug("@@@ NoncePrefix: %{public}@", keys.nonce.prefix.hexadecimalString)

            // The O5 app seems to set the Omnipod message # to 0 at the start of a new EAP-AKA
            // session while OmniBLE tries to use the next sequential Omnipod message number.
            // OmnipodKit handles both like OmniBLE and trys to keep seqential message numbering.
            let omnipodMessageNumber = podState?.bleMessageTransportState.messageNumber ?? 0
            let transportState = BleMessageTransportState(
                ck: keys.ck,
                noncePrefix: keys.nonce.prefix,
                eapSeq: eapSeq,
                msgSeq: keys.msgSequenceNumber,
                messageNumber: omnipodMessageNumber
            )

            if podState != nil {
                log.bleDebug("@@@ Setting podState transport state to %{public}@", transportState.inlineDescription)
                podState!.bleMessageTransportState = transportState
                podState!.expectsSessionResync = false
                // PODLOAN: saved at once, so a late save of the pod state is not taken for another controller.
                if podState!.sharedWithAnotherController {
                    acceptedEapSqn.record(eapSeq, for: podState!)
                }
            } else {
                log.bleDebug("@@@ Used keys %{public}@ to create transport state %{public}@", String(describing: keys), transportState.inlineDescription)
            }
            return transportState
        }
    }

    private func establishNewSession(on manager: PeripheralManager) throws {
        // We should already be holding podStateLock during calls to this function, so try() should fail
        assert(!podStateLock.try(), "\(#function) should be invoked while holding podStateLock")

        guard let ltk = podState?.ltk else {
            throw PodCommsError.noPodPaired
        }

        let mts = try establishSession(on: manager, ltk: ltk, eapSeq: podState!.incrementEapSeq())
        if mts == nil {
            let mts = try establishSession(on: manager, ltk: ltk, eapSeq: podState!.incrementEapSeq())
            if mts == nil {
                throw PodCommsError.diagnosticMessage(str: "Received resynchronization SQN for the second time")
            }
        }
        needsSessionEstablishment = false
    }

    /// Handles executing the required O5 AID setup commands and updates the podState's transport state as needed.
    /// To be call for an O5 only after pairPod() sucessfully creates a podState and before setupPod() is called.
    private func handleO5Setup() throws {
        // The AssignAddress command successfully run in pairPod() creates podState
        assert(podState != nil, "handleO5Setup() called with no podState")

        // Only to be run for an O5 pod and before the SetupPod command has been run
        guard podType.isO5 && podState!.setupProgress.isPaired == false else {
            return
        }

        guard let manager = manager else { throw PodCommsError.podNotConnected }

        let transport = BlePodMessageTransport(manager: manager, myId: myId, podId: podId, state: podState!.bleMessageTransportState, signingKey: podState?.signingKey)
        transport.messageLogger = messageLogger

        defer {
            log.bleDebug("@@@ handleO5Setup(): saving current message transport state %{public}@", transport.state.inlineDescription)
            podState!.bleMessageTransportState = BleMessageTransportState(ck: transport.ck, noncePrefix: transport.noncePrefix, msgSeq: transport.msgSeq, nonceSeq: transport.nonceSeq, messageNumber: transport.messageNumber)
        }

        // Perform the needed O5 AID setup commands
        log.info("@@@ Sending O5 AID setup commands")
        try o5SendAidSetupCommands(transport: transport)
        log.info("@@@ O5 AID setup complete")

        // The podState's bleMessageTransportState will be updated when the above defer block is executed.
    }

    // MARK: - O5 Specific AID Setup commands

    /// Sends the O5-specific AID setup commands between GetStatus and SetupPod.
    ///
    /// These 9 command exchanges use an ASCII key-value protocol (SET+GET, GET-only, Extended SET)
    /// wrapped in SLPE, sent through the encrypted Type 1 transport.
    ///
    /// Command sequence:
    ///   1. UtcCommand — SE255.2=[unix_timestamp]
    ///   2. TdiCommand — S3.2=0003000E00,G3.2
    ///   3. TargetBgProfileCommand — S3.1=00c0[48 x 4-byte targets],G3.1
    ///   4. DiaCommand — S3.9=8,G3.9
    ///   5. EgvCommand — S3.7=3670015,G3.7
    ///   6-8. AlgorithmInsulinHistoryCommand x3 — SE2.1=00a8[168 bytes zeros]
    ///   9. [not needed] AidPodStatusCommand — G3.11 (majorVersion less than 7), else UnifiedAidPodStatusCommand — G3.12
    private func o5SendAidSetupCommands(transport: BlePodMessageTransport) throws {

        // Command 1: UTC time
        log.bleDebug("@@@ O5 AID [1/9]: UtcCommand — setting pod UTC time")
        do {
            let (payload, prefix) = O5AidCommands.UtcCommand.payload()
            let response = try transport.sendO5AidCommand(payload, responsePrefix: prefix)
            let responseStr = String(data: response, encoding: .utf8) ?? response.hexadecimalString
            log.bleDebug("@@@ O5 AID [1/9]: UtcCommand response: %{public}@", responseStr)
        } catch {
            log.error("@@@ O5 AID [1/9]: UtcCommand failed: %{public}@", String(describing: error))
            throw error
        }

        // Command 2: TDI (Therapy Delivery Information)
        log.bleDebug("@@@ O5 AID [2/9]: TdiCommand — setting therapy delivery info")
        do {
            let (payload, prefix) = O5AidCommands.TdiCommand.payload()
            let response = try transport.sendO5AidCommand(payload, responsePrefix: prefix)
            let responseStr = String(data: response, encoding: .utf8) ?? response.hexadecimalString
            log.bleDebug("@@@ O5 AID [2/9]: TdiCommand response: %{public}@", responseStr)
        } catch {
            log.error("@@@ O5 AID [2/9]: TdiCommand failed: %{public}@", String(describing: error))
            throw error
        }

        // Command 3: Target BG Profile (48 half-hour targets, all 110 mg/dL)
        log.bleDebug("@@@ O5 AID [3/9]: TargetBgProfileCommand — setting 48 half-hour BG targets (all 110 mg/dL)")
        do {
            let (payload, prefix) = O5AidCommands.TargetBgProfileCommand.payload()
            let response = try transport.sendO5AidCommand(payload, responsePrefix: prefix)
            log.bleDebug("@@@ O5 AID [3/9]: TargetBgProfileCommand response: %{public}d bytes", response.count)
        } catch {
            log.error("@@@ O5 AID [3/9]: TargetBgProfileCommand failed: %{public}@", String(describing: error))
            throw error
        }

        // Command 4: DIA (Duration of Insulin Action)
        log.bleDebug("@@@ O5 AID [4/9]: DiaCommand — setting DIA=8")
        do {
            let (payload, prefix) = O5AidCommands.DiaCommand.payload()
            let response = try transport.sendO5AidCommand(payload, responsePrefix: prefix)
            let responseStr = String(data: response, encoding: .utf8) ?? response.hexadecimalString
            log.bleDebug("@@@ O5 AID [4/9]: DiaCommand response: %{public}@", responseStr)
        } catch {
            log.error("@@@ O5 AID [4/9]: DiaCommand failed: %{public}@", String(describing: error))
            throw error
        }

        // Command 5: EGV (Estimated Glucose Value config)
        log.bleDebug("@@@ O5 AID [5/9]: EgvCommand — setting EGV config=3670015")
        do {
            let (payload, prefix) = O5AidCommands.EgvCommand.payload()
            let response = try transport.sendO5AidCommand(payload, responsePrefix: prefix)
            let responseStr = String(data: response, encoding: .utf8) ?? response.hexadecimalString
            log.bleDebug("@@@ O5 AID [5/9]: EgvCommand response: %{public}@", responseStr)
        } catch {
            log.error("@@@ O5 AID [5/9]: EgvCommand failed: %{public}@", String(describing: error))
            throw error
        }

        // Commands 6-8: Algorithm Insulin History (3 batches of 24 zero records)
        for batch in 1...3 {
            log.bleDebug("@@@ O5 AID [%{public}d/9]: AlgorithmInsulinHistoryCommand batch %{public}d/3", batch + 5, batch)
            do {
                let (payload, prefix) = O5AidCommands.AlgorithmInsulinHistoryCommand.payload()
                let response = try transport.sendO5AidCommand(payload, responsePrefix: prefix)
                let responseStr = String(data: response, encoding: .utf8) ?? response.hexadecimalString
                log.bleDebug("@@@ O5 AID [%{public}d/9]: AlgorithmInsulinHistory batch %{public}d/3 response: %{public}@",
                             batch + 5, batch, responseStr)
            } catch {
                log.error("@@@ O5 AID [%{public}d/9]: AlgorithmInsulinHistory batch %{public}d/3 failed: %{public}@",
                              batch + 5, batch, String(describing: error))
                throw error
            }
        }

        // Command 9: AID Pod Status query (generation-specific).
        // Hasn't been required to be run in every versions tested,
        // so OK to just skip this command if majorVersion not available.
        let majorVersion = parseMajorVersion(from: podState!.firmwareVersion)
        if skipO5AID9 || majorVersion == nil {
            log.bleDebug("@@@ O5 AID [9/9]: skipping Pod Status query...")
        } else {
            do {
                let useGen1AidPodStatus = o5PodIsV1(majorVersion: majorVersion!)
                if useGen1AidPodStatus {
                    let (payload, prefix) = O5AidCommands.AidPodStatusCommand.payload()
                    let response = try transport.sendO5AidCommand(payload, responsePrefix: prefix)
                    log.bleDebug("@@@ O5 AID [9/9]: AidPodStatusCommand (G3.11) response: %d bytes — %{public}@",
                             response.count, response.hexadecimalString)
                } else {
                    let (payload, prefix) = O5AidCommands.UnifiedAidPodStatusCommand.payload()
                    let response = try transport.sendO5AidCommand(payload, responsePrefix: prefix)
                    log.bleDebug("@@@ O5 AID [9/9]: UnifiedAidPodStatusCommand (G3.12) response: %d bytes — %{public}@",
                             response.count, response.hexadecimalString)
                }
            } catch {
                log.error("@@@ O5 AID [9/9]: AID Pod Status command failed: %{public}@", String(describing: error))
                throw error
            }
        }
    }

    private func parseMajorVersion(from firmwareVersion: String) -> Int? {
        return firmwareVersion
            .split(separator: ".", omittingEmptySubsequences: true)
            .first
            .flatMap { Int($0) }
    }

    private func o5PodIsV1(majorVersion: Int) -> Bool {
        return majorVersion < 7
    }

    // Send the SetupPod command to finalize the pairing and
    // verify values returned to that ensure pod is compatible.
    private func setupPod(timeZone: TimeZone) throws {
        guard let manager = manager else { throw PodCommsError.podNotConnected }

        // We should already be holding podStateLock during calls to this function, so try() should fail
        assert(!podStateLock.try(), "\(#function) should be invoked while holding podStateLock")
        assert(podState != nil, "setupPod called with no podState!")

        let transport = BlePodMessageTransport(manager: manager, myId: myId, podId: podId, state: podState!.bleMessageTransportState, signingKey: podState!.signingKey)
        transport.messageLogger = messageLogger

        log.bleDebug("setupPod() starting transport state %{public}@", transport.state.inlineDescription)

        let dateComponents = SetupPodCommand.dateComponents(date: Date(), timeZone: timeZone)
        let setupPod = SetupPodCommand(address: podState!.address, dateComponents: dateComponents, lot: UInt32(podState!.lotNo), tid: podState!.lotSeq)

        let message = Message(address: 0xffffffff, messageBlocks: [setupPod], sequenceNum: transport.messageNumber)

        log.debug("setupPod: calling bleSendPairMessage using transport state %{public}@ for message %{public}@",
            transport.state.inlineDescription, String(describing: message))
        let versionResponse = try bleSendPairMessage(transport: transport, message: message)

        // Check for activation timeout condition
        guard versionResponse.podProgressStatus != .activationTimeExceeded else {
            // The 2 hour window for the initial pairing has expired
            self.podState!.setupProgress = .activationTimeout
            throw PodCommsError.activationTimeExceeded
        }

        // Verify that the fundemental pod constants returned match the expected constant values in the Pod struct.
        // To actually be able to handle different fundemental values in Loop things would need to be reworked to save
        // these values in some persistent PodState and then make sure that everything properly works using these values.
        var errorStrings: [String] = []
        if versionResponse.podType.rawValue != self.podType.rawValue {
            errorStrings.append(String(format: "Pod reported product ID %d doesn't match expected %d", versionResponse.podType.rawValue, self.podType.rawValue))
        }
        if let pulseSize = versionResponse.pulseSize, pulseSize != Pod.pulseSize  {
            errorStrings.append(String(format: "Pod reported pulse size of %.3fU different than expected %.3fU", pulseSize, Pod.pulseSize))
        }
        if let secondsPerBolusPulse = versionResponse.secondsPerBolusPulse, secondsPerBolusPulse != Pod.secondsPerBolusPulse  {
            errorStrings.append(String(format: "Pod reported seconds per pulse rate of %.1f different than expected %.1f", secondsPerBolusPulse, Pod.secondsPerBolusPulse))
        }
        if let secondsPerPrimePulse = versionResponse.secondsPerPrimePulse, secondsPerPrimePulse != Pod.secondsPerPrimePulse  {
            errorStrings.append(String(format: "Pod reported seconds per prime pulse rate of %.1f different than expected %.1f", secondsPerPrimePulse, Pod.secondsPerPrimePulse))
        }
        if let primeUnits = versionResponse.primeUnits, primeUnits != Pod.primeUnits {
            errorStrings.append(String(format: "Pod reported prime bolus of %.2fU different than expected %.2fU", primeUnits, Pod.primeUnits))
        }
        if let cannulaInsertionUnits = versionResponse.cannulaInsertionUnits, Pod.cannulaInsertionUnits != cannulaInsertionUnits {
            errorStrings.append(String(format: "Pod reported cannula insertion bolus of %.2fU different than expected %.2fU", cannulaInsertionUnits, Pod.cannulaInsertionUnits))
        }
        if let serviceDuration = versionResponse.serviceDuration {
            if serviceDuration < Pod.serviceDuration {
                errorStrings.append(String(format: "Pod reported service duration of %.0f hours shorter than expected %.0f", serviceDuration.hours, Pod.serviceDuration.hours))
            } else if serviceDuration > Pod.serviceDuration {
                log.info("Pod reported service duration of %.0f hours limited to expected %.0f", serviceDuration.hours, Pod.serviceDuration.hours)
            }
        }

        let errMess = errorStrings.joined(separator: ".\n")
        if errMess.isEmpty == false {
            log.error("%{public}@", errMess)
            podState!.setupProgress = .podIncompatible
            throw PodCommsError.podIncompatible(str: errMess)
        }

        // Update setupProgress to podPaired if needed to mark that setupPod() shouldn't be called again.
        if versionResponse.podProgressStatus == .pairingCompleted && podState!.setupProgress.isPaired == false {
            log.info("Version Response %{public}@ indicates pod pairing is now complete", String(describing: versionResponse))
            podState!.setupProgress = .podPaired
        }
    }

    func blePairAndSetupPod(
        timeZone: TimeZone,
        insulinType: InsulinType,
        acceptingNonInsuletCertificate: Bool = false,
        messageLogger: MessageLogger?,
        _ block: @escaping (_ result: SessionRunResult) -> Void
    ) {
        guard let manager = manager else {
            // no available BLE pump to communicate with
            block(.failure(PodCommsError.noResponse))
            return
        }

        log.info("@@@ Attempting to pair and setup pod using myId 0x%X and podId 0x%X", myId, podId)

        manager.runSession(withName: "Pair and setup pod") { [weak self] in
            do {
                guard let self = self else { fatalError() }

                // Synchronize access to podState
                podStateLock.lock()
                defer {
                    podStateLock.unlock()
                }

                if !hasLTK {
                    // Fresh pod: full pairing sequence (HELLO + LTK + EAP-AKA)
                    try manager.sendHello(myId: myId)
                    try manager.enableNotifications() // Seemingly this cannot be done before the hello command, or the pod disconnects
                    try pairPod(insulinType: insulinType, acceptingNonInsuletCertificate: acceptingNonInsuletCertificate)
                } else if !needsSessionEstablishment,
                          let ck = podState?.bleMessageTransportState.ck,
                          !ck.isEmpty {
                    // Already paired with active session (completeConfiguration already ran).
                    // Skip HELLO + EAP-AKA to avoid double-session disconnect.
                    log.info("@@@ Session already established by completeConfiguration, skipping HELLO + EAP-AKA")
                } else {
                    // Paired but no active session: re-establish
                    try manager.sendHello(myId: myId)
                    try manager.enableNotifications()
                    try establishNewSession(on: manager)
                }

                guard podState != nil else {
                    block(.failure(PodCommsError.noPodPaired))
                    return
                }

                // The O5 specific AID setup commands must be done
                // after the AssignAddress command is run in pairPod()
                // and before the SetupPod command is run in setupPod().
                if podType.isO5 && podState!.setupProgress.isPaired == false {
                    try handleO5Setup()
                }

                if podState!.setupProgress.isPaired == false {
                    // Haven't successfully run setupPod(), do it now
                    try setupPod(timeZone: timeZone)
                }

                guard podState!.setupProgress.isPaired else {
                    log.error("@@@ Unexpected podStatus setupProgress value of %{public}@", String(describing: podState!.setupProgress))
                    throw PodCommsError.invalidData
                }

                // Now create the pod comms session to be returned for the post-pairing commands
                let transport = BlePodMessageTransport(manager: manager, myId: myId, podId: podId, state: podState!.bleMessageTransportState, signingKey: podState!.signingKey)
                transport.messageLogger = messageLogger

                let podSession = PodCommsSession(podState: podState!, transport: transport, delegate: self)

                block(.success(session: podSession))
            } catch let error as PodCommsError {
                if case .podCertificateNotGenuine = error {
                    // Hang up so that pairing again starts over on a new connection.
                    self?.bluetoothManager.disconnectFromDevice(uuidString: manager.peripheral.identifier.uuidString)
                }
                block(.failure(error))
            } catch {
                block(.failure(PodCommsError.commsError(error: error)))
            }
        }
    }

    func bleRunSession(withName name: String, _ block: @escaping (_ result: SessionRunResult) -> Void) {

        // Another controller has used the pod: nothing is sent, and the pod is not dialled, until the
        // host takes control again.
        if podState?.refusesSessions == true {
            log.default("Session '%{public}@' refused: another controller has used the pod", name)
            block(.failure(PodCommsError.podUsedByAnotherController))
            return
        }

        // In connect-on-demand mode the pod is normally disconnected, and self.manager (set only in
        // omnipodPeripheralDidConnect / on restore) is nil on a fresh launch — nothing has connected
        // yet. Adopt the pod's PeripheralManager from the device list (it exists while disconnected)
        // so configureAndRun can bootstrap the first on-demand connect. Without this, every command
        // failed with podNotConnected and the connect could never start.
        // A re-adopt replaces the device entry and didConnect goes to the new PeripheralManager, so a
        // session on the old one would wait out its full connect timeout. Use the registered one.
        if let held = manager, let bleId = podState?.bleIdentifier,
           let registered = bluetoothManager.peripheralManager(forIdentifier: bleId),
           registered !== held {
            log.default("[connectOnDemand] held PeripheralManager superseded by a re-adopt — switching to the registered one")
            omnipodLogDeviceEvent("[connectOnDemand] ** STALE PeripheralManager ** (superseded by re-adopt) — switching before the session runs")
            manager = registered
        }
        // PODLOAN: a handle let go of for a loan never sends again; look the pod up afresh.
        if manager?.isRetiredForLoan == true {
            manager = nil
        }
        if manager == nil, BluetoothManager.connectOnDemandEnabled, let bleId = podState?.bleIdentifier {
            self.manager = bluetoothManager.peripheralManager(forIdentifier: bleId)
            if self.manager == nil {
                // A first read can beat the poweredOn recovery of the device entry; retrieve it now.
                bluetoothManager.connectToDevice(uuidString: bleId)
                self.manager = bluetoothManager.peripheralManager(forIdentifier: bleId)
            }
            if self.manager != nil {
                log.default("[connectOnDemand] adopted PeripheralManager for %{public}@ while disconnected", bleId)
            }
        }

        guard let manager = manager else {
            log.default("[connectOnDemand] no PeripheralManager for pod yet (not discovered) — podNotConnected")
            block(.failure(PodCommsError.podNotConnected))
            return
        }
        // In connect-on-demand mode the pod is normally disconnected; manager.runSession ->
        // configureAndRun connects on demand before the session block runs. Only require an existing
        // connection here in the classic "held connected" mode.
        if !BluetoothManager.connectOnDemandEnabled, manager.peripheral.state != .connected {
            block(.failure(PodCommsError.podNotConnected))
            return
        }

        manager.runSession(withName: name) { () in

            // Synchronize access to podState
            self.podStateLock.lock()
            defer {
                self.podStateLock.unlock()
            }

            guard self.podState != nil else {
                block(.failure(PodCommsError.noPodPaired))
                return
            }

            guard self.podState?.refusesSessions != true else {
                block(.failure(PodCommsError.podUsedByAnotherController))
                return
            }

            guard !(self.hasLTK && self.needsSessionEstablishment) else {
                self.log.error("Session '%{public}@' refused: no session established on this connection", name)
                block(.failure(PodCommsError.podNotConnected))
                return
            }

            let transport = BlePodMessageTransport(manager: manager, myId: self.myId, podId: self.podId, state: self.podState!.bleMessageTransportState, signingKey: self.podState!.signingKey)
            transport.messageLogger = self.messageLogger

            let podSession = PodCommsSession(podState: self.podState!, transport: transport, delegate: self)
            block(.success(session: podSession))
        }
    }


    // MARK: - CustomDebugStringConvertible

    override var debugDescription: String {
        return super.debugDescription +
            "* peripheral.name: \(optionalString(manager?.peripheral.name))\n"
    }
}


// MARK: - OmniConnectionDelegate

extension BlePodComms: OmniConnectionDelegate {
    func omnipodLogDeviceEvent(_ message: String) {
        delegate?.omnipodLogDeviceEvent(message)
    }

    func omnipodHeartbeatDidFire() {
        delegate?.omnipodHeartbeatDidFire()
    }

    func omnipodDidDetectAlert(slots: AlertSet) {
        delegate?.omnipodDidDetectAlert(slots: slots)
    }

    /// Lift the fault-listener re-wake suppression once all pod alerts have cleared (OmniPumpManager
    /// calls this from a connected status read).
    func resumeAlarmScanAfterAlertsCleared() {
        bluetoothManager?.resumeAlarmScanAfterAlertsCleared()
    }

    func omnipodPeripheralWasRestored(manager: PeripheralManager) {
        if let podState = podState, manager.peripheral.identifier.uuidString == podState.bleIdentifier {
            log.bleDebug("omnipodPeripheralWasRestored for %@", manager.peripheral.identifier.uuidString)
            self.manager = manager
            delegate?.omnipodPeripheralWasRestored(manager: manager)
        }
    }

    func omnipodPeripheralDidConnect(manager: PeripheralManager) {
        if let podState = podState, manager.peripheral.identifier.uuidString == podState.bleIdentifier {
            log.bleDebug("omnipodPeripheralDidConnect for %@", manager.peripheral.identifier.uuidString)
            needsSessionEstablishment = true
            self.manager = manager
            delegate?.omnipodPeripheralDidConnect(manager: manager)
        }
    }

    func omnipodPeripheralDidDisconnect(peripheral: CBPeripheral, error: Error?) {
        if let podState = podState, peripheral.identifier.uuidString == podState.bleIdentifier {
            log.bleDebug("omnipodPeripheralDidDisconnect for %@", peripheral.identifier.uuidString)
            delegate?.omnipodPeripheralDidDisconnect(peripheral: peripheral, error: error)
        }
    }

    func omnipodPeripheralDidFailToConnect(peripheral: CBPeripheral, error: Error?) {
        if let podState = podState, peripheral.identifier.uuidString == podState.bleIdentifier {
            log.bleDebug("omnipodPeripheralDidFailToConnect for %@", peripheral.identifier.uuidString)
            delegate?.omnipodPeripheralDidFailToConnect(peripheral: peripheral, error: error)
        }
    }

}

// MARK: - PeripheralManagerDelegate

extension BlePodComms: PeripheralManagerDelegate {

    func completeConfiguration(for manager: PeripheralManager) throws {
        if hasLTK && needsSessionEstablishment {
            /// Try to ensure that the maximumWriteValueLength (MTU - 3 byte header) is large enough before
            /// sending O5 protocol messages as iOS auto-negotiates the MTU asynchronously after connect.
            /// We need the maximumWriteValueLength >= packet max payload size per write (244 for O5).
            /// For O5 using .withoutResponse, writes exceeding this value will be silently truncated.
            if manager.podType.isO5 {
                let requiredMaxPayload = manager.profile.packetLayout.maxPayloadSize
                var attempts = 0
                var maxWriteValue = manager.peripheral.maximumWriteValueLength(for: .withoutResponse)
                while maxWriteValue < requiredMaxPayload && attempts < 10 {
                    log.bleDebug("maximumWriteValueLength not yet settled (%{public}d < %{public}d), waiting... (attempt %{public}d/10)", maxWriteValue, requiredMaxPayload, attempts + 1)
                    Thread.sleep(forTimeInterval: 0.2)
                    maxWriteValue = manager.peripheral.maximumWriteValueLength(for: .withoutResponse)
                    attempts += 1
                }
                log.bleDebug("maximumWriteValueLength settled after %{public}d polls: maximumWriteValueLength=%{public}d (required=%{public}d)", attempts, maxWriteValue, requiredMaxPayload)
                manager.noteSetupStep("write size \(maxWriteValue) after \(attempts) polls")
                if maxWriteValue < requiredMaxPayload {
                    log.error("WARNING: maximumWriteValueLength (%{public}d) below required minimum (%{public}d). Large writes may be truncated!", maxWriteValue, requiredMaxPayload)
                }
            }

            podStateLock.lock()
            defer {
                podStateLock.unlock()
            }

            guard manager === self.manager else {
                log.default("completeConfiguration for a manager that is no longer the pod's, skipping login")
                manager.noteSetupStep("not the pod's current manager, login skipped")
                return
            }

            // A connection made while stopped (a reconnect, a heartbeat) logs in to nothing and hangs up:
            // the pod has one connection, and the controller using it needs it.
            guard podState?.refusesSessions != true else {
                manager.noteSetupStep("another controller has used the pod, login skipped")
                bluetoothManager.disconnectOnDemand(manager.peripheral, reason: "another controller has used the pod")
                throw PodCommsError.podUsedByAnotherController
            }

            do {
                try manager.setupStep("hello") { try manager.sendHello(myId: myId) }
                // Seemingly this cannot be done before the hello command, or the pod disconnects
                try manager.setupStep("notifications") { try manager.enableNotifications() }
                try manager.setupStep("login") { try establishNewSession(on: manager) }
                needsSessionEstablishment = false
                // The take is over: a scan it escalated to ends, and connects go by the handle again.
                bluetoothManager.endLoanReclaimEscalation()
                delegate?.podCommsDidEstablishSession(self)
            } catch {
                if case PodCommsError.podUsedByAnotherController = error {
                    // Stopped at the resync: hang up, so the controller using the pod can connect, and so
                    // the session after a take dials afresh and logs in.
                    bluetoothManager.disconnectOnDemand(manager.peripheral, reason: "another controller has used the pod")
                }
                omnipodLogDeviceEvent("[CONFIG] session handshake FAILED: \(error)")
                log.error("Pod session sync error: %{public}@", String(describing: error))
                throw error
            }

        } else {
            log.default("Session already established.")
            manager.noteSetupStep(hasLTK ? "login already done" : "not paired")
        }
    }
}

extension BlePodComms: PodCommsSessionDelegate {
    // We hold podStateLock for the duration of the PodCommsSession
    func podCommsSession(_ podCommsSession: PodCommsSession, didChange state: PodState) {

        // We should already be holding podStateLock during calls to this function, so try() should fail
        assert(!podStateLock.try(), "\(#function) should be invoked while holding podStateLock")

        podCommsSession.assertOnSessionQueue()
        podState = state
    }
}

//
//  OmniPumpManager+DeviceHandoff.swift
//  OmnipodKit
//
//  Handing the pod to another controller: LoopKit's PluginConfigurationSharing,
//  ExclusiveDeviceControl and PumpDeliveryOdometer. The kit keeps the contract's rules here:
//  an export carries no live session or pending command; this controller's own handle for the
//  current pod travels only in its `localState`, which the host saves and hands back at the next
//  adopt. The rest of the manager's state goes as it is, including the retired pod's record and
//  any doses not yet stored, which an adopter does not use; an adopter owns the in-flight doses under the exporter's identities; a
//  controller that released drops its copies when it takes control back; and none books
//  delivery it did not command (PodState). A faulted pod can be ended by the controller holding
//  it, and the other forgets it without booking.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import os.log

// MARK: - Configuration sharing

extension OmniPumpManager: PluginConfigurationSharing {

    /// Marks the pod shared: another controller may run it from this copy.
    public func exportConfiguration() -> SharedPluginConfiguration {
        if state.podState?.sharedWithAnotherController == false {
            podComms.markSharedWithAnotherController()
        }
        return state.sharedConfiguration(managerIdentifier: pluginIdentifier)
    }

    /// The state `init(adopting:localState:)` builds from, with this controller's own handle if
    /// `localState` holds one for the same pod; `takeControl()` searches if not.
    static func adoptedRawState(from configuration: SharedPluginConfiguration, localState: [String: Any]?) -> RawStateValue? {
        guard let shared = OmniPumpManagerState(rawValue: configuration.state) else {
            return nil
        }
        let handle = shared.podState.flatMap { OmniPumpManagerState.handle(in: localState, forPodAddress: $0.address) }
        return shared.adopted(handle: handle).rawValue
    }

    /// This controller's handle for its pod, from the manager's state.
    public var localState: [String: Any]? {
        state.localState
    }
}

extension OmniPumpManagerState {

    /// This controller's CoreBluetooth handle for the pod, with the pod's address so it is never
    /// used for another pod. Handles are per device, so the export never carries one.
    var localState: [String: Any]? {
        guard let pod = podState, let handle = pod.bleIdentifier else { return nil }
        return ["podAddress": pod.address, "bleIdentifier": handle]
    }

    /// The handle in `localState`, if it is for the pod at `address`.
    static func handle(in localState: [String: Any]?, forPodAddress address: UInt32) -> String? {
        guard let localState, localState["podAddress"] as? UInt32 == address else { return nil }
        return localState["bleIdentifier"] as? String
    }

    /// The export: facts about the pod, none of this controller's relationship to it.
    func sharedConfiguration(managerIdentifier: String) -> SharedPluginConfiguration {
        var shared = self
        shared.podConnectionReleased = false
        shared.configuredByAnotherController = false
        shared.inFlightDosesInheritedAway = false
        shared.rileyLinkConnectionManagerState = nil
        shared.updatePodStateFromPodComms(podState?.sharedFacts)
        let measured = shared.podState?.lastInsulinMeasurements
        return SharedPluginConfiguration(managerIdentifier: managerIdentifier,
                                         asOf: measured?.validTime ?? Date(),
                                         state: shared.rawValue)
    }

    /// The report for the controller that released the pod: the pod's facts alone, without keys.
    /// No pod: an empty state.
    func stateReport(managerIdentifier: String) -> DeviceStateReport {
        DeviceStateReport(managerIdentifier: managerIdentifier,
                          asOf: podState?.lastInsulinMeasurements?.validTime ?? Date(),
                          state: podState.map { [OmniPumpManagerState.reportedPodKey: $0.reportedFacts.rawValue] } ?? [:])
    }

    /// The pod in another controller's report: nil when it reports none.
    static let reportedPodKey = "podState"

    /// Another controller's shared state as this one's: in-flight doses keep the exporter's
    /// identities, and delivery this controller did not command is not booked.
    func adopted(handle: String?) -> OmniPumpManagerState {
        var state = self
        var pod = podState?.sharedFacts
        pod?.bleIdentifier = handle
        pod?.untrackedDeliveryIsForeign = true
        pod?.sharedWithAnotherController = true
        pod?.expectsSessionResync = true
        state.updatePodStateFromPodComms(pod)
        state.podConnectionReleased = false
        state.configuredByAnotherController = true
        state.inFlightDosesInheritedAway = false
        state.rileyLinkConnectionManagerState = nil
        return state
    }

    /// Not while a command to the pod is unconfirmed, sent or still being sent: the export leaves it
    /// out, and only this controller could settle it.
    var mayReleaseControl: Bool { podState?.unacknowledgedCommand == nil }

    /// Copies of a bolus or temp basal still in flight now belong to the controller taking over.
    mutating func releaseControl() {
        podConnectionReleased = true
        inFlightDosesInheritedAway = podState?.unfinalizedBolus != nil || podState?.unfinalizedTempBasal != nil
    }
}

extension PodState {

    /// Whether a newly started app may send on the session keys it saved, without a handshake first. Not on a
    /// pod shared with another controller: the handshake is where a resync shows that the other controller has
    /// used the pod. A link that stayed up across the relaunch would otherwise skip it, and one the system
    /// reconnected while the app was not running can look the same. On a pod never shared, as before.
    var savedSessionKeysUsableAtLaunch: Bool {
        !sharedWithAnotherController && !(bleMessageTransportState.ck?.isEmpty ?? true)
    }

    /// The pod without this controller's handle, session keys, per-session counters or pending
    /// command. The EAP sequence and message number travel; the pod resynchronizes both.
    var sharedFacts: PodState {
        var pod = self
        pod.bleIdentifier = nil
        pod.unacknowledgedCommand = nil
        pod.lastDeliveryStatusReceived = nil
        pod.untrackedDeliveryIsForeign = false
        pod.expectsSessionResync = false
        pod.foreignSessionDetectedAt = nil
        pod.refusesSessions = false
        pod.bleMessageTransportState = BleMessageTransportState(ck: nil, noncePrefix: nil,
                                                                eapSeq: bleMessageTransportState.eapSeq,
                                                                messageNumber: bleMessageTransportState.messageNumber)
        return pod
    }

    /// The pod as reported to the controller that released it: `sharedFacts` without the keys and
    /// session counters, which that controller kept.
    var reportedFacts: PodState {
        var pod = sharedFacts
        pod.ltk = nil
        pod.signingKey = nil
        pod.nonceState = nil
        pod.bleMessageTransportState = BleMessageTransportState()
        pod.erosMessageTransportState = ErosMessageTransportState()
        return pod
    }

    /// Another controller ran the pod: forget the last delivery status, book no untracked delivery,
    /// and with `dropInFlight` drop the in-flight copies so the pod's status resolves them. A command
    /// still unconfirmed is dropped with nothing booked: the pod's status now answers for the other
    /// controller's commands, and the host's check of the pod's delivered total books any excess.
    mutating func resolveAfterForeignControl(dropInFlight: Bool) {
        lastDeliveryStatusReceived = nil
        reportedBolusEndsAt = nil
        untrackedDeliveryIsForeign = true
        unacknowledgedCommand = nil
        if dropInFlight {
            unfinalizedBolus = nil
            unfinalizedTempBasal = nil
        }
    }

    /// What a session resync means for this controller.
    enum SessionResync: Equatable {
        /// A pod never shared: only this controller's own counter, saved late, can be behind.
        case ownCounter
        /// The one resync a take or an adopt expects: the other controller's sessions before it.
        case expected
        /// Another controller has used the pod since this one last did.
        case anotherController
    }

    /// The pod's session counter was found ahead of this controller's. On a shared pod, another
    /// controller may have run it: resolve as after foreign control, keeping in-flight copies. A
    /// resync a take or an adopt did not expect also stops this controller: nothing more is sent
    /// until its host takes control again, and the host can read when it happened.
    ///
    /// A pod counter no higher than the last one the pod accepted from this controller
    /// (`AcceptedEapSqn`) is this controller's own: its saved state was behind, for example after the
    /// app was killed before the host saved it. Another controller's session would have moved the
    /// pod's counter past it.
    mutating func resolveAfterSessionResync(podSqn: Int? = nil, acceptedSqn: Int? = nil, at now: Date = Date()) -> SessionResync {
        guard sharedWithAnotherController else { return .ownCounter }
        if let podSqn, let acceptedSqn, podSqn <= acceptedSqn { return .ownCounter }
        resolveAfterForeignControl(dropInFlight: false)
        if expectsSessionResync { return .expected }
        foreignSessionDetectedAt = now
        refusesSessions = true
        return .anotherController
    }

    /// The host takes control: sessions may run again. The first may meet one resync only after this
    /// controller had let the pod go: then another controller may have run it since. Without a release
    /// nobody else should have, so any resync stops this controller again.
    mutating func allowSessionsAfterTake(afterRelease: Bool) {
        refusesSessions = false
        foreignSessionDetectedAt = nil
        if sharedWithAnotherController, afterRelease { expectsSessionResync = true }
    }
}

/// The last session counter (EAP SQN) a shared pod accepted from this controller, saved the moment
/// the pod accepts it, apart from the pod state the host saves later. Per device: never exported.
/// One pod at a time; a new pod replaces the entry.
struct AcceptedEapSqn {
    static let key = "OmnipodKit.acceptedEapSqn"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func value(for pod: PodState) -> Int? {
        guard let saved = defaults.dictionary(forKey: Self.key), saved["pod"] as? String == Self.identity(of: pod) else {
            return nil
        }
        return saved["sqn"] as? Int
    }

    func record(_ sqn: Int, for pod: PodState) {
        defaults.set(["pod": Self.identity(of: pod), "sqn": sqn], forKey: Self.key)
    }

    static func identity(of pod: PodState) -> String {
        "\(pod.address)-\(pod.lotNo)-\(pod.lotSeq)"
    }
}

extension PodComms {

    /// Drops this controller's handle for the pod; the manager's state follows through the delegate.
    func forgetHandle() {
        podStateLock.lock()
        podState?.bleIdentifier = nil
        podStateLock.unlock()
    }

    /// See PodState.allowSessionsAfterTake.
    func allowSessionsAfterTake(afterRelease: Bool) {
        podStateLock.lock()
        podState?.allowSessionsAfterTake(afterRelease: afterRelease)
        podStateLock.unlock()
    }

    /// See PodState.sharedWithAnotherController. Once per pod; waits out a session in progress,
    /// like an insulin type change.
    func markSharedWithAnotherController() {
        podStateLock.lock()
        podState?.sharedWithAnotherController = true
        podStateLock.unlock()
    }
}

// MARK: - Exclusive control

extension OmniPumpManager: ExclusiveDeviceControl {

    public var isControlReleased: Bool {
        state.podConnectionReleased
    }

    /// A pod whose setup is complete. One still in setup counts as no pod, as it does for the
    /// delivery state.
    public var hasDevice: Bool {
        state.hasSetupPod
    }

    /// See PodState.foreignSessionDetectedAt and refusesSessions.
    public var otherControllerDetectedAt: Date? {
        state.podState?.foreignSessionDetectedAt
    }

    /// Stops bidding for the pod's one BLE connection; pod state, pairing and keys are kept.
    /// Copies of a bolus or temp basal still in flight now belong to the controller taking over.
    /// Refused while a command to the pod is unconfirmed: the export leaves it out, so the controller
    /// taking over would book nothing from it. The host reads `isControlReleased` to see the refusal.
    public func releaseControl() {
        guard state.mayReleaseControl else {
            let sending = state.podState?.unacknowledgedCommand?.isInFlight == true
            omnipodLogDeviceEvent("[release] refused — the pod has not confirmed the last command (\(sending ? "still being sent" : "answer lost")); control kept")
            return
        }
        setState { $0.releaseControl() }
        (podComms as? BlePodComms)?.releaseConnection()

        // A saved handle that never connected is wrong: drop it from the pod state, so
        // `localState` goes nil and the next adopt searches.
        if let unproven = connectClock?.adoptedHandleThatNeverConnected() {
            podComms.forgetHandle()
            omnipodLogDeviceEvent("saved handle \(unproven) never connected — forgotten; the next adopt searches")
        }
    }

    /// Lifts a release, then connects: by the handle this device has, or by the search an adopted
    /// manager needs. It connects with or without a release here: another controller can take the pod
    /// without this one releasing it (a watch's offline start), and the take's settle waits for this
    /// link.
    public func takeControl() {
        let afterRelease = state.podConnectionReleased
        if afterRelease {
            resumeControl()
        }
        if state.podState?.refusesSessions == true {
            omnipodLogDeviceEvent("[trust] taking control again after another controller was detected")
        }
        // PODLOAN: an adopt's expected resync is set where the adopt is; a take adds one only after a release.
        podComms.allowSessionsAfterTake(afterRelease: afterRelease)
        guard let ble = podComms as? BlePodComms else { return }
        if takeControlNeedsSearch, let address = state.podState?.address {
            ble.beginTakeoverSearch(podId: address)
        } else {
            ble.rearmConnection()
        }
        // A take whose pod has not answered by then goes looking for it by address, until it
        // answers or control is released. The pod's first answer (a session established) cancels
        // the pending escalation and ends an armed one; a link dropped after it does not count.
        // A take of a pod already connected has its answer: nothing to wait for.
        if !isControlReady, let address = state.podState?.address {
            ble.scheduleTakeEscalation(podId: address, after: Self.takeEscalateAfter) { [weak self] in
                guard let self, !self.isControlReleased, !self.isControlReady else { return nil }
                return self.connectionDiagnostics()
            }
        }
    }

    /// How long a take waits for the pod's answer before it scans for the pod by address.
    static let takeEscalateAfter: TimeInterval = 12

    /// Lifts the release (see PodState.resolveAfterForeignControl).
    private func resumeControl() {
        connectClock?.beginAttempt(adoptedHandle: nil)
        (podComms as? BlePodComms)?.resolveAfterForeignControl(dropInFlight: state.inFlightDosesInheritedAway)
        setState { state in
            state.podConnectionReleased = false
            state.inFlightDosesInheritedAway = false
        }
    }

    public var isControlReady: Bool {
        // A mocked pod has no radio, so no peripheral ever connects; any pod counts as ready.
        if mocksPod { return state.podState != nil }
        return (podComms as? BlePodComms)?.manager?.peripheral.state == .connected
    }

    /// The BLE layer's connect clock; nil for a pod without one (Eros).
    var connectClock: ConnectClock? { (podComms as? BlePodComms)?.bluetoothManager?.connectClock }

    /// What the link has been doing, for the device log.
    func connectionDiagnostics() -> String? {
        guard let ble = (podComms as? BlePodComms)?.bluetoothManager else { return nil }
        return "\(ble.loanBleDiagnostics) pod=\(peripheralStateDescription) · \(ble.connectClock.summary(since: ble.connectClock.attemptStartedAt))"
    }

    var takeControlNeedsSearch: Bool {
        podComms is BlePodComms && state.podState != nil && state.podState?.bleIdentifier == nil
    }

    /// An adopter searches for a BLE pod unless `localState` holds this controller's handle for it.
    public static func takeControlNeedsSearch(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) -> Bool {
        guard let shared = OmniPumpManagerState(rawValue: configuration.state),
              shared.podType == dashType || shared.podType == omnipod5Type,
              let pod = shared.podState else { return false }
        return OmniPumpManagerState.handle(in: localState, forPodAddress: pod.address) == nil
    }


    /// The pod peripheral's CoreBluetooth state, for diagnostics.
    var peripheralStateDescription: String {
        guard let peripheral = (podComms as? BlePodComms)?.manager?.peripheral else {
            return "no-peripheral"
        }
        switch peripheral.state {
        case .disconnected:  return "disconnected"
        case .connecting:    return "connecting"
        case .connected:     return "connected"
        case .disconnecting: return "DISCONNECTING(wedged?)"
        @unknown default:    return "unknown(\(peripheral.state.rawValue))"
        }
    }
}

// MARK: - Coming back from another controller

extension OmniPumpManager {

    /// What this controller knows of the pod while it holds it, for the controller that released
    /// it: the pod's facts (fault, delivered total, alerts, times) without its keys.
    public func exportStateReport() -> DeviceStateReport {
        state.stateReport(managerIdentifier: pluginIdentifier)
    }

    /// The other controller's latest report, taken on while control is released here. The same pod:
    /// this copy takes its facts (fault, delivered total, alerts, times); a fault it brings is
    /// alerted here like one this controller read. No pod: the other controller ended it and booked
    /// its last delivery, so it is forgotten here without booking a discard. Nothing is booked
    /// either way.
    public func syncDeviceState(from report: DeviceStateReport) async {
        guard state.podConnectionReleased, report.managerIdentifier == pluginIdentifier,
              let ours = state.podState else { return }
        guard let reportedRaw = report.state[OmniPumpManagerState.reportedPodKey] as? PodState.RawValue else {
            (podComms as? BlePodComms)?.resolveAfterForeignControl(dropInFlight: state.inFlightDosesInheritedAway)
            setState { state in
                state.podConnectionReleased = false
                state.inFlightDosesInheritedAway = false
            }
            omnipodLogDeviceEvent("[release] the other controller reports no pod; forgotten here")
            await withCheckedContinuation { done in
                DispatchQueue.main.async { self.forgetPod(bookingDiscardedDosing: false) { done.resume() } }
            }
            return
        }
        guard let reported = PodState(rawValue: reportedRaw) else {
            omnipodLogDeviceEvent("[release] the other controller's report could not be read; this copy is kept")
            return
        }
        guard AcceptedEapSqn.identity(of: reported) == AcceptedEapSqn.identity(of: ours) else {
            omnipodLogDeviceEvent("[release] the other controller reports a different pod; this copy is kept")
            return
        }
        podComms.syncAfterForeignControl(from: reported)
        setState { $0.inFlightDosesInheritedAway = false }
        omnipodLogDeviceEvent("[release] pod state brought up to date from the other controller's report")
    }
}

extension PodState {

    /// This controller's copy of the pod brought up to date from another controller's report of the
    /// same pod. Kept from this copy: what is this controller's own (handle, keys, session, the stop
    /// after a foreign session, a pending command) and its finished doses not yet stored. In-flight doses
    /// are in neither: the other controller's records carry them, and the pod's status says what
    /// still runs.
    func synced(from reported: PodState) -> PodState {
        var pod = reported.sharedFacts
        pod.bleIdentifier = bleIdentifier
        pod.ltk = ltk
        pod.signingKey = signingKey
        pod.nonceState = nonceState
        pod.bleMessageTransportState = bleMessageTransportState
        pod.erosMessageTransportState = erosMessageTransportState
        pod.unacknowledgedCommand = unacknowledgedCommand
        pod.lastDeliveryStatusReceived = lastDeliveryStatusReceived
        pod.untrackedDeliveryIsForeign = untrackedDeliveryIsForeign
        pod.expectsSessionResync = expectsSessionResync
        pod.foreignSessionDetectedAt = foreignSessionDetectedAt
        pod.refusesSessions = refusesSessions
        pod.sharedWithAnotherController = true
        pod.finalizedDoses = finalizedDoses
        pod.unfinalizedBolus = nil
        pod.unfinalizedTempBasal = nil
        pod.unfinalizedSuspend = nil
        pod.unfinalizedResume = nil
        return pod
    }
}

extension PodComms {

    /// See PodState.synced(from:). Safe to lock: called only while released, when no session can run.
    func syncAfterForeignControl(from reported: PodState) {
        podStateLock.lock()
        if let ours = podState {
            podState = ours.synced(from: reported)
        }
        podStateLock.unlock()
    }
}

// MARK: - Delivered-total odometer

extension OmniPumpManager: PumpDeliveryOdometer {

    public var deliveredUnits: (units: Double, at: Date)? {
        guard let measured = state.podState?.lastInsulinMeasurements else { return nil }
        return (measured.delivered, measured.validTime)
    }

    public var deliveryPulseUnits: Double { Pod.pulseSize }

    /// From the pod's own status, so it includes a bolus another controller started.
    public var bolusUnderWayEndsAt: Date? {
        guard let endsAt = state.podState?.reportedBolusEndsAt, endsAt > Date() else { return nil }
        return endsAt
    }

    /// A real status read, bypassing the freshness shortcut in ensureCurrentPumpData.
    public func refreshDeliveredUnits() async -> Bool {
        // A mocked pod has no radio: fake the round-trip and stamp a measurement, as jumpStartPod does.
        if mocksPod {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            setState { state in
                if state.podState?.lastInsulinMeasurements == nil {
                    var pod = state.podState
                    let delivered = pod?.setupUnitsDelivered ?? Pod.primeUnits
                    pod?.lastInsulinMeasurements = PodInsulinMeasurements(
                        insulinDelivered: delivered, reservoirLevel: nil, validTime: Date())
                    state.updatePodStateFromPodComms(pod)
                }
            }
            log.default("refreshDeliveredUnits simulated OK (mocked pod, no radio)")
            return true
        }
        return await withCheckedContinuation { done in
            getPodStatus(canOptimize: false) { result in
                if case .success(let status) = result, status != nil {
                    done.resume(returning: true)
                } else {
                    done.resume(returning: false)
                }
            }
        }
    }
}

// MARK: - Connect clock

/// CoreBluetooth's connect and disconnect edges, stamped as they happen, for the take's log lines and
/// one decision: a release forgets an adopted handle that never connected
/// (`adoptedHandleThatNeverConnected`). One per `BluetoothManager`, so an adopt, release and re-adopt
/// never reads another manager's attempt.
final class ConnectClock {
    private let lock = NSLock()
    private var _lastConnectAt: Date?
    private var _lastDisconnectAt: Date?
    private var _connectCount = 0
    private var _lastReason: String?
    private var _reasons: [String] = []
    /// Kept apart from `_lastReason`: a retry storm floods failures and would evict the one
    /// reason an established link died for.
    private var _lastDisconnectReason: String?
    private var _attemptStartedAt: Date?
    private var _adoptedHandle: String?

    /// When the current take began: at adopt, or at a take after a release.
    var attemptStartedAt: Date? { lock.lock(); defer { lock.unlock() }; return _attemptStartedAt }
    var connectCount: Int { lock.lock(); defer { lock.unlock() }; return _connectCount }

    func beginAttempt(adoptedHandle: String?) {
        lock.lock()
        _lastConnectAt = nil; _lastDisconnectAt = nil; _connectCount = 0
        _lastReason = nil; _reasons = []; _lastDisconnectReason = nil
        _attemptStartedAt = Date()
        _adoptedHandle = adoptedHandle
        lock.unlock()
    }

    /// The handle this attempt's adopt attached from `localState`, if it never connected. Once per
    /// attempt; the caller drops it.
    func adoptedHandleThatNeverConnected() -> String? {
        lock.lock()
        let adopted = _adoptedHandle, connected = _connectCount > 0
        _adoptedHandle = nil
        lock.unlock()
        guard let adopted, !connected else { return nil }
        return adopted
    }

    /// CoreBluetooth's reason a link ended; nil means this process cancelled it.
    private func describe(_ error: Error?) -> String {
        guard let error = error else { return "reason=nil(local-cancel?)" }
        let ns = error as NSError
        return "reason=\(ns.domain)#\(ns.code)"
    }

    func noteConnect(appState: String) {
        lock.lock()
        _lastConnectAt = Date(); _connectCount += 1
        _reasons.append("+\(_connectCount)@\(appState)")
        if _reasons.count > 12 { _reasons.removeFirst() }
        lock.unlock()
    }

    func noteDisconnect(error: Error?, appState: String) {
        let d = describe(error)
        lock.lock()
        _lastDisconnectAt = Date(); _lastDisconnectReason = d
        _reasons.append("-\(d)@\(appState)")
        if _reasons.count > 12 { _reasons.removeFirst() }
        lock.unlock()
    }

    func noteFailToConnect(error: Error?, appState: String) {
        let d = describe(error)
        lock.lock()
        _lastReason = d
        _reasons.append("x\(d)@\(appState)")
        if _reasons.count > 12 { _reasons.removeFirst() }
        lock.unlock()
    }

    /// One field for a log line, relative to the attempt's start: the flap trail with each edge's
    /// reason and the app state it fired in.
    func summary(since start: Date?) -> String {
        lock.lock()
        let c = _lastConnectAt, d = _lastDisconnectAt, n = _connectCount
        let r = _lastReason, trail = _reasons, dr = _lastDisconnectReason
        lock.unlock()
        guard let start = start else { return "cb: (no anchor)" }
        func rel(_ t: Date?) -> String { t.map { String(format: "+%.1fs", $0.timeIntervalSince(start)) } ?? "never" }
        let why = r.map { " · lastFail=\($0)" } ?? ""
        let dwhy = dr.map { " · lastDrop=\($0)" } ?? ""
        let tr = trail.isEmpty ? "" : " · trail[\(trail.joined(separator: " "))]"
        return "cb: didConnect \(rel(c)) (n=\(n)) · didDisconnect \(rel(d))\(dwhy)\(why)\(tr)"
    }
}

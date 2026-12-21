//
//  OmniPumpManager.swift
//  OmnipodKit
//
//  Based on Omni{BLE,Kit}/PumpManager/OmniBLEPumpManager.swift
//  Created by Joe Moran on 12/21/24.
//  Copyright © 2024 LoopKit Authors. All rights reserved.
//

import HealthKit
import LoopKit
import RileyLinkKit
import RileyLinkBLEKit
import CoreBluetooth
import UserNotifications
import Combine
import os.log

protocol PodStateObserver: AnyObject {
    func podStateDidUpdate(_ state: PodState?)
    func podConnectionStateDidChange(isConnected: Bool)
}

enum PodCommState: Equatable {
    case noPod
    case activating
    case active
    case fault(DetailedStatus?)
    case deactivating
}

enum OmniPumpManagerError: Error {
    case noPodPaired
    case insulinTypeNotConfigured
    case notReadyForCannulaInsertion
    case invalidSetting
    case podTypeNotConfigured
    case communication(Error)
    case state(Error)
}

extension OmniPumpManagerError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .noPodPaired:
            return LocalizedString("No pod paired", comment: "Error message shown when no pod is paired")
        case .insulinTypeNotConfigured:
            return LocalizedString("Insulin type not configured", comment: "Error description for insulin type not configured")
        case .notReadyForCannulaInsertion:
            return LocalizedString("Pod is not in a state ready for cannula insertion", comment: "Error message when cannula insertion fails because the pod is in an unexpected state")
        case .invalidSetting:
            return LocalizedString("Invalid Setting", comment: "Error description for invalid setting")
        case .podTypeNotConfigured:
            return LocalizedString("Pod type not configured", comment: "Error message when pod type is not configured")
        case .communication(let error):
            if let error = error as? LocalizedError {
                return error.errorDescription
            } else {
                return String(describing: error)
            }
        case .state(let error):
            if let error = error as? LocalizedError {
                return error.errorDescription
            } else {
                return String(describing: error)
            }
        }
    }

    var failureReason: String? {
        return nil
    }

    var recoverySuggestion: String? {
        switch self {
        case .noPodPaired:
            return LocalizedString("Please pair a new pod", comment: "Recovery suggestion shown when no pod is paired")
        default:
            return nil
        }
    }
}

/// OmniPumpManager is derived from RileyLinkPumpManager and not just DeviceManager.
/// The RileyLinkPumpManager will be used for basic Eros pod comms and the PKA RileyLink option.
public class OmniPumpManager: RileyLinkPumpManager {

    public var inSignalLoss: Bool {
        isSignalLost(at: Date(), lastPodUpdate: state.podState?.podTimeUpdated)
    }

    public var isInoperable: Bool {
        basalDeliveryState(for: state) == .pumpInoperable
    }

    public var localizedInoperableDescription: String? {
        state.podState?.localizedFaultDescription
    }

    // This string should match the PumpManagerIdentifier string.
    public let pluginIdentifier: String = "Omni"

    // The displayed Insulin Pump name in Loop Settings and in the Pump Settings view
    public var localizedTitle: String

    private lazy var cancellables = Set<AnyCancellable>()

    private var rileylinkConnected: Bool = false

    init(state: OmniPumpManagerState, rileyLinkDeviceProvider: RileyLinkDeviceProvider, dateGenerator: @escaping () -> Date = Date.init) {
        self.lockedState = Locked(state)
        let podComms: PodComms
        let podType = state.podType
        switch podType {
        case erosType:
            let erosPodComms = ErosPodComms.init(podState: state.podState, podType: podType)
            podComms = erosPodComms
        case dashType, omnipod5Type:
            let blePodComms = BlePodComms.init(podState: state.podState, podType: podType, myId: state.controllerId, podId: state.podId)
            // Before the first foreground event can pre-connect: a pod handed over by another
            // controller is never held between commands, so that controller can take it back.
            blePodComms.setHoldsConnectionBetweenCommands(!state.configuredByAnotherController)
            podComms = blePodComms
        default:
            podComms = PodComms(podState: state.podState, podType: podType)
        }
        self.lockedPodComms = Locked(podComms)
        self.dateGenerator = dateGenerator
        self.localizedTitle = state.podType.description

        super.init(rileyLinkDeviceProvider: rileyLinkDeviceProvider)

        finishInit(podType: state.podType)

        // Honor a persisted release (ExclusiveDeviceControl): BlePodComms connects at construction,
        // and a relaunch must not take the pod back from the controller holding it.
        if state.podConnectionReleased {
            (podComms as? BlePodComms)?.releaseConnection()
        }
    }

    // Common initialization used after all mandatory fields are initialized
    fileprivate func finishInit(podType: PodType)
    {
        self.podComms.delegate = self
        self.podComms.messageLogger = self

        /// Register for RL device notifications for Eros and DASH (possibly needed for the Pod Keep Alive RileyLink option)
        NotificationCenter.default.publisher(for: .DeviceConnectionStateDidChange)
            .sink { [weak self] _ in
                self?.updateRLConnectionStatus()
            }
            .store(in: &cancellables)

#if os(iOS)
        /// Register for app foreground / background notifications needed for at least Pod Keep Alive timer based options
        if !podType.isEros {
            let nc = NotificationCenter.default
            nc.addObserver(
                self,
                selector: #selector(appMovedToBackground),
                name: UIApplication.didEnterBackgroundNotification,
                object: nil
            )
            nc.addObserver(
                self,
                selector: #selector(appMovedToForeground),
                name: UIApplication.willEnterForegroundNotification,
                object: nil
            )
        }
#endif

        /// Initialize or disable the podKeepAlive state as needed
        self.podKeepAlive = state.podKeepAlive
    }

    public required convenience init?(rawState: PumpManager.RawStateValue) {
        guard let state = OmniPumpManagerState(rawValue: rawState) else {
            return nil
        }

        let deviceProvider: RileyLinkBluetoothDeviceProvider
        if let connectionManagerState = state.rileyLinkConnectionManagerState {
            deviceProvider = RileyLinkBluetoothDeviceProvider(autoConnectIDs: connectionManagerState.autoConnectIDs)
        } else {
            deviceProvider = RileyLinkBluetoothDeviceProvider(autoConnectIDs: [])
        }

        self.init(state: state, rileyLinkDeviceProvider: deviceProvider)

        deviceProvider.delegate = self
    }

    /// PluginConfigurationSharing: build from another controller's export (+DeviceHandoff).
    public required convenience init?(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) {
        guard let rawState = OmniPumpManager.adoptedRawState(from: configuration, localState: localState) else {
            return nil
        }
        self.init(rawState: rawState)
        connectClock?.beginAttempt(adoptedHandle: state.podState?.bleIdentifier)
    }

    // Internal (was private) for +DeviceHandoff, which drives the BLE layer's release and take.
    internal var podComms: PodComms {
        get {
            return lockedPodComms.value
        }
        set {
            lockedPodComms.value = newValue
        }
    }

    private var lockedPodComms: Locked<PodComms>

    private let podStateObservers = WeakSynchronizedSet<PodStateObserver>()

    private let pumpDelegate = WeakSynchronizedDelegate<PumpManagerDelegate>()

    let log = OSLog(category: "OmniPumpManager")

    private var lastLoopRecommendation: Date?

    // Primarily used for testing
    let dateGenerator: () -> Date

    // XXX still needs be declared public with the current Trio implementation
    public var state: OmniPumpManagerState {
        return lockedState.value
    }

    // Internal (was private) for +DeviceHandoff, which keeps the hand-off flags.
    internal func setState(_ changes: (_ state: inout OmniPumpManagerState) -> Void) -> Void {
        return setStateWithResult(changes)
    }

    // Status can change even when state does not, because some status changes
    // purely based on time. This provides a mechanism to evaluate status changes
    // as time progresses and trigger status updates to clients.
    private func evaluateStatus() {
        setState { state in
            // status is evaluated in the setState call
        }
    }

    private func setStateWithResult<ReturnType>(_ changes: (_ state: inout OmniPumpManagerState) -> ReturnType) -> ReturnType {
        var oldValue: OmniPumpManagerState!
        var returnType: ReturnType!
        var shouldNotifyStatusUpdate = false
        var oldStatus: PumpManagerStatus?

        let newValue = lockedState.mutate { (state) in
            oldValue = state
            let oldStatusEvaluationDate = state.lastStatusChange
            let oldHighlight = buildPumpStatusHighlight(for: oldValue, andDate: oldStatusEvaluationDate)
            oldStatus = status(for: oldValue, at: oldStatusEvaluationDate)

            returnType = changes(&state)

            let newStatusEvaluationDate = Date()
            let newStatus = status(for: state, at: newStatusEvaluationDate)
            let newHighlight = buildPumpStatusHighlight(for: state, andDate: newStatusEvaluationDate)

            if oldStatus != newStatus || oldHighlight != newHighlight {
                shouldNotifyStatusUpdate = true
                state.lastStatusChange = newStatusEvaluationDate
            }
        }

        /// This block depends on handlePodFault() handling any interrupted
        /// dosing issues for a pod fault before actually setting podState.fault.
        if oldValue.podState?.fault == nil && newValue.podState?.fault != nil {
            /// Transitioning to a faulted state. With handlePodFault() now calling updateFromStatusResponse()
            /// before setting podState.fault, any canceled doses are already finalized and self.lastSync used
            /// for lastReconciliation has already been properly initialized by the PodState update mechanisms.
            /// Call store() now in case this fault occured on some path that won't be calling store() on fault.
            /// There is no need to handle any store() errors here as this particular call doesn't remove doses.
            /// These doses will be re-stored again on the first path using dosesToStore() with store()
            /// which if successful, will remove finalizedDoses and updates lastPumpDataReportDate.
            if let finalizedDoses = state.podState?.finalizedDoses {
                store(doses: finalizedDoses, completion: { _ in })
            }
        }

        /// Notify podState observers of any podState or silencePod state changes
        if oldValue.podState != newValue.podState || oldValue.silencePod != newValue.silencePod {
            podStateObservers.forEach { (observer) in
                observer.podStateDidUpdate(newValue.podState)
            }

            if oldValue.podState?.lastInsulinMeasurements?.reservoirLevel != newValue.podState?.lastInsulinMeasurements?.reservoirLevel {
                if let lastInsulinMeasurements = newValue.podState?.lastInsulinMeasurements,
                   let reservoirLevel = lastInsulinMeasurements.reservoirLevel,
                   reservoirLevel != Pod.reservoirLevelAboveThresholdMagicNumber
                {
                    self.pumpDelegate.notify({ (delegate) in
                        self.log.info("DU: updating reservoir level %{public}@", String(describing: reservoirLevel))
                        _ = try? await delegate?.pumpManager(self, didReadReservoirValue: reservoirLevel, at: lastInsulinMeasurements.validTime)
                    })
                }
            }

            if Self.isPodChange(from: oldValue.podState, to: newValue.podState) {
                let podType = newValue.podType
                let isPaired = newValue.podState?.isSetupComplete == true
                let replacement = newValue.podState.map { Self.componentReplacement(newPod: $0, previousPod: newValue.previousPodState) }
                self.pumpDelegate.notify() { (delegate) in
                    let date = Date()
                    let title = String(format: LocalizedString("Pod Change (%@)", comment: "Pump event title for a newly paired pod (1: pod type)"), podType.description)
                    var events = [NewPumpEvent(date: date, dose: nil, raw: "Pod Change \(date)".data(using: .utf8)!, title: title, type: .replaceComponent(componentType: .pump), componentReplacement: replacement)]
                    if isPaired {
                        events.append(NewPumpEvent(date: date, dose: nil, raw: "Pod Added \(date)".data(using: .utf8)!, title: LocalizedString("Pod Added", comment: "Pump event title when a new pod starts delivering basal"), type: .pumpAdded))
                    }
                    try? await delegate?.pumpManager(self, hasNewPumpEvents: events, lastReconciliation: self.lastSync, replacePendingEvents: false)
                    if isPaired {
                        delegate?.deviceManager(self, recordAnalyticsEvent: "Pod Paired", properties: ["podType": podType.briefName])
                    }
                }
            }
        }

        // Once the delegate has been asked to remove this pump manager, a late state write (e.g. from
        // an async RileyLink disconnect) must not reach it, or the host may re-adopt this manager.
        guard !lockedIsDeactivating.value else {
            return returnType
        }

        // Ideally we ensure that oldValue.rawValue != newValue.rawValue, but the types aren't
        // defined as equatable
        pumpDelegate.notify { (delegate) in
            await delegate?.pumpManagerDidUpdateState(self)
        }

        if let oldStatus = oldStatus, shouldNotifyStatusUpdate {
            notifyStatusObservers(oldStatus: oldStatus)
        }

        return returnType
    }

    private let lockedState: Locked<OmniPumpManagerState>

    private let lockedIsDeactivating = Locked(false)

    /// The Deactivate Pod under way, if any (`deactivateAndForgetPod`).
    private let podDeactivation = SharedRun()

    private let statusObservers = WeakSynchronizedSet<PumpManagerStatusObserver>()

    private func notifyStatusObservers(oldStatus: PumpManagerStatus) {
        let status = self.status
        pumpDelegate.notify { (delegate) in
            delegate?.pumpManager(self, didUpdate: status, oldStatus: oldStatus)
        }
        statusObservers.forEach { (observer) in
            observer.pumpManager(self, didUpdate: status, oldStatus: oldStatus)
        }
    }

    private func logDeviceCommunication(_ message: String, type: DeviceLogEntryType = .send) {
        let podAddress: String
        if let address = state.podState?.address {
            podAddress = String(format: "%08X", address)
        } else {
            podAddress = "noPod   "
        }

        // Not dispatching here; if delegate queue is blocked, timestamps will be delayed
        self.pumpDelegate.delegate?.deviceManager(self, logEventForDeviceIdentifier: podAddress, type: type, message: message, completion: nil)
    }

    public func setMustProvideBLEHeartbeat(_ mustProvideBLEHeartbeat: Bool) {
        // Bridge the legacy boolean entry point through the richer request path (no reading-schedule
        // detail — fall back to a default cadence in that case).
        setBLEHeartbeatRequest(mustProvideBLEHeartbeat
            ? PumpHeartbeatRequest(lastCGMReadingDate: nil, expectedCGMReadingInterval: .minutes(5))
            : nil)
    }

    public func setBLEHeartbeatRequest(_ request: PumpHeartbeatRequest?) {
        // Log at the call site so we capture exactly what Loop requests and when — provideHeartbeat
        // isn't persisted, so reading it elsewhere can be stale relative to this call.
        let pid = ProcessInfo.processInfo.processIdentifier
        let mustProvide = request != nil
        let desc = request.map { "last=\($0.lastCGMReadingDate.map { String(describing: $0) } ?? "nil") interval=\(Int($0.expectedCGMReadingInterval))s" } ?? "nil"
        logDeviceCommunication("[heartbeat] pid=\(pid) setBLEHeartbeatRequest(\(desc))", type: .connection)
        let rileyLinkIsInUse = self.state.podType.isEros || self.state.podKeepAlive == .rileyLink
        if rileyLinkIsInUse {
            rileyLinkDeviceProvider.timerTickEnabled =
                self.state.isPumpDataStale || mustProvide || /// RL ticks needed for traditional BLE wakeups
                self.state.podKeepAlive == .rileyLink /// RL ticks needed for PodKeepAlive rileyLink option
        } else {
            provideHeartbeat = mustProvide
            // BLE pod: when the host needs us to provide the heartbeat (e.g. a CGM that can't), run the
            // delayed-connect loop for periodic background wakes, scheduled from the CGM reading time;
            // otherwise stay disconnected + alarm-scan and connect on demand.
            (podComms as? BlePodComms)?.setHeartbeatRequest(request)
        }
    }

    // The hasConnection var can be used to check the current connection status for all pod types.
    // For BLE pods, replaces the isConnected var which was true if the pod is currently connected.
    // For Eros pods, replaces the rileylinkConnected var in OmniKitUI/ViewModels/OmnpodSettingsViewModel
    // which was true if at least one RileyLink device is currently connected independent of pod availability.
    var hasConnection: Bool {
        if let blePodComms = self.podComms as? BlePodComms {
            // Return if the BLE pod is currently connected.
            return blePodComms.manager?.peripheral.state == .connected
        }
        if self.podComms is ErosPodComms {
            // Return if there is a currently connected RileyLink device.
            // N.B. This doesn't depend on whether there is even a paired pod.
            return self.rileylinkConnected
        }
        log.info("hasConnection: %@", OmniPumpManagerError.podTypeNotConfigured.localizedDescription)
        return false
    }


    // MARK: - BLE specific vars and funcs

    var deviceBLEName: String? {
        if let blePodComms = self.podComms as? BlePodComms {
            return blePodComms.manager?.peripheral.name
        }
        return nil
    }

    var provideHeartbeat: Bool = false  // Not persisted

    private var lastHeartbeat: Date = .distantPast

    private func issueHeartbeatIfNeeded() {
        if self.provideHeartbeat, dateGenerator().timeIntervalSince(lastHeartbeat) > .minutes(2) {
            logDeviceCommunication("[heartbeat] pumpManagerBLEHeartbeatDidFire — Loop cycle triggered", type: .connection)
            self.pumpDelegate.notify { (delegate) in
                await delegate?.pumpManagerBLEHeartbeatDidFire(self)
            }
            self.lastHeartbeat = Date()
        }
    }

    func omnipodLogDeviceEvent(_ message: String) {
        logDeviceCommunication(message, type: .connection)
    }

    func omnipodHeartbeatDidFire() {
        // A pump-provided heartbeat wake (delayed-connect probe) completed — run a Loop cycle. Loop's
        // resulting status/dose commands connect on demand (which preempts the re-armed probe).
        issueHeartbeatIfNeeded()
    }

    func omnipodDidDetectAlert(slots: AlertSet) {
        // A pod alert was detected connectionlessly (from the advertisement). Connect on demand and read
        // the real pod status: getPodStatus surfaces newly-active alerts to Loop via alertsChanged ->
        // issueAlert. This turns the low-power advert wake into a real Loop alert with accurate details.
        logDeviceCommunication("[POD-ALERT] detected \(slots) from advertisement — fetching pod status to surface it", type: .connection)
        getPodStatus(canOptimize: false) { result in
            if case .failure(let error) = result {
                self.log.error("omnipodDidDetectAlert: getPodStatus failed: %{public}@", String(describing: error))
            }
        }
    }

    func omnipodPeripheralDidConnect(manager: PeripheralManager) {
        logDeviceCommunication("Pod connected \(manager.peripheral.identifier.uuidString)", type: .connection)
        notifyPodConnectionStateDidChange(isConnected: true)
    }

    func omnipodPeripheralDidDisconnect(peripheral: CBPeripheral, error: Error?) {
        logDeviceCommunication("Pod disconnected \(peripheral.identifier.uuidString) \(String(describing: error))", type: .connection)
        notifyPodConnectionStateDidChange(isConnected: false)
    }

    func omnipodPeripheralDidFailToConnect(peripheral: CBPeripheral, error: Error?) {
        logDeviceCommunication("Pod failed to connect \(peripheral.identifier.uuidString), \(String(describing: error))", type: .connection)
    }

    func omnipodPeripheralWasRestored(manager: PeripheralManager) {
        logDeviceCommunication("Pod peripheral was restored \(manager.peripheral.identifier.uuidString))", type: .connection)
        notifyPodConnectionStateDidChange(isConnected: manager.peripheral.state == .connected)
    }

    func notifyPodConnectionStateDidChange(isConnected: Bool) {
        podStateObservers.forEach { (observer) in
            observer.podConnectionStateDidChange(isConnected: isConnected)
        }
    }

#if os(iOS)
    private let silentTune = SilentTune()

    @objc func appMovedToBackground() {
        podKeepAliveAppDidEnterBackground()
        /// If using Silent Tune pod keep alives and a pod, starting playing the silent tune.
        if state.podKeepAlive == .silentTune && state.podState != nil {
            silentTune.startPlayer()
        }
    }

    @objc func appMovedToForeground() {
        podKeepAliveAppWillEnterForeground()
        silentTune.stopPlayer()
    }
#endif


    // MARK: - RileyLink specific vars and funcs

    // Adapted from OmniKit/OmniKitUI/ViewModel/OmnipodSettingsViewModel:updateConnectionStatus().
    // Maintains the private rileyLinkConnected variable and notifies about RL connection updates.
    func updateRLConnectionStatus() {
        guard podType.isEros else {
            return /// not relevant for other pod types including the Pod Keep Alive rileyLink option
        }

        rileyLinkDeviceProvider.getDevices { (devices) in
            DispatchQueue.main.async { [self] in
                let isRLConnected = devices.firstConnected != nil
                // Update our private local state variable formerly in OmnnipodSettingsViewModel
                self.rileylinkConnected = isRLConnected
                // Notify UI about a connection change using the updated RL connection state
                self.notifyPodConnectionStateDidChange(isConnected: isRLConnected)
            }
        }
    }

    /// Disconnect any RileyLink devices
    private func disconnectRileyLinkDevices() {
        rileyLinkDeviceProvider.getDevices { devices in
            for device in devices {
                /// This also removes the device from autoConnectIDs
                self.log.debug("@@@ force disconnect from %{public}@", device.name ?? device.deviceURI)
                self.rileyLinkDeviceProvider.disconnect(device)
            }
        }
    }

    var rileyLinkBatteryAlertLevel: Int? {
        get {
            return state.rileyLinkBatteryAlertLevel
        }
        set {
            setState { state in
                state.rileyLinkBatteryAlertLevel = newValue
            }
        }
    }

    public override var rileyLinkConnectionManagerState: RileyLinkConnectionState? {
        get {
            return state.rileyLinkConnectionManagerState
        }
        set {
            setState { (state) in
                state.rileyLinkConnectionManagerState = newValue
            }
        }
    }

    public override func deviceTimerDidTick(_ device: RileyLinkDevice) {
        pumpDelegate.notify { (delegate) in
            await delegate?.pumpManagerBLEHeartbeatDidFire(self)
        }
        if state.podKeepAlive == .rileyLink {
            rileyLinkTimerDidTick()
        }
    }

    public override func device(_ device: RileyLinkDevice, didUpdateBattery level: Int) {
        let repeatInterval: TimeInterval = .hours(1)

        if let alertLevel = state.rileyLinkBatteryAlertLevel,
           level <= alertLevel,
           state.lastRileyLinkBatteryAlertDate.addingTimeInterval(repeatInterval) < Date()
        {
            self.setState { state in
                state.lastRileyLinkBatteryAlertDate = Date()
            }
            let identifier = Alert.Identifier(managerIdentifier: self.pluginIdentifier, alertIdentifier: "lowRLBattery")
            let alertBody = String(format: LocalizedString("\"%1$@\" has a low battery", comment: "Format string for low battery alert body for RileyLink. (1: device name)"), device.name ?? "unnamed")
            let content = Alert.Content(title: LocalizedString("Low RileyLink Battery", comment: "Title for RileyLink low battery alert"), body: alertBody, acknowledgeActionButtonLabel: LocalizedString("OK", comment: "Acknowledge button label for RileyLink low battery alert"))
            pumpDelegate.notify { delegate in
                await delegate?.issueAlert(Alert(identifier: identifier, foregroundContent: content, backgroundContent: content, trigger: .immediate))
            }
        }
    }


    // MARK: - CustomDebugStringConvertible

    public override var debugDescription: String {
        var retVal: String = "## OmniPumpManager\n"
        if state.podType.isEros {
            retVal += super.debugDescription
        } else {
            retVal += "* provideHeartbeat: \(provideHeartbeat)\n"
        }
        retVal += [
            "",
            "* podComms: \(String(reflecting: podComms))",
            "* connected: \(hasConnection)",
            "* statusObservers.count: \(statusObservers.cleanupDeallocatedElements().count)",
            "* status: \(String(describing: status))",
            "",
            "* podStateObservers.count: \(podStateObservers.cleanupDeallocatedElements().count)",
            "* state: \(String(reflecting: state))",
            ""
        ].joined(separator: "\n")
        return retVal
    }
}

extension OmniPumpManager {
    // MARK: - PodStateObserver

    func addPodStateObserver(_ observer: PodStateObserver, queue: DispatchQueue) {
        podStateObservers.insert(observer, queue: queue)
    }

    func removePodStateObserver(_ observer: PodStateObserver) {
        podStateObservers.removeElement(observer)
    }

    private func status(for state: OmniPumpManagerState, at date: Date = Date()) -> PumpManagerStatus {
        return PumpManagerStatus(
            timeZone: state.timeZone,
            device: device(for: state),
            pumpBatteryChargeRemaining: nil,
            basalDeliveryState: basalDeliveryState(for: state, at: date),
            bolusState: bolusState(for: state, at: date),
            insulinType: state.insulinType,
            deliveryIsUncertain: state.podState?.needsCommsRecovery == true,
            reservoirLevel: state.reservoirLevel?.pumpReservoirLevel
        )
    }

    private func device(for state: OmniPumpManagerState) -> HKDevice {
        if let podState = state.podState {
            return HKDevice(
                name: pluginIdentifier,
                manufacturer: "Insulet",
                model: state.podType.modelName,
                hardwareVersion: String(state.podType.rawValue),
                firmwareVersion: podState.firmwareVersion + " " + podState.iFirmwareVersion,
                softwareVersion: String(OmnipodKitVersionNumber),
                localIdentifier: String(format:"%04X", podState.address),
                udiDeviceIdentifier: nil
            )
        } else {
            return HKDevice(
                name: pluginIdentifier,
                manufacturer: "Insulet",
                model: state.podType.modelName,
                hardwareVersion: nil,
                firmwareVersion: nil,
                softwareVersion: String(OmnipodKitVersionNumber),
                localIdentifier: nil,
                udiDeviceIdentifier: nil
            )
        }
    }

    private func basalDeliveryState(for state: OmniPumpManagerState, at date: Date = Date()) -> PumpManagerStatus.BasalDeliveryState {
        switch podCommState(for: state) {
        case .fault:
            return .pumpInoperable
        default:
            break
        }

        // Treat a non-active (setup incomplete) pod just like no pod
        guard let podState = state.podState, podState.isActive else {
            return .active(.distantPast)
        }

        switch state.suspendEngageState {
        case .engaging:
            return .suspending
        case .disengaging:
            return .resuming
        case .stable:
            break
        }

        switch state.tempBasalEngageState {
        case .engaging:
            return .initiatingTempBasal
        case .disengaging:
            return .cancelingTempBasal
        case .stable:
            if let tempBasal = podState.unfinalizedTempBasal, !tempBasal.isFinished(at: date) {
                return .tempBasal(DoseEntry(tempBasal))
            }
            switch podState.suspendState {
            case .resumed(let date):
                return .active(date)
            case .suspended(let date):
                return .suspended(date)
            }
        }
    }

    private func bolusState(for state: OmniPumpManagerState, at date: Date = Date()) -> PumpManagerStatus.BolusState {
        guard let podState = state.podState else {
            return .noBolus
        }

        switch state.bolusEngageState {
        case .engaging:
            return .initiating
        case .disengaging:
            return .canceling
        case .stable:
            if let bolus = podState.unfinalizedBolus, !bolus.isFinished(at: date) {
                return .inProgress(DoseEntry(bolus))
            }
        }
        return .noBolus
    }

    // Returns true if there an unfinishedDose for a manual bolus (independent of whether it is finished)
    private var hasUnfinalizedManualBolus: Bool {
        if let automatic = state.podState?.unfinalizedBolus?.automatic, !automatic {
            return true
        }
        return false
    }

    // Returns true if there an unfinishedDose for a manual temp basal (independent of whether it is finished)
    private var hasUnfinalizedManualTempBasal: Bool {
        if let automatic = state.podState?.unfinalizedTempBasal?.automatic, !automatic {
            return true
        }
        return false
    }

    // Returns a computed pod time based on the pod time in the last response
    private var podTime: TimeInterval {
        get {
            guard let podState = state.podState else {
                return 0
            }
            let elapsed = -(podState.podTimeUpdated?.timeIntervalSinceNow ?? 0)
            let podActiveTime = podState.podTime + elapsed
            return podActiveTime
        }
    }

    // Returns a suitable beep command MessageBlock based the current beep preferences and
    // whether there is an unfinializedDose for a manual temp basal &/or a manual bolus.
    private func beepMessageBlock(beepType: BeepType) -> MessageBlock? {
        guard state.confirmationBeeps.shouldBeepForManualCommand && !state.silencePod else {
            return nil
        }

        // Enable temp basal & basal completion beeps if there is a cooresponding manual unfinalizedDose
        let beepMessageBlock = BeepConfigCommand(
            beepType: beepType,
            tempBasalCompletionBeep: self.hasUnfinalizedManualTempBasal,
            bolusCompletionBeep: self.hasUnfinalizedManualBolus
        )

        return beepMessageBlock
    }

    /// Handles reconfiguring the pod for audible alerts and getting all the silencePod
    /// related variables updated when the silencePodEnd time has been reached.
    private func handleSilencePodEnd(session: PodCommsSession) {
        if let silencePodEnd = state.silencePodEnd, Date() >= silencePodEnd {
            log.default("@@@ handleSilencePodEnd: end time %{public}@ reached, disabling silence mode", String(describing: silencePodEnd))

            /// Use doSetSilencePod() to do all the hard work of resetting pod alerts to use audio beeps
            /// and updating the pod completion beep state for any active manual insulin delivery if needed.
            doSetSilencePod(session: session, silencePod: false, silencePodEnd: nil) { error in
                if let error = error {
                    self.log.default("@@@ handleSilencePodEnd: disable silence mode failed: %{public}@", error.localizedDescription)
                }
            }
        }
    }

    private func podCommState(for state: OmniPumpManagerState) -> PodCommState {
        guard let podState = state.podState else {
            return .noPod
        }
        guard !podState.isFaulted else {
            return .fault(podState.fault) // nil for activationTimeout and podIncompatible
        }

        if podState.isActive {
            return .active
        } else if !podState.isSetupComplete {
            return .activating
        }
        return .deactivating // Can't be reached and thus will never be returned
    }

    var podCommState: PodCommState {
        return podCommState(for: state)
    }

    var podActivatedAt: Date? {
        return state.podState?.activatedAt
    }

    var podExpiresAt: Date? {
        return state.podState?.expiresAt
    }

    var hasActivePod: Bool {
        return state.hasActivePod
    }

    var hasSetupPod: Bool {
        return state.hasSetupPod
    }

    var hasPairedNonFaultedPod: Bool {
        return state.hasPairedNonFaultedPod
    }

    // If time remaining is negative, the pod has been expired for that amount of time.
    var podTimeRemaining: TimeInterval? {
        guard let expiresAt = state.podState?.expiresAt else { return nil }
        return expiresAt.timeIntervalSince(dateGenerator())
    }

    private var shouldWarnPodEOL: Bool {
        let eolDisplayActiveTime = Pod.timeRemainingWarningThreshold + (state.scheduledExpirationReminderOffset ?? 0.0)
        guard let podTimeRemaining = podTimeRemaining,
              podTimeRemaining > 0 && podTimeRemaining <= eolDisplayActiveTime else
        {
            return false
        }

        return true
    }

    var durationBetweenLastPodCommAndActivation: TimeInterval? {
        guard let lastPodCommDate = state.podState?.lastInsulinMeasurements?.validTime,
              let activationTime = podActivatedAt else
        {
            return nil
        }

        return lastPodCommDate.timeIntervalSince(activationTime)
    }

    var beepPreference: BeepPreference {
        get {
            return state.confirmationBeeps
        }
    }

    var silencePod: Bool {
        get {
            return state.silencePod
        }
    }

    var silencePodEnd: Date? {
        get {
            return state.silencePodEnd
        }
    }

    // From last status response
    var reservoirLevel: PodReservoirLevel? {
        return state.reservoirLevel
    }

    var podTotalDelivery: HKQuantity? {
        guard let delivery = state.podState?.lastInsulinMeasurements?.delivered else {
            return nil
        }
        return HKQuantity(unit: .internationalUnit(), doubleValue: delivery)
    }

    var lastStatusDate: Date? {
        guard let date = state.podState?.lastInsulinMeasurements?.validTime else {
            return nil
        }
        return date
    }

    var defaultExpirationReminderOffset: TimeInterval {
        set {
            setState { (state) in
                state.defaultExpirationReminderOffset = newValue
            }
        }
        get {
            state.defaultExpirationReminderOffset
        }
    }

    var lowReservoirReminderValue: Double {
        set {
            setState { (state) in
                state.lowReservoirReminderValue = newValue
            }
        }
        get {
            state.lowReservoirReminderValue
        }
    }

    var defaultLowReservoirReminderValue: Double {
        set {
            setState { (state) in
                state.defaultLowReservoirReminderValue = newValue
            }
        }
        get {
            state.defaultLowReservoirReminderValue
        }
    }

    var podAttachmentConfirmed: Bool {
        set {
            setState { (state) in
                state.podAttachmentConfirmed = newValue
            }
        }
        get {
            state.podAttachmentConfirmed
        }
    }

    var initialConfigurationCompleted: Bool {
        set {
            setState { (state) in
                state.initialConfigurationCompleted = newValue
            }
        }
        get {
            state.initialConfigurationCompleted
        }
    }

    var expiresAt: Date? {
        return state.podState?.expiresAt
    }

    /// Enforces the base Pod Keep Alive mode for all BLE pods
    var podKeepAlive: PodKeepAlive {
        get {
            return state.podKeepAlive
        }
        set {
            let newValueToSet: PodKeepAlive
            let defaultPKA = defaultPodKeepAliveValue(podType: self.state.podType)
            if newValue == .disabled && defaultPKA != .disabled {
                log.debug("@@@ Setting podKeepAlive to default %{public}@", String(describing: defaultPKA))
                newValueToSet = defaultPKA
            } else {
                newValueToSet = newValue /// set podKeepAlive to the requested value
            }

            if newValueToSet == state.podKeepAlive {
                log.debug("@@@ initializing podKeepAlive to %{public}@", String(describing: newValueToSet))
            } else {
                log.debug("@@@ changing podKeepAlive from %{public}@ to %{public}@",
                          String(describing: state.podKeepAlive), String(describing: newValueToSet))
            }
            if state.podKeepAlive == .rileyLink && newValueToSet != .rileyLink {
                /// Switching away from using RileyLinks, disconnect the devices
                disconnectRileyLinkDevices()
            }

            setState { (state) in
                state.podKeepAlive = newValueToSet
            }

            /// Now handle all the setup/teardown for timer based pod keep alive modes for the new value
            setPodKeepAliveTimerState()

            /// Reset the BluetoothManager podKeepAliveKeepsConnectedInBackground var for managing pod connections
            (podComms as? BlePodComms)?.setPodKeepAliveKeepsConnectedInBackground(newValueToSet.keepsPodConnectedInBackground)

            /// If pod keep alive value is now rileyLink, update our RL connections
            if newValueToSet == .rileyLink {
                updateRLConnectionStatus()
            }
        }
    }

    func buildPumpStatusHighlight(for state: OmniPumpManagerState, andDate date: Date = Date()) -> PumpStatusHighlight? {
        if state.podState?.needsCommsRecovery == true {
            return PumpStatusHighlight(
                localizedMessage: LocalizedString("Comms Issue", comment: "Status highlight that delivery is uncertain."),
                imageName: "exclamationmark.circle.fill",
                state: .critical)
        }

        switch podCommState(for: state) {
        case .activating:
            return PumpStatusHighlight(
                localizedMessage: LocalizedString("Finish Setup", comment: "Status highlight that when pod is activating."),
                imageName: "exclamationmark.circle.fill",
                state: .warning)
        case .deactivating:
            return PumpStatusHighlight(
                localizedMessage: LocalizedString("Finish Deactivation", comment: "Status highlight that when pod is deactivating."),
                imageName: "exclamationmark.circle.fill",
                state: .warning)
        case .noPod:
            return PumpStatusHighlight(
                localizedMessage: LocalizedString("No Pod", comment: "Status highlight that when no pod is paired."),
                imageName: "exclamationmark.circle.fill",
                state: .warning)
        case .fault(let detail):
            var message = LocalizedString("Pod Error", comment: "Status highlight message for other alarm.")
            guard let detail = detail else {
                return PumpStatusHighlight(
                    localizedMessage: message,
                    imageName: "exclamationmark.circle.fill",
                    state: .critical)
            }
            switch detail.faultEventCode.faultType {
            case .reservoirEmpty:
                message = LocalizedString("No Insulin", comment: "Status highlight message for emptyReservoir alarm.")
            case .exceededMaximumPodLife80Hrs:
                message = LocalizedString("Pod Expired", comment: "Status highlight message for podExpired alarm.")
            case .occluded:
                message = LocalizedString("Pod Occlusion", comment: "Status highlight message for occlusion alarm.")
            default:
                break
            }
            return PumpStatusHighlight(
                localizedMessage: message,
                imageName: "exclamationmark.circle.fill",
                state: .critical)
        case .active:
            if let reservoirPercent = state.reservoirLevel?.percentage, reservoirPercent == 0 {
                return PumpStatusHighlight(
                    localizedMessage: LocalizedString("No Insulin", comment: "Status highlight that a pump is out of insulin."),
                    imageName: "exclamationmark.circle.fill",
                    state: .critical)
            } else if state.podState?.isSuspended == true {
                return PumpStatusHighlight(
                    localizedMessage: LocalizedString("Insulin Suspended", comment: "Status highlight that insulin delivery was suspended."),
                    imageName: "pause.circle.fill",
                    state: .warning)
            } else if isSignalLost(at: date, lastPodUpdate: state.podState?.podTimeUpdated) {
                return PumpStatusHighlight(
                    localizedMessage: LocalizedString("Signal Loss", comment: "Status highlight when communications with the pod haven't happened recently."),
                    imageName: "exclamationmark.circle.fill",
                    state: .critical)
            } else if isRunningManualTempBasal(for: state) {
                return PumpStatusHighlight(
                    localizedMessage: LocalizedString("Manual Basal", comment: "Status highlight when manual temp basal is running."),
                    imageName: "exclamationmark.circle.fill",
                    state: .warning)
            }
            return nil
        }
    }

    /// Signal loss is defined as not having seen a pod response in over 12 minutes.
    private func isSignalLost(at date: Date, lastPodUpdate: Date?) -> Bool {
        let timeSinceLastResponse = date.timeIntervalSince(lastPodUpdate ?? .distantPast)
        return timeSinceLastResponse > .minutes(12)
    }

    func isRunningManualTempBasal(for state: OmniPumpManagerState) -> Bool {
        if let tempBasal = state.podState?.unfinalizedTempBasal, !tempBasal.isFinished(), !tempBasal.automatic {
            return true
        }
        return false
    }

#if os(iOS)
    var reservoirLevelHighlightState: ReservoirLevelHighlightState? {
        guard let reservoirLevel = reservoirLevel else {
            return nil
        }

        switch reservoirLevel {
        case .aboveThreshold:
            return .normal
        case .valid(let value):
            if value > state.lowReservoirReminderValue {
                return .normal
            } else if value > 0 {
                return .warning
            } else {
                return .critical
            }
        }
    }
#endif

    func buildPumpLifecycleProgress(for state: OmniPumpManagerState) -> PumpLifecycleProgress? {
        switch podCommState {
        case .active:
            if shouldWarnPodEOL,
               let podTimeRemaining = podTimeRemaining
            {
                let percentCompleted = max(0, min(1, (1 - (podTimeRemaining / Pod.nominalPodLife))))
                return PumpLifecycleProgress(percentComplete: percentCompleted, progressState: .warning)
            } else if let podTimeRemaining = podTimeRemaining, podTimeRemaining <= 0 {
                // Pod is expired
                return PumpLifecycleProgress(percentComplete: 1, progressState: .critical)
            }
            return nil
        case .fault(let detail):
            if let detail = detail,
               detail.faultEventCode.faultType == FaultEventCode.FaultEventType.exceededMaximumPodLife80Hrs
            {
                return PumpLifecycleProgress(percentComplete: 100, progressState: .critical)
            } else {
                if shouldWarnPodEOL,
                   let durationBetweenLastPodCommAndActivation = durationBetweenLastPodCommAndActivation
                {
                    let percentCompleted = max(0, min(1, durationBetweenLastPodCommAndActivation / Pod.nominalPodLife))
                    return PumpLifecycleProgress(percentComplete: percentCompleted, progressState: .dimmed)
                }
            }
            return nil
        case .noPod, .activating, .deactivating:
            return nil
        }
    }

    var podType: PodType {
        set {
            assert(state.podState == nil) // switching pod type only allowed with no pod

            if state.podType == unknownOmnipodType {
                log.info("Setting OmniPumpManager podType to %{public}@", newValue.briefName)
            } else if state.podType != newValue {
                log.info("Changing OmniPumpManager podType from %{public}@ to %{public}@", state.podType.briefName, newValue.briefName)
            } else if newValue == omnipod5Type {
                log.info("OmniPumpManager podType resetting %{public}@ state", omnipod5Type.briefName)
            } else {
                log.info("OmniPumpManager podType remains %{public}@", newValue.briefName)
                return
            }

            forgetBluetoothConnections()

            let podComms: PodComms
            switch newValue {
            case erosType:
                let erosPodComms = ErosPodComms.init(podState: nil, podType: newValue)
                podComms = erosPodComms
            case dashType, omnipod5Type:
                let blePodComms = BlePodComms.init(podState: nil, podType: newValue, myId: state.controllerId, podId: state.podId)
                podComms = blePodComms
            default:
                podComms = PodComms(podState: nil, podType: newValue)
            }

            self.lockedPodComms = Locked(podComms)
            self.localizedTitle = newValue.description // set the OmniSettingsView title

            setState { (state) in
                state.podType = newValue
            }

            /// Pod keep alives are always disabled when switching to a new pod type
            self.podKeepAlive = .disabled

            finishInit(podType: newValue)

            self.prepForNewPod() // reset the Id's as appropriate for the new pod type
        }
        get {
            state.podType
        }
    }

    /// Running with a pod that does not have silent beep support (e.g., a "black dot" O5)
    var noSilentBeep: Bool {
        return state.podState?.noSilentBeep == true
    }

    // Reset all the per pod state kept in pump manager state which doesn't span pods
    fileprivate func resetPerPodPumpManagerState() {

        // Reset any residual per pod slot based pump manager alerts
        // (i.e., all but timeOffsetChangeDetected which isn't actually used)
        let podAlerts = state.activeAlerts.filter { $0 != .timeOffsetChangeDetected }
        for alert in podAlerts {
            self.retractAlert(alert: alert)
        }

        self.setState { (state) in
            // Reset alertsWithPendingAcknowledgment which are all pod slot based
            state.alertsWithPendingAcknowledgment = []

            // Reset other miscellaneous state variables that are actually per pod
            state.podAttachmentConfirmed = false
            state.acknowledgedTimeOffsetAlert = false
        }
    }


    // MARK: - Pod comms

    /// Refresh the cached O5 controllerId / podId from the cert store after the
    /// user has fetched or imported a new certificate. Only valid before a pod
    /// session exists; rotating these mid-session would orphan a live pod since
    /// the values are baked into the session keys derived at pairing time.
    func refreshO5IdsFromCertStore() {
        guard state.podType.isO5, state.podState == nil else { return }
        prepForNewPod()
    }

    private func prepForNewPod() {

        let podType = state.podType
        setState { state in
            state.previousPodState = Self.previousPod(retiring: state.podState, current: state.previousPodState)

            switch podType {
            case erosType:
                // Eros doesn't use these id's
                state.controllerId = 0
                state.podId = 0
                self.log.info("@@@ prepForNewPod: resetting controllerId and podId for Eros pod")

            case dashType, omnipod5Type:
                // nextIds() will verify any existing O5 ids and then (re)set the
                // controllerId as needed and advance podId to the next in the rotation.
                (state.controllerId, state.podId) = nextIds(podType: podType, controllerId: state.controllerId, podId: state.podId)
                self.log.info("@@@ prepForNewPod: set controllerId to 0x%08X and podId to 0x%08X", state.controllerId, state.podId)

            default:
                // Reset the id's so they will be initialized when the pod type is selected.
                state.controllerId = 0
                state.podId = 0
                self.log.info("@@@ prepForNewPod: resetting controllerId and podId")
            }
        }

        // This call will set the PodComms podState to nil and the PodCommDelegate will then be called from there with a
        // nil PodComms PodState which will then invoke updatePodStateFromPodComms(nil) to set self.state.podState to nil.
        self.podComms.prepForNewPod(myId: self.state.controllerId, podId: self.state.podId)
    }

    func forgetPod(completion: @escaping () -> Void) {
        forgetPod(bookingDiscardedDosing: true, completion: completion)
    }

    /// Without `bookingDiscardedDosing`, another controller ended the pod and booked its last delivery
    /// (OmniPumpManager+DeviceHandoff).
    func forgetPod(bookingDiscardedDosing: Bool, completion: @escaping () -> Void) {

        if bookingDiscardedDosing {
            self.podComms.handleDiscardedPodDosing(podTime: podTime, reservoirLevel: reservoirLevel?.rawValue)
        }

        if let podState = state.podState {
            reportPodEnded(podState)
        }

        // The pod's fault alert and its repeating reminder go with the pod.
        if let fault = state.podState?.fault {
            let retracted = Self.podFaultAlertIdentifiers(managerIdentifier: pluginIdentifier, fault: fault)
            pumpDelegate.notify { delegate in
                for identifier in retracted {
                    await delegate?.retractAlert(identifier: identifier)
                }
            }
        }

        self.podComms.forgetPod()

        self.resetPerPodPumpManagerState()

        if let dosesToStore = state.podState?.dosesToStore {
            store(doses: dosesToStore, completion: { error in
                self.setState({ (state) in
                    if error != nil {
                        state.unstoredDoses.append(contentsOf: dosesToStore)
                    }
                })
                self.prepForNewPod()
                completion()
            })
        } else {
            prepForNewPod()
            completion()
        }
    }

    /// Reports the end of a pod's life as a pump event and an analytics event.
    private func reportPodEnded(_ podState: PodState) {
        let lifetime: TimeInterval
        if let faultTime = podState.fault?.faultEventTimeSinceActivation {
            /// Since the pod has a valid faultEventTimeSinceActivation, use this rather than the pod's time.
            /// Reset type pod faults return atypical fault time values that will not be considered valid on decode.
            lifetime = faultTime
        } else {
            /// Otherwise use the always increasing podTime to compute the pod’s
            /// lifetime for reset pod faults, deactivated pods, or discarded pods.
            let elapsed = -(podState.podTimeUpdated?.timeIntervalSinceNow ?? 0)
            lifetime = podState.podTime + elapsed
        }
        var properties: [AnyHashable: Any] = [
            "podType": podState.podType.briefName,
            "lifetimeHours": (lifetime.hours * 10).rounded() / 10,
        ]
        if let fault = podState.fault {
            properties["reason"] = "fault"
            properties["faultCode"] = String(format: "0x%02X", fault.faultEventCode.rawValue)
        } else if podState.deliveryStoppedAt != nil {
            properties["reason"] = "deactivated"
        } else {
            properties["reason"] = "discarded"
        }

        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour]
        formatter.unitsStyle = .abbreviated
        let title = String(format: LocalizedString("Pod Removed after %@", comment: "Pump event title when a pod ends (1: pod lifetime)"), formatter.string(from: lifetime) ?? "")

        pumpDelegate.notify { (delegate) in
            let date = Date()
            let event = NewPumpEvent(date: date, dose: nil, raw: "Pod Removed \(date)".data(using: .utf8)!, title: title, type: .pumpRemoved)
            try? await delegate?.pumpManager(self, hasNewPumpEvents: [event], lastReconciliation: self.lastSync, replacePendingEvents: false)
            delegate?.deviceManager(self, recordAnalyticsEvent: "Pod Ended", properties: properties)
        }
    }

    // Stop using OmnipodKit altogether: release Bluetooth and any RileyLinks, then ask the delegate to remove us.
    public func delete() async {
        lockedIsDeactivating.value = true
        forgetBluetoothConnections()
        await pumpManagerDelegate?.pumpManagerWantsDeletion(self)
    }

    /// Forget all Bluetooth connections. For BLE pods call
    /// blePodComms.forgetBluetoothManager() to avoid future
    /// "Bluetooth use unsupported on this device" errors.
    /// For Eros pods or if using Pod Keep Alive RileyLink mode,
    /// call disconnectRileyLinkDevices() to release the RLs.
    func forgetBluetoothConnections() {
        if let blePodComms = self.lockedPodComms.value as? BlePodComms {
            blePodComms.forgetBluetoothManager()
        }
        if state.podType.isEros || state.podKeepAlive == .rileyLink {
            disconnectRileyLinkDevices()
        }
    }


    // MARK: Testing

    /// The simulator has no Bluetooth, so pod commands are mocked there,
    /// unless a CoreBluetooth bridge (ImpossiBLE, serving the pod simulator)
    /// gives a BLE pod one to talk to. Nothing simulates a RileyLink.
    var mocksPod: Bool {
        #if targetEnvironment(simulator)
        return state.podType.isEros || NSClassFromString("CBSPeripheral") == nil
        #else
        return false
        #endif
    }

    #if targetEnvironment(simulator)
    private func jumpStartPod(address: UInt32, lotNo: UInt32, lotSeq: UInt32, fault: DetailedStatus? = nil, startDate: Date? = nil, mockFault: Bool) {
        let start = startDate ?? Date()
        let fakeLtk = Data(hexadecimalString: "fedcba98765432100123456789abcdef")!
        var podState = PodState(address: address, firmwareVersion: "jumpstarted", iFirmwareVersion: "jumpstarted", lotNo: lotNo, lotSeq: lotSeq, insulinType: insulinType ?? .novolog, podType: state.podType, ltk: fakeLtk, bleIdentifier: "0000-0000", setupUnitsDelivered: Pod.primeUnits)

        podState.setupProgress = .podPaired
        podState.activatedAt = start
        podState.expiresAt = start + .hours(72)

        let fault = mockFault ? try? DetailedStatus(encodedData: Data(hexadecimalString: "020f0000000900345c000103ff0001000005ae056029")!) : nil
        podState.fault = fault

        let podComms: PodComms
        if state.podType.isEros {
            let erosPodComms = ErosPodComms.init(podState: podState, podType: state.podType)
            podComms = erosPodComms
        } else {
            let blePodComms = BlePodComms.init(podState: podState, podType: state.podType, myId: state.controllerId, podId: state.podId)
            podComms = blePodComms
        }

        self.lockedPodComms = Locked(podComms)
        self.localizedTitle = state.podType.description

        finishInit(podType: state.podType)

        self.resetPerPodPumpManagerState()

        setState({ (state) in
            state.updatePodStateFromPodComms(podState)
            state.scheduledExpirationReminderOffset = state.defaultExpirationReminderOffset
        })
    }
    #endif


    // MARK: - Pairing

    // Called on the main thread. `acceptingNonInsuletCertificate` applies only to this attempt.
    func pairAndPrime(acceptingNonInsuletCertificate: Bool = false, completion: @escaping (PumpManagerResult<TimeInterval>) -> Void) {

        guard state.podType != unknownOmnipodType else {
            completion(.failure(.configuration(OmniPumpManagerError.podTypeNotConfigured)))
            return
        }

        guard let insulinType = insulinType else {
            completion(.failure(.configuration(OmniPumpManagerError.insulinTypeNotConfigured)))
            return
        }

        #if targetEnvironment(simulator)
        if self.mocksPod {
            // If we're in the simulator, create a mock PodState
            let mockFaultDuringPairing = false
            let mockCommsErrorDuringPairing = false
            let mockStartDate = Date()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(2)) {
                if self.state.podType.isEros {
                    let address: UInt32 = self.state.podState?.address ?? 0x1f1f1f1f
                    self.jumpStartPod(address: address, lotNo: 135601809, lotSeq: 0800525, startDate: mockStartDate, mockFault: mockFaultDuringPairing)
                } else {
                    let address: UInt32 = self.state.podState?.address ?? 0x17171717
                    self.jumpStartPod(address: address, lotNo: 135601809, lotSeq: 0800525, startDate: mockStartDate, mockFault: mockFaultDuringPairing)
                }
                let fault: DetailedStatus? = self.setStateWithResult({ (state) in
                    var podState = state.podState
                    podState?.setupProgress = .priming
                    state.updatePodStateFromPodComms(podState)
                    return state.podState?.fault
                })
                if let fault = fault {
                    completion(.failure(PumpManagerError.deviceState(PodCommsError.podFault(fault: fault))))
                } else if mockCommsErrorDuringPairing {
                    completion(.failure(PumpManagerError.communication(PodCommsError.noResponse)))
                } else {
                    let mockPrimeDuration = TimeInterval(.seconds(3))
                    completion(.success(mockPrimeDuration))
                }
            }
            return
        }
        #endif

        /// Calls the completion handler for a failure with an appropriate PumpManagerError value
        func completionFailure(_ error: LocalizedError?) {
            if self.state.podState?.isFaulted == true {
                /// If the pod has faulted, return as a non-recoverable deviceState error
                completion(.failure(.deviceState(error)))
            } else {
                /// Other errors are returned as a potentially recoverable communication error
                completion(.failure(.communication(error)))
            }
        }

        // Runs the priming session on the paired pod
        let primeSession = { (result: PodComms.SessionRunResult) in
            switch result {
            case .success(let session):
                // We're on the session queue
                session.assertOnSessionQueue()

                self.log.default("Beginning pod prime")

                // Clean up any previously un-stored doses if needed
                let unstoredDoses = self.state.unstoredDoses
                if self.store(doses: unstoredDoses, in: session) {
                    self.setState({ (state) in
                        state.unstoredDoses.removeAll()
                    })
                }

                do {
                    let primeFinishedAt = try session.prime()
                    completion(.success(primeFinishedAt))
                } catch let error {
                    completionFailure(error as? LocalizedError)
                }
            case .failure(let error):
                completionFailure(error)
            }
        }

        // Return true if not yet paired
        let needsPairing = setStateWithResult({ (state) -> Bool in
            guard let podState = state.podState else {
                // Needs pairing with no podState which indicates that
                // the AssignAddress command has not run successfully.
                return true
            }

            // Use setupProgress.isPaired to test if the SetupPod command has
            // been run which advances setupProgress upon successful completion.
            return podState.setupProgress.isPaired == false
        })

        // Common code that invokes blePairAndSetupPod and then a primingSession if successful
        func blePairSetupPrimePod(blePodComms: BlePodComms) {
            blePodComms.blePairAndSetupPod(timeZone: .currentFixed, insulinType: insulinType, acceptingNonInsuletCertificate: acceptingNonInsuletCertificate, messageLogger: self) { (result) in
                switch result {
                case .success:
                    // Calls completion
                    primeSession(result)
                case .failure(let error):
                    self.log.error("blePairAndSetupAndPrimePod failed with %{public}@", String(describing: error))
                    completionFailure(error)
                }
            }
        }

        // If an O5, verify we have the needed O5 certificate data before starting
        if state.podType.isO5 && !O5CertificateStore.contains(state.controllerId) {
            completion(.failure(.configuration(PodCommsError.noCertificateFound)))
            return
        }

        if needsPairing {

            self.log.default("Pairing pod before priming")

            if let erosPodComms = self.podComms as? ErosPodComms {
                // Create random address with 20 bits to match PDM, could easily use 24 bits instead.
                // This value is stashed the the OmnipodPumpManagerState as this value cannot vary
                // on consecutive Eros pairing attempts to avoid losing the pod in some situations.
                if self.state.pairingAttemptAddress == nil {
                    self.lockedState.mutate { (state) in
                        let upperByte = UInt32(erosType.topIdByte) << 24
                        state.pairingAttemptAddress = upperByte | (arc4random() & 0x000fffff)
                    }
                }

                let rileyLinkSelector = self.rileyLinkDeviceProvider.firstConnectedDevice
                erosPodComms.erosAssignAddressAndSetupPod(
                    address: self.state.pairingAttemptAddress!,
                    using: rileyLinkSelector,
                    timeZone: .currentFixed,
                    insulinType: insulinType,
                    messageLogger: self)
                { (result) in
                    switch result {
                    case .success:
                        self.lockedState.mutate { (state) in
                            state.pairingAttemptAddress = nil
                        }

                        // Have new podState, reset all the per pod pump manager state
                        self.resetPerPodPumpManagerState()

                        self.pumpDelegate.notify { (delegate) in
                            await delegate?.pumpManagerPumpWasReplaced(self)
                        }

                        // Calls completion
                        primeSession(result)
                    case .failure(let error):
                        completionFailure(error)
                    }
                }
            } else if let blePodComms = self.podComms as? BlePodComms {
                if state.podState != nil {
                    // Already have a podState, but pairing not yet complete
                    blePairSetupPrimePod(blePodComms: blePodComms)
                } else {
                    blePodComms.connectToNewPod { result in
                        switch result {
                        case .failure(let error):
                            completionFailure(error as? LocalizedError)
                        case .success:
                            // Have new podState, reset all the per pod pump manager state
                            self.resetPerPodPumpManagerState()

                            // Set the default Pod Keep Alive for all BLE pods
                            let defaultPKA = defaultPodKeepAliveValue(podType: self.state.podType)
                            if self.state.podKeepAlive == .disabled && defaultPKA != .disabled {
                                self.log.debug("@@@ Setting default pod keep alive to %{public}@", String(describing: defaultPKA))
                                self.podKeepAlive = defaultPKA
                            }

                            self.pumpDelegate.notify { (delegate) in
                                await delegate?.pumpManagerPumpWasReplaced(self)
                            }

                            blePairSetupPrimePod(blePodComms: blePodComms)
                        }
                    }
                }
            } else {
                completion(.failure(.configuration(OmniPumpManagerError.podTypeNotConfigured)))
            }
        } else {
            self.log.default("Pod already paired. Continuing.")

            // Resuming the pod setup, try to ensure pod comms will work right away
            self.resumingPodSetup()

            self.runSession(withName: "Prime pod") { (result) in
                // Calls completion
                primeSession(result)
            }
        }
    }

    // Called on the main thread
    func insertCannula(completion: @escaping (Result<TimeInterval,OmniPumpManagerError>) -> Void) {
        
        #if targetEnvironment(simulator)
        if self.mocksPod {
            let mockDelay = TimeInterval(seconds: 3)
            let mockFaultDuringInsertCannula = false
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + mockDelay) {
                let result = self.setStateWithResult({ (state) -> Result<TimeInterval,OmniPumpManagerError> in
                    if mockFaultDuringInsertCannula {
                        let fault = try! DetailedStatus(encodedData: Data(hexadecimalString: "020d0000000e00c36a020703ff020900002899080082")!)
                        var podState = state.podState
                        podState?.fault = fault
                        state.updatePodStateFromPodComms(podState)
                        return .failure(OmniPumpManagerError.communication(PodCommsError.podFault(fault: fault)))
                    }

                    // Mock success
                    var podState = state.podState
                    podState?.setupProgress = .completed
                    state.updatePodStateFromPodComms(podState)
                    return .success(mockDelay)
                })

                completion(result)
            }
            return
        }
        #endif
        let preError = setStateWithResult({ (state) -> OmniPumpManagerError? in
            guard let podState = state.podState, podState.readyForCannulaInsertion else
            {
                return .notReadyForCannulaInsertion
            }

            if !podState.setupProgress.needsCannulaInsertion {
                self.log.debug("### Skipping return of unneeded 'Pod already paired' error")
            }

            state.scheduledExpirationReminderOffset = state.defaultExpirationReminderOffset
            state.lowReservoirReminderValue = state.defaultLowReservoirReminderValue

            if let silencePodEnd = state.silencePodEnd, silencePodEnd <= Date() {
                /// The silencePodEnd time has been reached before we are about to the
                /// cannula insertion which does the initial alert programming for the new pod.
                /// Update our silencePod state and the pod will be initialized for non-silent alerts.
                state.silencePod = false
                state.silencePodEnd = nil
            }

            return nil
        })

        if let error = preError {
            completion(.failure(.state(error)))
            return
        }

        let timeZone = self.state.timeZone

        self.runSession(withName: "Insert cannula") { (result) in
            switch result {
            case .success(let session):
                if self.state.podState?.setupProgress.cannulaInsertionSuccessfullyStarted == true {
                    // Resuming the pod setup, try to ensure pod comms will work right away
                    self.resumingPodSetup()
                }
                do {
                    if self.state.podState?.setupProgress.needsInitialBasalSchedule == true {
                        let scheduleOffset = timeZone.scheduleOffset(forDate: Date())
                        try session.programInitialBasalSchedule(self.state.basalSchedule, scheduleOffset: scheduleOffset)

                        session.dosesForStorage() { (doses) -> Bool in
                            return self.store(doses: doses, in: session)
                        }
                    }

                    var alerts: [PodAlert] = []
                    let silencePod = self.state.silencePod
                    if self.state.defaultExpirationReminderOffset > 0 {
                        let expirationReminderTime = Pod.nominalPodLife - self.state.defaultExpirationReminderOffset
                        alerts.append(.expirationReminder(offset: self.podTime, absAlertTime: expirationReminderTime, silent: silencePod))
                    }
                    if self.state.lowReservoirReminderValue > 0 {
                        alerts.append(.lowReservoir(units: self.state.lowReservoirReminderValue, silent: silencePod))
                    }
                    let finishWait = try session.insertCannula(optionalAlerts: alerts, silent: silencePod)
                    completion(.success(finishWait))
                } catch let error {
                    completion(.failure(.communication(error)))
                }
            case .failure(let error):
                completion(.failure(.communication(error)))
            }
        }
    }

    func checkCannulaInsertionFinished(completion: @escaping (OmniPumpManagerError?) -> Void) {
#if targetEnvironment(simulator)
        if self.mocksPod {
            completion(nil)
            return
        }
#endif
        self.runSession(withName: "Check cannula insertion finished") { (result) in
            switch result {
            case .success(let session):
                do {
                    try session.checkInsertionCompleted()
                    completion(nil)
                } catch let error {
                    self.log.error("Failed to fetch pod status: %{}@", String(describing: error))
                    completion(.communication(error))
                }
            case .failure(let error):
                self.log.error("Failed to fetch pod status: %{}@", String(describing: error))
                completion(.communication(error))
            }
        }
    }

    // Called when resuming a pod setup operation which sometimes can fail on the first pod command in various situations.
    // Attempting a getStatus and sleeping a couple of seconds on errors greatly improves the odds for first pod command success.
    func resumingPodSetup() {
        let sleepTime:UInt32 = 2

        if !hasConnection {
            self.log.debug("### Pod setup resume pod not connected, sleeping %d seconds", sleepTime)
            sleep(sleepTime)
        }

        guard state.podState?.setupProgress.isPaired == true else {
            self.log.debug("### Pod setup resume skipping getStatus as not yet paired")
            return
        }

        self.runSession(withName: "Resuming pod setup") { (result) in
            switch result {
            case .success(let session):
                let status = try? session.getStatus(noSeqGetStatus: true)
                if status == nil {
                    self.log.debug("### Pod setup resume getStatus failed, sleeping %d seconds", sleepTime)
                    sleep(sleepTime)
                }
            case .failure(let error):
                self.log.debug("### Pod setup resume session failure, sleeping %d seconds: %@", sleepTime, error.localizedDescription)
                sleep(sleepTime)
            }
        }
    }

    // If the last delivery status received is invalid or there is an unacknowledged command, execute a getStatus command
    // for the current PodCommsSession. If the getStatus fails, return its error to be passed on to the higher level.
    // Return nil if comms looks OK or the getStatus was successful.
    private func tryToValidateComms(session: PodCommsSession) -> LocalizedError? {

        // Since we're already connected for this session, have a delivery status, and no unacknowledged command, we're all good to go.
        if self.state.podState?.lastDeliveryStatusReceived != nil && self.state.podState?.unacknowledgedCommand == nil {
            return nil
        }

        // Attempt to do a getStatus to try to resolve any outstanding comms issues
        do {
            let _ = try session.getStatus()
            self.log.debug("### tryToValidateComms getStatus resolved all pending comms issues")
            return nil
        } catch let error {
            self.log.debug("### tryToValidateComms getStatus failed, returning: %@", error.localizedDescription)
            return error as? LocalizedError
        }
    }

    // Used to serialize a set of Pod Commands for a given session - vectors to correct version
    private func runSession(withName name: String, _ block: @escaping (_ result: PodComms.SessionRunResult) -> Void) {
        // A controller that has released the pod takes no commands until it takes control again.
        if state.podConnectionReleased {
            log.default("'%{public}@' refused — control of the pod is released", name)
            block(.failure(.podNotConnected))
            return
        }
        if let blePodComms = self.podComms as? BlePodComms {
            blePodComms.bleRunSession(withName: name, block)
        } else if let erosPodComms = self.podComms as? ErosPodComms {
            let device = self.rileyLinkDeviceProvider.firstConnectedDevice
            erosPodComms.erosRunSession(withName: name, using: device, block)
        } else {
            block(.failure(.diagnosticMessage(str: OmniPumpManagerError.podTypeNotConfigured.localizedDescription)))
        }
    }

    // Shared handler for getPodStatus() and post-connnect() that does a getStatus()
    // (unless canOptimize is true and a StatusResponse had been recently received)
    // and other associated actions that need to be regularly performed.
    // Returns the getStatus() StatusResponse when the command isn't skipped.
    fileprivate func handlePodUpdatesAsNeeded(session: PodCommsSession, canOptimize: Bool) -> StatusResponse? {

        // First see if a timed silence pod mode has ended
        handleSilencePodEnd(session: session)

        // Next do the getStatus() call unless we can optimize and it
        // has been less than optimizeInterval since the last response.
        let optimizeInterval = TimeInterval(seconds: 115)
        let timeSinceLastResponse = -(self.state.podState?.podTimeUpdated ?? .distantPast).timeIntervalSinceNow
        let status: StatusResponse?
        if canOptimize && timeSinceLastResponse < optimizeInterval {
            self.log.debug("### skipping getStatus() with last status %@ ago", timeSinceLastResponse.timeIntervalStr)
            status = nil
        } else {
            status = try? session.getStatus(noSeqGetStatus: true)
            if status == nil {
                // Had some comms error or perhaps a pod fault. Evaluate pod's
                // status in case it has change to trigger updates to clients.
                evaluateStatus()
            }
        }

        // Silence any pending acknowledged alerts
        silenceAcknowledgedAlerts()

        // If we have a status return or if the pod is currently faulted, store dosesForStorage — updates
        // lastPumpDataReportDate and saves any updated doses to the client, including the in-progress
        // bolus finalized by handlePodFault on a fault (upstream loopandlearn #99; supersedes our earlier
        // didReadStatus flush for the incomplete-dose-on-fault case).
        if status != nil || state.podState?.isFaulted == true {
            session.dosesForStorage() { (doses) -> Bool in
                return store(doses: doses, in: session)
            }
        }

        // Finally, issue a heartbeat if needed
        issueHeartbeatIfNeeded()

        return status
    }

    // MARK: - Pump Commands

    // Performs a pod get status and performs other associated actions.
    // If canOptimize, the getStatus can be skipped if a response has been recently returned.
    // The returned StatusResponse will be nil if getStatus() was skipped as an optimization.
    func getPodStatus(canOptimize: Bool = false,
                      completion: ((_ result: PumpManagerResult<StatusResponse?>) -> Void)? = nil)
    {

        // Don't use guard state.hasActivePod here as it prevents getPodStatus from working
        // after the pod has been paired, but before the pod setup process has been completed.
        // Instead just verify that the pod is at least paired and not faulted.
        guard hasPairedNonFaultedPod else {
            completion?(.failure(PumpManagerError.configuration(OmniPumpManagerError.noPodPaired)))
            return
        }

        self.runSession(withName: "Get pod status") { (result) in
            do {
                switch result {
                case .success(let session):
                    let status = self.handlePodUpdatesAsNeeded(session: session, canOptimize: canOptimize)
                    completion?(.success(status))
                case .failure(let error):
                    self.evaluateStatus()
                    throw error
                }
            } catch let error {
                completion?(.failure(.communication(error as? LocalizedError)))
                self.log.error("Failed to fetch pod status: %{public}@", String(describing: error))
            }
        }
    }

    func getDetailedStatus() async throws -> DetailedStatus {

        // Just verify we have a pod as detailed status reads on faulted or not fully setup pods.
        guard state.podState != nil else {
            throw PumpManagerError.configuration(OmniPumpManagerError.noPodPaired)
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.runSession(withName: "Get detailed status") { (result) in
                do {
                    switch result {
                    case .success(let session):
                        self.handleSilencePodEnd(session: session)

                        let beepBlock = self.beepMessageBlock(beepType: .bipBip)
                        let detailedStatus = try session.getDetailedStatus(beepBlock: beepBlock)
                        session.dosesForStorage({ (doses) -> Bool in
                            self.store(doses: doses, in: session)
                        })
                        continuation.resume(returning: detailedStatus)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                } catch let error {
                    self.log.error("Failed to fetch detailed status: %{public}@", String(describing: error))
                    continuation.resume(throwing: PumpManagerError.communication(error as? LocalizedError))
                }
            }
        }
    }

    func acknowledgePodAlerts(_ alertsToAcknowledge: AlertSet, completion: @escaping (_ alerts: AlertSet?) -> Void) {
        guard self.hasActivePod else {
            completion(nil)
            return
        }

        self.runSession(withName: "Acknowledge Alerts") { (result) in
            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure:
                completion(nil)
                return
            }

            self.handleSilencePodEnd(session: session)
            do {
                let beepBlock = self.beepMessageBlock(beepType: .bipBip)
                let alerts = try session.acknowledgeAlerts(alerts: alertsToAcknowledge, beepBlock: beepBlock)
                completion(alerts)
            } catch {
                completion(nil)
            }
        }
    }

    func setTime(completion: @escaping (OmniPumpManagerError?) -> Void) {

        let timeZone = TimeZone.currentFixed
#if targetEnvironment(simulator)
        if self.mocksPod {
            // Just update the pump manager state
            self.setState { (state) in
                state.timeZone = timeZone
            }
            completion(nil)
            return
        }
#endif
        // Just update the pump manager state if there is no active Pod
        guard self.hasActivePod else {
            self.setState { (state) in
                state.timeZone = timeZone
            }
            completion(nil)
            return
        }

        guard let podState = state.podState, podState.isSetupComplete else {
            // A cancel delivery command before pod setup is complete will fault the pod
            completion(.state(PodCommsError.setupNotComplete))
            return
        }

        guard podState.unfinalizedBolus?.isFinished() != false else {
            completion(.state(PodCommsError.unfinalizedBolus))
            return
        }

        self.runSession(withName: "Set time zone") { (result) in
            switch result {
            case .success(let session):
                do {
                    self.handleSilencePodEnd(session: session)

                    let beep = self.silencePod ? false : self.beepPreference.shouldBeepForManualCommand
                    let _ = try session.setTime(timeZone: timeZone, basalSchedule: self.state.basalSchedule, date: Date(), acknowledgementBeep: beep)
                    self.clearSuspendReminder()
                    self.setState { (state) in
                        state.timeZone = timeZone
                    }
                    completion(nil)
                } catch let error {
                    completion(.communication(error))
                }
            case .failure(let error):
                completion(.communication(error))
            }
        }
    }

    func setBasalSchedule(_ schedule: BasalSchedule, completion: @escaping (Error?) -> Void) {
        /// Trio doesn't enforce the maximum basal rates for the basal schedule and
        /// doesn't limit maximum basal rates settings based on the basal schedule.
        /// For now just disable this enforcement to match the previous behavior.
        //for entry in schedule.entries {
        //    guard entry.rate <= state.maxBasalRateUnitsPerHour else {
        //        completion(PumpManagerError.configuration(OmniPumpManagerError.invalidSetting))
        //        return
        //    }
        //}

        guard state.hasActivePod else {
            // If there's no active pod yet, just save the basal schedule
            self.setState { (state) in
                state.basalSchedule = schedule
            }
            completion(nil)
            return
        }

        guard state.podState?.setupProgress == .completed else {
            // A cancel delivery command before pod setup is complete will fault the pod
            completion(PumpManagerError.deviceState(PodCommsError.setupNotComplete))
            return
        }

        guard state.podState?.unfinalizedBolus?.isFinished() != false else {
            completion(PumpManagerError.deviceState(PodCommsError.unfinalizedBolus))
            return
        }

        let timeZone = self.state.timeZone

        self.runSession(withName: "Save Basal Profile") { (result) in
            do {
                switch result {
                case .success(let session):
                    if let error = self.tryToValidateComms(session: session) {
                        completion(error)
                        return 
                    }

                    self.handleSilencePodEnd(session: session)

                    let scheduleOffset = timeZone.scheduleOffset(forDate: Date())
                    let result = session.cancelDelivery(deliveryType: .all)
                    switch result {
                    case .certainFailure(let error):
                        throw error
                    case .unacknowledged(let error):
                        throw error
                    case .success:
                        break
                    }
                    let beep = self.silencePod ? false : self.beepPreference.shouldBeepForManualCommand
                    let _ = try session.setBasalSchedule(schedule: schedule, scheduleOffset: scheduleOffset, acknowledgementBeep: beep)
                    self.clearSuspendReminder()

                    self.setState { (state) in
                        state.basalSchedule = schedule
                    }
                    completion(nil)
                case .failure(let error):
                    throw error
                }
            } catch let error {
                self.log.error("Save basal profile failed: %{public}@", String(describing: error))
                completion(error)
            }
        }
    }

    // Called on the main thread.
    // The UI is responsible for serializing calls to this method;
    // it does not handle concurrent calls.
    func deactivatePod(completion: @escaping (OmniPumpManagerError?) -> Void) {
        #if targetEnvironment(simulator)
        if self.mocksPod {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(2)) {
                completion(nil)
            }
            return
        }
        #endif
        guard self.state.podState != nil else {
            completion(OmniPumpManagerError.noPodPaired)
            return
        }

        self.runSession(withName: "Deactivate pod") { (result) in
            switch result {
            case .success(let session):
                do {
                    try session.deactivatePod()
                    completion(nil)
                } catch let error {
                    completion(OmniPumpManagerError.communication(error))
                }
            case .failure(let error):
                completion(OmniPumpManagerError.communication(error))
            }
        }
    }

    func playTestBeeps() async throws {
        // Must have a paired non-faulted pod to configure beep options.
        guard hasPairedNonFaultedPod else {
            throw OmniPumpManagerError.noPodPaired
        }
        guard state.podState?.unfinalizedBolus?.scheduledCertainty == .uncertain || state.podState?.unfinalizedBolus?.isFinished() != false else {
            log.info("Skipping Play Test Beeps due to bolus still in progress.")
            throw PodCommsError.unfinalizedBolus
        }

        try await withCheckedThrowingContinuation { continuation in
            self.runSession(withName: "Play Test Beeps") { (result) in
                switch result {
                case .success(let session):
                    self.handleSilencePodEnd(session: session)

                    // preserve the pod's completion beep state which gets reset playing beeps
                    let enabled: Bool = self.silencePod ? false : self.beepPreference.shouldBeepForManualCommand
                    let result = session.beepConfig(
                        beepType: .bipBeepBipBeepBipBeepBipBeep,
                        tempBasalCompletionBeep: enabled && self.hasUnfinalizedManualTempBasal,
                        bolusCompletionBeep: enabled && self.hasUnfinalizedManualBolus
                    )

                    switch result {
                    case .success:
                        continuation.resume()
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func readPulseLog() async throws -> String {
        // Just verify we have a pod as readPodInfo works on faulted or not fully setup pods.
        guard let podState = state.podState else {
            throw OmniPumpManagerError.noPodPaired
        }

        guard podState.isFaulted || podState.unfinalizedBolus?.scheduledCertainty == .uncertain || podState.unfinalizedBolus?.isFinished() != false else
        {
            log.info("Skipping Read Pulse Log due to bolus still in progress.")
            throw PodCommsError.unfinalizedBolus
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.runSession(withName: "Read Pulse Log") { (result) in
                switch result {
                case .success(let session):
                    self.handleSilencePodEnd(session: session)

                    do {
                        // read the most recent 50 entries from the pulse log
                        let beepBlock = self.beepMessageBlock(beepType: .bipBeeeeep)
                        let podInfoResponse = try session.readPodInfo(podInfoResponseSubType: .pulseLogRecent, beepBlock: beepBlock)
                        guard let podInfoPulseLogRecent = podInfoResponse.podInfo as? PodInfoPulseLogRecent else {
                            self.log.error("Unable to decode PulseLogRecent: %s", String(describing: podInfoResponse))
                            throw PodCommsError.unexpectedResponse(response: .podInfoResponse)
                        }
                        let lastPulseNumber = Int(podInfoPulseLogRecent.indexLastEntry)
                        let str = pulseLogString(pulseLogEntries: podInfoPulseLogRecent.pulseLog, lastPulseNumber: lastPulseNumber)
                        continuation.resume(returning: str)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func readPulseLogPlus() async throws -> String {
        // Just verify we have a pod as readPodInfo works on faulted or not fully setup pods.
        guard let podState = state.podState else {
            throw OmniPumpManagerError.noPodPaired
        }
        guard podState.isFaulted || podState.unfinalizedBolus?.scheduledCertainty == .uncertain || podState.unfinalizedBolus?.isFinished() != false else
        {
            log.info("Skipping Read Pulse Log Plus due to bolus still in progress.")
            throw PodCommsError.unfinalizedBolus
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.runSession(withName: "Read Pulse Log Plus") { (result) in
                do {
                    switch result {
                    case .success(let session):
                        self.handleSilencePodEnd(session: session)

                        let beepBlock = self.beepMessageBlock(beepType: .bipBeeeeep)
                        let podInfoResponse = try session.readPodInfo(podInfoResponseSubType: .pulseLogPlus, beepBlock: beepBlock)
                        guard let podInfoPulseLogPlus = podInfoResponse.podInfo as? PodInfoPulseLogPlus else {
                            self.log.error("Unable to decode Pulse Log Plus: %s", String(describing: podInfoResponse))
                            throw PodCommsError.unexpectedResponse(response: .podInfoResponse)
                        }
                        let str = pulseLogPlusString(podInfoPulseLogPlus: podInfoPulseLogPlus)
                        continuation.resume(returning: str)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func readActivationTime() async throws -> String {
        // Just verify we have a pod as readPodInfo works on faulted or not fully setup pods.
        guard state.podState != nil else {
            throw OmniPumpManagerError.noPodPaired
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.runSession(withName: "Read Activation Time") { (result) in
                do {
                    switch result {
                    case .success(let session):
                        self.handleSilencePodEnd(session: session)

                        let beepBlock = self.beepMessageBlock(beepType: .beepBeep)
                        let podInfoResponse = try session.readPodInfo(podInfoResponseSubType: .activationTime, beepBlock: beepBlock)
                        guard let podInfoActivationTime = podInfoResponse.podInfo as? PodInfoActivationTime else {
                            self.log.error("Unable to decode Activation Time: %s", String(describing: podInfoResponse))
                            throw PodCommsError.unexpectedResponse(response: .podInfoResponse)
                        }
                        let str = activationTimeString(podInfoActivationTime: podInfoActivationTime)
                        continuation.resume(returning: str)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func readTriggeredAlerts() async throws -> String {
        // Just verify we have a pod as readPodInfo works on faulted or not fully setup pods.
        guard state.podState != nil else {
            throw OmniPumpManagerError.noPodPaired
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.runSession(withName: "Read Triggered Alerts") { (result) in
                do {
                    switch result {
                    case .success(let session):
                        self.handleSilencePodEnd(session: session)

                        let beepBlock = self.beepMessageBlock(beepType: .beepBeep)
                        let podInfoResponse = try session.readPodInfo(podInfoResponseSubType: .triggeredAlerts, beepBlock: beepBlock)
                        guard let podInfoTriggeredAlerts = podInfoResponse.podInfo as? PodInfoTriggeredAlerts else {
                            self.log.error("Unable to decode Read Triggered Alerts: %s", String(describing: podInfoResponse))
                            throw PodCommsError.unexpectedResponse(response: .podInfoResponse)
                        }
                        let str = triggeredAlertsString(podInfoTriggeredAlerts: podInfoTriggeredAlerts)
                        continuation.resume(returning: str)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                } catch let error {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func setConfirmationBeeps(newPreference: BeepPreference, completion: @escaping (OmniPumpManagerError?) -> Void) {

        // Just update the pump manager state if the pod is mocked, there is not a paired non-faulted pod or currently silenced
        let justUpdateState = mocksPod || !hasPairedNonFaultedPod || state.silencePod

        let name = String(format: "Set Beep Preference to %@", String(describing: newPreference))
        if justUpdateState {
            log.default("%{public}@ for internal state only", name)
            setState { state in
                state.confirmationBeeps = newPreference
            }
            completion(nil)
            return
        }

        self.runSession(withName: name) { (result) in
            switch result {
            case .success(let session):
                if let error = self.tryToValidateComms(session: session) {
                    completion(.communication(error))
                    return 
                }

                self.handleSilencePodEnd(session: session)

                /// If not currently silenced, update pod beep state for any in progress manual insulin delivery based on newPreference.
                /// If currently silenced, no need to do anything as any in progress manual insulin completion beeping is already disabled.
                if !self.silencePod {
                    let enabled = newPreference.shouldBeepForManualCommand
                    if let error = self.updateManualInsulinBeepState(session: session, enabled: enabled) {
                        completion(.communication(error))
                    } else {
                        self.setState { state in
                            state.confirmationBeeps = newPreference
                        }
                        completion(nil)
                    }
                }
            case .failure(let error):
                completion(.communication(error))
            }
        }
    }

    /// Enable/disable the Pod completion beep state for any in program unfinalized manual insulin delivery as needed
    private func updateManualInsulinBeepState(session: PodCommsSession, enabled: Bool) -> Error? {
        guard self.hasUnfinalizedManualTempBasal || self.hasUnfinalizedManualBolus else {
            return nil // no in progress manual insulin delivery, no updates needed
        }

        if noSilentBeep && !enabled {
            /// Can't use the beepConfig command to silently change the completion beep
            /// state on black dot O5 pods since noBeepNonCancel is non-silent on these pods.
            return nil /// better to do punt instead of using a command that will beep
        }

        let result = session.beepConfig(
            beepType: enabled ?  .bipBip : .noBeepNonCancel,
            tempBasalCompletionBeep: enabled && self.hasUnfinalizedManualTempBasal,
            bolusCompletionBeep: enabled && self.hasUnfinalizedManualBolus
        )

        switch result {
        case .success:
            return nil
        case .failure(let error):
            return error
        }
    }

    /// Called from UI when Silence Pod mode or the Silence Pod End time has changed.
    /// When the Silence Pod mode changes, handles reconfiguring all active pod alerts.
    func setSilencePod(silencePod: Bool, silencePodEnd: Date?, completion: @escaping (OmniPumpManagerError?) -> Void) {

        /// If a silencePodEnd is given, it must be in the future and silencePod must be enabled
        if let silencePodEnd = silencePodEnd, !(silencePodEnd > Date() && silencePod) {
            completion(OmniPumpManagerError.invalidSetting)
            return
        }

        // Just update the pump manager state if the pod is mocked, there is not a paired non-faulted pod
        // or if the Silence Pod state will not be changing.
        let justUpdateState = mocksPod || !hasPairedNonFaultedPod || state.silencePod == silencePod

        let name = String(format: "%@ Pod", silencePod ? "Silence" : "Unsilence")
        if justUpdateState {
            log.default("%{public}@", name)
            setState { state in
                state.silencePod = silencePod
                state.silencePodEnd = silencePodEnd
            }
            completion(nil)
            return
        }

        self.runSession(withName: name) { (result) in

            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure(let error):
                completion(.communication(error))
                return
            }

            if let error = self.tryToValidateComms(session: session) {
                completion(.communication(error))
                return 
            }
    
            self.doSetSilencePod(session: session, silencePod: silencePod, silencePodEnd: silencePodEnd, completion: completion)
        }
    }

    /// Do the actual work for setting or resetting Silence Pod mode which involves reprogramming all active pod alerts
    /// to either silence or audiable mode and updating the internal pump manager Silence Pod variables. Will also handle
    /// updating the pod's internal beep completion beep state for any in progress manual insulin delivery if needed.
    private func doSetSilencePod(session: PodCommsSession,
                                 silencePod: Bool,
                                 silencePodEnd: Date?,
                                 completion: @escaping (OmniPumpManagerError?) -> Void)
    {
        guard let configuredAlerts = state.podState?.configuredAlerts,
              let activeAlertSlots = state.podState?.activeAlertSlots,
              let reservoirLevel = state.podState?.lastInsulinMeasurements?.reservoirLevel?.rawValue else
        {
            log.error("Missing pod state!") // should never happen
            completion(OmniPumpManagerError.noPodPaired)
            return
        }

        let beepBlock: MessageBlock?
        if silencePod {
            /// Would like to try to disable completion beeps for any in-progress manual delivery w/o any beeping
            if noSilentBeep {
                /// Argh, .noBeepNonCancel is not silent for black dot O5 pods!
                /// Need to punt on trying to adjusting any in-progress manual delivery
                /// beep state or we'd incorrectly beep trying to update these values.
                beepBlock = nil
            } else {
                /// Disable completion beeps for any in-progress manual delivery w/o beeping
                beepBlock = BeepConfigCommand(beepType: .noBeepNonCancel)
            }
        } else {
            /// Switching out of silencePod mode, beeping behavior is now governed
            /// by the current beepPreference.shouldBeepForManualCommand value.
            let enabled = beepPreference.shouldBeepForManualCommand
            if noSilentBeep && !enabled {
                /// Argh, .noBeepNonCancel is not silent for black dot O5 pods!
                /// Need to punt on trying to adjusting any in-progress manual delivery
                /// beep state or we'd incorrectly beep trying to update these values.
                beepBlock = nil
            } else {
                /// Create a properly configured beepBlock that will optionally provide any needed command
                /// beeping as well as to enable/disable completion beeping for any in-progress manual delivery.
                beepBlock = BeepConfigCommand(
                    beepType: enabled ? .bipBip : .noBeepNonCancel,
                    tempBasalCompletionBeep: enabled && hasUnfinalizedManualTempBasal,
                    bolusCompletionBeep: enabled && hasUnfinalizedManualBolus
                )
            }
        }

        /// Don't actually use silent pod alerts on "black dot" pods as they will emit a bipBip instead of being silent
        let silentAlerts = silencePod && state.podState?.noSilentBeep == false

        let podAlerts = regeneratePodAlerts(silent: silentAlerts, configuredAlerts: configuredAlerts, activeAlertSlots: activeAlertSlots, currentPodTime: podTime, currentReservoirLevel: reservoirLevel)

        do {
            // Since non-responsive pod comms are currently only resolved for insulin related commands,
            // it's possible that a response from a previous successful pod alert configuration can be lost
            // and thus the alert won't get reset here when reconfiguring pod alerts with a new silence pod state.
            let acknowledgeAll = true   // protect against lost alert configuration response related issues
            try session.configureAlerts(podAlerts, acknowledgeAll: acknowledgeAll, beepBlock: beepBlock)
            setState { (state) in
                state.silencePod = silencePod
                state.silencePodEnd = silencePodEnd
            }
            completion(nil)
        } catch {
            log.error("Configure alerts %{public}@ failed: %{public}@", String(describing: podAlerts), String(describing: error))
            completion(.communication(error))
        }
    }

    // A host asked the pump to provide the BLE heartbeat on a combination needing the eager-connect
    // mitigation, while a Pod Keep Alive mode holds the pod connected in the background. The usual
    // StartDelay probe can't be used there, so wakes are driven by link drops instead
    // (see BluetoothManager.isEagerHeartbeatMode) — workable, but less regular.
    var bleHeartbeatDegradedForThisPod: Bool {
        guard usingInPlayPod == true, UIDevice.hasPossibleInPlayBLEIssues,
              state.podKeepAlive.keepsPodConnectedInBackground else { return false }
        if let blePodComms = podComms as? BlePodComms {
            return blePodComms.isBLEHeartbeatRequested
        }
        return false
    }

    // Using an InPlay BLE pod?
    var usingInPlayPod: Bool? {

        if let blePodComms = podComms as? BlePodComms, let deviceBLEName = blePodComms.manager?.peripheral.name {
            return deviceBLEName == BluetoothManager.inPlayPeripheralName
        }
        return nil // don't know -- maybe not paired yet
    }
}


// MARK: - PumpManager

extension OmniPumpManager: PumpManager {

    public static var onboardingMaximumBasalScheduleEntryCount: Int {
        return Pod.maximumBasalScheduleEntryCount
    }

    public static var onboardingSupportedMaximumBolusVolumes: [Double] {
        return onboardingSupportedBolusVolumes
    }

    public var supportedMaximumBolusVolumes: [Double] {
        return supportedBolusVolumes
    }

    public static var onboardingSupportedBolusVolumes: [Double] {
        // 0.05 units for rates between 0.05-30U
        // 0 is not a supported bolus volume
        return (1...600).map { Double($0) / Double(Pod.pulsesPerUnit) }
    }

    public var supportedBolusVolumes: [Double] {
        // 0.05 units for rates between 0.05-30U
        // 0 is not a supported bolus volume
        return (1...600).map { Double($0) / Double(Pod.pulsesPerUnit) }
    }

    public static var onboardingSupportedBasalRates: [Double] {
        // Non-Eros pods supports a zero basal rate while Eros pods do not.
        // Since this var is must be declared as static, we cannot return a
        // value that changes based on whether or not this is an Eros instance.
        // But since any onboarding basal setup performed before picking an
        // insulin pump, the pump independent onboarding must disallow zero
        // basal rates and thus this var is not too relevant anyways as it was
        // supposedly something that added to help handle Loop 2.x to 3.x migration.
        return (1...600).map { Double($0) / Double(Pod.pulsesPerUnit) }
    }

    public var supportedBasalRates: [Double] {
        // 0.05 units for rates up to 30 U/hr
        if self.state.podType.isEros {
            // Eros doesn't support a zero scheduled basal rate
            return (1...600).map { Double($0) / Double(Pod.pulsesPerUnit) }
        }
        // 0 U/hr is a supported scheduled basal rate for non-Eros pods
        return (0...600).map { Double($0) / Double(Pod.pulsesPerUnit) }
    }

    public func roundToSupportedBolusVolume(units: Double) -> Double {
        // We do support rounding a 0 U volume to 0
        return supportedBolusVolumes.last(where: { $0 <= units }) ?? 0
    }

    public func roundToSupportedBasalRate(unitsPerHour: Double) -> Double {
        // We do support rounding a 0 U/hr rate to 0
        return supportedBasalRates.last(where: { $0 <= unitsPerHour }) ?? 0
    }

    public func estimatedDuration(toBolus units: Double) -> TimeInterval {
        TimeInterval(units / Pod.bolusDeliveryRate)
    }

    public var maximumBasalScheduleEntryCount: Int {
        return Pod.maximumBasalScheduleEntryCount
    }

    public var minimumBasalScheduleEntryDuration: TimeInterval {
        return Pod.minimumBasalScheduleEntryDuration
    }

    public var pumpRecordsBasalProfileStartEvents: Bool {
        return false
    }

    public var pumpReservoirCapacity: Double {
        return Pod.reservoirCapacity
    }

    public var isOnboarded: Bool { state.isOnboarded }

    var insulinType: InsulinType? {
        get {
            return self.state.insulinType
        }
        set {
            if let insulinType = newValue {
                self.setState { (state) in
                    state.insulinType = insulinType
                }
                self.podComms.updateInsulinType(insulinType)
            }
        }
    }

    public var lastSync: Date? {
        return self.state.podState?.lastInsulinMeasurements?.validTime
    }

    public var status: PumpManagerStatus {
        // Acquire the lock just once
        let state = self.state

        return status(for: state)
    }

    public var rawState: PumpManager.RawStateValue {
        return state.rawValue
    }

    public var pumpManagerDelegate: PumpManagerDelegate? {
        get {
            return pumpDelegate.delegate
        }
        set {
            pumpDelegate.delegate = newValue
        }
    }


    // MARK: Methods

    func completeOnboard() {
        setState({ (state) in
            state.isOnboarded = true
        })
    }

    public func suspendDelivery(completion: @escaping (Error?) -> Void) {
        let suspendTime: TimeInterval = .minutes(0) // untimed suspend with reminder beeps
        suspendDelivery(withSuspendReminders: suspendTime, completion: completion)
    }

    // A nil suspendReminder is untimed with no reminders beeps, a suspendReminder of 0 is untimed using reminders beeps, otherwise it
    // specifies a suspend duration implemented using an appropriate combination of suspended reminder and suspend time expired beeps.
    func suspendDelivery(withSuspendReminders suspendReminder: TimeInterval? = nil, completion: @escaping (Error?) -> Void) {
        guard self.hasActivePod else {
            completion(OmniPumpManagerError.noPodPaired)
            return
        }

        self.runSession(withName: "Suspend") { (result) in

            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure(let error):
                completion(error)
                return
            }

            defer {
                self.setState({ (state) in
                    state.suspendEngageState = .stable
                })
            }
            self.setState({ (state) in
                state.suspendEngageState = .engaging
            })

            if let error = self.tryToValidateComms(session: session) {
                completion(error)
                return
            }

            self.handleSilencePodEnd(session: session)

            // Use a beepBlock for the confirmation beep to avoid getting 3 beeps using cancel command beeps!
            let beepBlock = self.beepMessageBlock(beepType: .beeeeeep)
            let result = session.suspendDelivery(suspendReminder: suspendReminder, silent: self.silencePod, beepBlock: beepBlock)
            switch result {
            case .certainFailure(let error):
                self.log.error("Failed to suspend: %{public}@", String(describing: error))
                completion(error)
            case .unacknowledged(let error):
                self.log.error("Failed to suspend: %{public}@", String(describing: error))
                completion(error)
            case .success:
                session.dosesForStorage() { (doses) -> Bool in
                    return self.store(doses: doses, in: session)
                }
                completion(nil)
            }
        }
    }

    public func resumeDelivery(completion: @escaping (Error?) -> Void) {
        guard self.hasActivePod else {
            completion(OmniPumpManagerError.noPodPaired)
            return
        }

        self.runSession(withName: "Resume") { (result) in

            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure(let error):
                completion(error)
                return
            }

            defer {
                self.setState({ (state) in
                    state.suspendEngageState = .stable
                })
            }

            self.setState({ (state) in
                state.suspendEngageState = .disengaging
            })

            if let error = self.tryToValidateComms(session: session) {
                completion(error)
                return 
            }

            self.handleSilencePodEnd(session: session)

            do {
                let scheduleOffset = self.state.timeZone.scheduleOffset(forDate: Date())
                let beep = self.silencePod ? false : self.beepPreference.shouldBeepForManualCommand
                let _ = try session.resumeBasal(schedule: self.state.basalSchedule, scheduleOffset: scheduleOffset, acknowledgementBeep: beep)
                self.clearSuspendReminder()
                session.dosesForStorage() { (doses) -> Bool in
                    return self.store(doses: doses, in: session)
                }
                completion(nil)
            } catch (let error) {
                completion(error)
            }
        }
    }

    fileprivate func clearSuspendReminder() {
        pumpDelegate.notify { delegate in
            await delegate?.retractAlert(identifier: Alert.Identifier(managerIdentifier: self.pluginIdentifier, alertIdentifier: PumpManagerAlert.suspendEnded(triggeringSlot: nil).alertIdentifier))
            await delegate?.retractAlert(identifier: Alert.Identifier(managerIdentifier: self.pluginIdentifier, alertIdentifier: PumpManagerAlert.suspendEnded(triggeringSlot: nil).repeatingAlertIdentifier))
        }
    }

    public func addStatusObserver(_ observer: PumpManagerStatusObserver, queue: DispatchQueue) {
        statusObservers.insert(observer, queue: queue)
    }

    public func removeStatusObserver(_ observer: PumpManagerStatusObserver) {
        statusObservers.removeElement(observer)
    }

    public func ensureCurrentPumpData(completion: ((Date?) -> Void)?) {
        // A mocked pod has no radio, so a status fetch would always fail: stamp a fresh measurement
        // and report now, as refreshDeliveredUnits does.
        if mocksPod, state.podState != nil {
            setState { state in
                var pod = state.podState
                let delivered = pod?.lastInsulinMeasurements?.delivered ?? pod?.setupUnitsDelivered ?? Pod.primeUnits
                pod?.lastInsulinMeasurements = PodInsulinMeasurements(
                    insulinDelivered: delivered, reservoirLevel: nil, validTime: Date())
                state.updatePodStateFromPodComms(pod)
            }
            completion?(Date())
            return
        }
        let shouldFetchStatus = setStateWithResult { (state) -> Bool? in
            guard state.hasActivePod else {
                return nil // No active pod
            }

            return state.isPumpDataStale
        }

        if state.podType.isEros || state.podKeepAlive == .rileyLink {
            checkRileyLinkBattery()
        }

        switch shouldFetchStatus {
        case .none:
            completion?(self.lastSync)
            return // No active pod
        case true?:
            log.default("Fetching status because pumpData is too old")
            getPodStatus(canOptimize: true) { _ in
                completion?(self.lastSync)
            }
        case false?:
            log.default("Skipping status update because pumpData is fresh")
            completion?(self.lastSync)
            silenceAcknowledgedAlerts()
            issueHeartbeatIfNeeded()
        }
    }

    private func checkRileyLinkBattery() {
        rileyLinkDeviceProvider.getDevices { devices in
            for device in devices {
                device.updateBatteryLevel()
            }
        }
    }


    // MARK: - Programming Delivery

    public func enactBolus(doseId: UUID, units: Double, activationType: BolusActivationType, completion: @escaping (PumpManagerError?) -> Void) {
        guard self.hasActivePod else {
            completion(.configuration(OmniPumpManagerError.noPodPaired))
            return
        }

        guard units <= state.maxBolusUnits else {
            completion(.configuration(OmniPumpManagerError.invalidSetting))
            return
        }

        // Round to nearest supported volume
        let enactUnits = roundToSupportedBolusVolume(units: units)

        self.runSession(withName: "Bolus") { (result) in
            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure(let error):
                completion(.communication(error))
                return
            }

            defer {
                self.setState({ (state) in
                    state.bolusEngageState = .stable
                })
            }
            self.setState({ (state) in
                state.bolusEngageState = .engaging
            })

            if let error = self.tryToValidateComms(session: session) {
                completion(.communication(error))
                return
            }

            self.handleSilencePodEnd(session: session)

            let acknowledgementBeep, completionBeep: Bool
            if self.silencePod {
                acknowledgementBeep = false
                completionBeep = false
            } else {
                acknowledgementBeep = self.beepPreference.shouldBeepForCommand(automatic: activationType.isAutomatic)
                completionBeep = self.beepPreference.shouldBeepForManualCommand && !activationType.isAutomatic
            }

            // Use a lastDeliveryStatusReceived?.suspended != true test here to not return a pod suspended failure if
            // there is not a valid last delivery status (which shouldn't even happen now with tryToValidateComms()).
            guard let podState = self.state.podState, !podState.isSuspended && podState.lastDeliveryStatusReceived?.suspended != true else {
                self.log.info("Not enacting bolus because podState or last status received indicates pod is suspended")
                completion(.deviceState(PodCommsError.podSuspended))
                return
            }

            // Use bits for the program reminder interval (not used by app)
            //   This trick enables determination, from just the hex messages
            //     of the log file, whether bolus was manually initiated by the
            //     user or automatically initiated by app.
            //   The max possible "reminder" value, 0x3F, would cause the pod to beep
            //      in 63 minutes if bolus had not completed by then.
            let bolusWasAutomaticIndicator: TimeInterval = activationType.isAutomatic ? TimeInterval(minutes: 0x3F) : 0

            let result = session.bolus(doseId: doseId, units: enactUnits, automatic: activationType.isAutomatic, acknowledgementBeep: acknowledgementBeep, completionBeep: completionBeep, programReminderInterval: bolusWasAutomaticIndicator)

            switch result {
            case .success:
                session.dosesForStorage() { (doses) -> Bool in
                    return self.store(doses: doses, in: session)
                }
                completion(nil)
            case .certainFailure(let error):
                self.log.error("enactBolus failed: %{public}@", String(describing: error))
                completion(.communication(error))
            case .unacknowledged:
                completion(.uncertainDelivery)
            }
        }
    }

    public func cancelBolus(completion: @escaping (PumpManagerResult<DoseEntry?>) -> Void) {
        guard self.hasActivePod else {
            completion(.failure(.deviceState(OmniPumpManagerError.noPodPaired)))
            return
        }

        guard state.podState?.setupProgress == .completed else {
            // A cancel delivery command before pod setup is complete will fault the pod
            completion(.failure(PumpManagerError.deviceState(PodCommsError.setupNotComplete)))
            return
        }

        self.runSession(withName: "Cancel Bolus") { (result) in

            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure(let error):
                completion(.failure(.communication(error)))
                return
            }

            do {
                defer {
                    self.setState({ (state) in
                        state.bolusEngageState = .stable
                    })
                }
                self.setState({ (state) in
                    state.bolusEngageState = .disengaging
                })

                if let bolus = self.state.podState?.unfinalizedBolus, !bolus.isFinished(), bolus.scheduledCertainty == .uncertain {
                    let status = try session.getStatus()

                    if !status.deliveryStatus.bolusing {
                        completion(.success(nil))
                        return
                    }
                }

                self.handleSilencePodEnd(session: session)

                // when cancelling a bolus use the built-in type 6 beeeeeep to match PDM if confirmation beeps are enabled
                let beepType: BeepType = self.beepPreference.shouldBeepForManualCommand && !self.silencePod ? .beeeeeep : .noBeepCancel
                let result = session.cancelDelivery(deliveryType: .bolus, beepType: beepType)
                switch result {
                case .certainFailure(let error):
                    throw error
                case .unacknowledged(let error):
                    throw error
                case .success(_, let canceledBolus):
                    session.dosesForStorage() { (doses) -> Bool in
                        return self.store(doses: doses, in: session)
                    }

                    let canceledDoseEntry: DoseEntry? = canceledBolus != nil ? DoseEntry(canceledBolus!) : nil
                    completion(.success(canceledDoseEntry))
                }
            } catch {
                completion(.failure(.communication(error as? LocalizedError)))
            }
        }
    }

    public func enactTempBasal(doseId: UUID, unitsPerHour: Double, for duration: TimeInterval, completion: @escaping (PumpManagerError?) -> Void) {
        runTemporaryBasalProgram(doseId: doseId, unitsPerHour: unitsPerHour, for: duration, automatic: true, completion: completion)
    }

    public func runTemporaryBasalProgram(doseId: UUID?, unitsPerHour: Double, for duration: TimeInterval, automatic: Bool, completion: @escaping (PumpManagerError?) -> Void) {
        if unitsPerHour > state.maxBasalRateUnitsPerHour {
            /// The app is trying to set a TBR above the configured max basal. This can happen if the
            /// app isn't properly sync'ing its max basal rate to the Pump Manager. Rather than returning
            /// an invalidSetting error that could stop looping, log and continue (loopandlearn #85
            /// workaround for mismatched basal limits).
            log.error("@@@ runTemporaryBasalProgram requested unitsPerHour %{public}@ exceeds configured maxBasal of %{public}@!",
                      String(describing: unitsPerHour), String(describing: state.maxBasalRateUnitsPerHour))
        }

        guard self.hasActivePod, let podState = self.state.podState else {
            completion(.configuration(OmniPumpManagerError.noPodPaired))
            return
        }

        guard podState.setupProgress == .completed else {
            // A cancel delivery command before pod setup is complete will fault the pod
            completion(.deviceState(PodCommsError.setupNotComplete))
            return
        }

        // Legal duration values are [virtual] zero (to cancel current temp basal) or between 30 min and 12 hours
        guard duration < .ulpOfOne || (duration >= .minutes(30) && duration <= .hours(12)) else {
            completion(.configuration(OmniPumpManagerError.invalidSetting))
            return
        }

        // A mocked pod has no radio; cancelling with no temp running changes nothing on it.
        if mocksPod, duration < .ulpOfOne, podState.unfinalizedTempBasal == nil {
            completion(nil)
            return
        }

        // Round to nearest supported rate
        let rate = roundToSupportedBasalRate(unitsPerHour: unitsPerHour)

        self.runSession(withName: "Enact Temp Basal") { (result) in
            self.log.info("Enact temp basal %.03fU/hr for %ds", rate, Int(duration))
            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure(let error):
                completion(.communication(error))
                return
            }

            if let error = self.tryToValidateComms(session: session) {
                completion(.communication(error))
                return
            }

            self.handleSilencePodEnd(session: session)

            let acknowledgementBeep, completionBeep: Bool
            if self.silencePod {
                acknowledgementBeep = false
                completionBeep = false
            } else {
                acknowledgementBeep = self.beepPreference.shouldBeepForCommand(automatic: automatic)
                completionBeep = self.beepPreference.shouldBeepForManualCommand && !automatic
            }

            // Use a lastDeliveryStatusReceived?.suspended != true test here to not return a pod suspended failure if
            // there is not a valid last delivery status (which shouldn't even happen now with tryToValidateComms()).
            guard let podState = self.state.podState, !podState.isSuspended && podState.lastDeliveryStatusReceived?.suspended != true else {
                self.log.info("Not enacting bolus because podState or last status received indicates pod is suspended")
                completion(.deviceState(PodCommsError.podSuspended))
                return
            }

            // A resume scheduled basal delivery request is denoted by a 0 duration that cancels any existing temp basal.
            let resumingScheduledBasal = duration < .ulpOfOne

            if podState.unfinalizedBolus?.isFinished() == false && !resumingScheduledBasal {
                // The PDM would not start a new TB with a bolus in progress becuase of the UI.
                // OmniKit and OmniBLE roughly maintained this model by just using the bolus timing
                // without a strict enforcement which would involve adding some getstatus calls
                // For now, attempt to remove this restriction wasn't never strictly needed.
                self.log.info("Enacting temp basal with podState indicating an unfinalizedBolus bolus")
            }

            // Do the safe cancel TB command when resuming scheduled basal delivery OR if unfinalizedTempBasal indicates a
            // running a temp basal OR if we don't have the last pod delivery status confirming that no temp basal is running.
            if resumingScheduledBasal || podState.unfinalizedTempBasal != nil ||
                podState.lastDeliveryStatusReceived == nil || podState.lastDeliveryStatusReceived!.tempBasalRunning
            {
                let status: StatusResponse

                // if resuming scheduled basal delivery & an acknowledgement beep is needed, use the cancel TB beep
                let beepType: BeepType = resumingScheduledBasal && acknowledgementBeep ? .beep : .noBeepCancel
                let result = session.cancelDelivery(deliveryType: .tempBasal, beepType: beepType)
                switch result {
                case .certainFailure(let error):
                    completion(.communication(error))
                    return
                case .unacknowledged(let error):
                    completion(.communication(error))
                    return
                case .success(let cancelTempStatus, _):
                    status = cancelTempStatus
                }

                guard !status.deliveryStatus.suspended else {
                    self.log.info("Canceling temp basal because status return indicates pod is suspended!")
                    completion(.communication(PodCommsError.podSuspended))
                    return
                }
            } else {
                self.log.info("Skipped Cancel TB command before enacting temp basal")
            }

            defer {
                self.setState({ (state) in
                    state.tempBasalEngageState = .stable
                })
            }

            if resumingScheduledBasal {
                self.setState({ (state) in
                    state.tempBasalEngageState = .disengaging
                })
                session.dosesForStorage() { (doses) -> Bool in
                    return self.store(doses: doses, in: session)
                }
                completion(nil)
            } else {
                self.setState({ (state) in
                    state.tempBasalEngageState = .engaging
                })

                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = self.state.timeZone
                let scheduledRate = self.state.basalSchedule.currentRate(using: calendar, at: self.dateGenerator())
                let isHighTemp = rate > scheduledRate

                let result = session.setTempBasal(doseId: doseId, rate: rate, duration: duration, isHighTemp: isHighTemp, automatic: automatic, acknowledgementBeep: acknowledgementBeep, completionBeep: completionBeep)
                switch result {
                case .success:
                    session.dosesForStorage() { (doses) -> Bool in
                        return self.store(doses: doses, in: session)
                    }
                    completion(nil)
                case .unacknowledged(let error):
                    self.log.error("Temp basal uncertain error: %@", String(describing: error))
                    completion(.communication(error))
                case .certainFailure(let error):
                    self.log.error("setTempBasal failed: %{public}@", String(describing: error))
                    completion(.communication(error))
                }
            }
        }
    }

    /// Returns a dose estimator for the current bolus, if one is in progress
    public func createBolusProgressReporter(reportingOn dispatchQueue: DispatchQueue) -> DoseProgressReporter? {
        if case .inProgress(let dose) = bolusState(for: self.state) {
            return PodDoseProgressEstimator(dose: dose, pumpManager: self, reportingQueue: dispatchQueue)
        }
        return nil
    }

    public func syncBasalRateSchedule(items scheduleItems: [RepeatingScheduleValue<Double>], completion: @escaping (Result<BasalRateSchedule, Error>) -> Void) {
        let newSchedule = BasalSchedule(repeatingScheduleValues: scheduleItems, podType: state.podType)
        setBasalSchedule(newSchedule) { (error) in
            if let error = error {
                completion(.failure(error))
            } else {
                completion(.success(BasalRateSchedule(dailyItems: scheduleItems, timeZone: self.state.timeZone)!))
            }
        }
    }

    public func syncDeliveryLimits(limits deliveryLimits: DeliveryLimits, completion: @escaping (Result<DeliveryLimits, Error>) -> Void) {
        setState { state in
            if let maxBasalRate = deliveryLimits.maximumBasalRate?.doubleValue(for: .internationalUnitsPerHour),
               let maxBolus = deliveryLimits.maximumBolus?.doubleValue(for: .internationalUnit)
            {
                log.debug("@@@ syncDeliveryLimits setting maxBasalRate to %{public}@ and maxBolus to %{public}@",
                          String(describing: maxBasalRate), String(describing: maxBolus))
                state.maxBasalRateUnitsPerHour = maxBasalRate
                state.maxBolusUnits = maxBolus
                completion(.success(deliveryLimits))
            } else {
                log.error("@@@ syncDeliveryLimits failed with deliveryLimits of %{public}@", String(describing: deliveryLimits))
                completion(.failure(OmniPumpManagerError.invalidSetting))
            }
        }
    }


    // MARK: - Alerts

    var isClockOffset: Bool {
        let now = dateGenerator()
        return TimeZone.current.secondsFromGMT(for: now) != state.timeZone.secondsFromGMT(for: now)
    }

    func checkForTimeOffsetChange() {
        let isAlertActive = state.activeAlerts.contains(.timeOffsetChangeDetected)

        if !isAlertActive && isClockOffset && !state.acknowledgedTimeOffsetAlert {
            issueAlert(alert: .timeOffsetChangeDetected)
        } else if isAlertActive && !isClockOffset {
            retractAlert(alert: .timeOffsetChangeDetected)
        }
    }

    func updateExpirationReminder(_ intervalBeforeExpiration: TimeInterval?, completion: @escaping (OmniPumpManagerError?) -> Void) {

        // Must have a paired, non-faulted pod with an expiresAt to configure expiration reminder
        guard hasPairedNonFaultedPod, let expiresAt = state.podState?.expiresAt else {
            completion(OmniPumpManagerError.noPodPaired)
            return
        }

        self.runSession(withName: "Update Expiration Reminder") { (result) in

            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure(let error):
                completion(.communication(error))
                return
            }

            self.handleSilencePodEnd(session: session)

            let podTime = self.podTime
            var expirationReminderPodTime: TimeInterval = 0 // default to expiration reminder alert inactive

            // If the interval before expiration is not a positive value (e.g., it's in the past),
            // then the pod alert will get the default alert time of 0 making this alert inactive.
            if let intervalBeforeExpiration = intervalBeforeExpiration, intervalBeforeExpiration > 0 {
                let timeUntilReminder = expiresAt.addingTimeInterval(-intervalBeforeExpiration).timeIntervalSince(self.dateGenerator())
                // Only bother to set an expiration reminder pod alert if it is still at least a couple of minutes in the future
                if timeUntilReminder > .minutes(2) {
                    expirationReminderPodTime = podTime + timeUntilReminder
                    self.log.debug("Update Expiration timeUntilReminder=%@, podTime=%@, expirationReminderPodTime=%@", timeUntilReminder.timeIntervalStr, podTime.timeIntervalStr, expirationReminderPodTime.timeIntervalStr)
                }
            }

            let expirationReminder = PodAlert.expirationReminder(offset: podTime, absAlertTime: expirationReminderPodTime, silent: self.silencePod)
            do {
                let beepBlock = self.beepMessageBlock(beepType: .beep)
                try session.configureAlerts([expirationReminder], beepBlock: beepBlock)
                self.setState({ (state) in
                    state.scheduledExpirationReminderOffset = intervalBeforeExpiration
                })
                completion(nil)
            } catch {
                completion(.communication(error))
                return
            }
        }
    }

    var allowedExpirationReminderDates: [Date]? {

        guard let expiration = state.podState?.expiresAt else {
            return nil
        }

        let allDates = Array(stride(
            from: -Pod.expirationReminderAlertMaxHoursBeforeExpiration,
            through: -Pod.expirationReminderAlertMinHoursBeforeExpiration,
            by: 1)).map
        { (i: Int) -> Date in
            expiration.addingTimeInterval(.hours(Double(i)))
        }
        let now = dateGenerator()
        // Have a couple minutes of slop to avoid confusion trying to set an expiration reminder too close to now
        return allDates.filter { $0.timeIntervalSince(now) > .minutes(2) }
    }

    var scheduledExpirationReminder: Date? {
        guard let expiration = state.podState?.expiresAt, let offset = state.scheduledExpirationReminderOffset, offset > 0 else {
            return nil
        }

        // It is possible the scheduledExpirationReminderOffset does not fall on the hour, but instead be a few seconds off
        // since the allowedExpirationReminderDates are by the hour, force the offset to be on the hour
        return expiration.addingTimeInterval(-.hours(round(offset.hours)))
    }

    // Updates the low reservoir reminder value for the current pod
    func updateLowReservoirReminder(_ value: Int, completion: @escaping (OmniPumpManagerError?) -> Void) {

        // Must have a paired, non-faulted pod to configure alerts
        guard hasPairedNonFaultedPod else {
            completion(OmniPumpManagerError.noPodPaired)
            return
        }

        let supportedValue = min(max(0, Double(value)), Pod.maximumReservoirReading)
        guard let currentReservoirLevel = self.reservoirLevel?.rawValue, currentReservoirLevel > supportedValue else {
            // Since the new low reservoir alert level is not below the current reservoir value,
            // just return an error as setting this alert will cause an immediate low reservoir alert.
            completion(OmniPumpManagerError.invalidSetting)
            return
        }

        self.runSession(withName: "Program Low Reservoir Reminder") { (result) in

            let session: PodCommsSession
            switch result {
            case .success(let s):
                session = s
            case .failure(let error):
                completion(.communication(error))
                return
            }

            self.handleSilencePodEnd(session: session)

            let lowReservoirReminder = PodAlert.lowReservoir(units: supportedValue, silent: self.silencePod)
            do {
                let beepBlock = self.beepMessageBlock(beepType: .beep)
                try session.configureAlerts([lowReservoirReminder], beepBlock: beepBlock)
                self.lowReservoirReminderValue = supportedValue
                self.log.default("Set Low Reservoir Reminder for current pod to %d U", value)
                completion(nil)
            } catch {
                completion(.communication(error))
                return
            }
        }
    }

    // Updates the default low reservior reminder value for future pods
    func updateLowReservoirDefaultReminder(_ value: Int, completion: @escaping (OmniPumpManagerError?) -> Void) {
        let supportedValue = min(max(0, Double(value)), Pod.maximumReservoirReading)
        self.log.default("Set Default Low Reservoir Reminder to %d U", value)
        self.defaultLowReservoirReminderValue = supportedValue
        completion(nil)
    }

    func issueAlert(alert: PumpManagerAlert) {
        let identifier = Alert.Identifier(managerIdentifier: self.pluginIdentifier, alertIdentifier: alert.alertIdentifier)
        let loopAlert = Alert(identifier: identifier, foregroundContent: alert.foregroundContent, backgroundContent: alert.backgroundContent, trigger: .immediate)
        pumpDelegate.notify { delegate in
            await delegate?.issueAlert(loopAlert)
        }

        if let repeatInterval = alert.repeatInterval {
            // Schedule an additional repeating 15 minute reminder for suspend period ended.
            let repeatingIdentifier = Alert.Identifier(managerIdentifier: self.pluginIdentifier, alertIdentifier: alert.repeatingAlertIdentifier)
            let loopAlert = Alert(identifier: repeatingIdentifier, foregroundContent: alert.foregroundContent, backgroundContent: alert.backgroundContent, trigger: .repeating(repeatInterval: repeatInterval))
            pumpDelegate.notify { delegate in
                await delegate?.issueAlert(loopAlert)
            }
        }

        self.setState { (state) in
            state.activeAlerts.insert(alert)
        }
    }

    func retractAlert(alert: PumpManagerAlert) {
        let identifier = Alert.Identifier(managerIdentifier: self.pluginIdentifier, alertIdentifier: alert.alertIdentifier)
        pumpDelegate.notify { delegate in
            await delegate?.retractAlert(identifier: identifier)
        }
        if alert.isRepeating {
            let repeatingIdentifier = Alert.Identifier(managerIdentifier: self.pluginIdentifier, alertIdentifier: alert.repeatingAlertIdentifier)
            pumpDelegate.notify { delegate in
                await delegate?.retractAlert(identifier: repeatingIdentifier)
            }
        }
        self.setState { (state) in
            state.activeAlerts.remove(alert)
        }
    }

    private func alertsChanged(oldAlerts: AlertSet, newAlerts: AlertSet) {
        guard let podState = state.podState else {
            preconditionFailure("trying to manage alerts without podState")
        }

        let (added, removed) = oldAlerts.compare(to: newAlerts)
        for slot in added {
            if let podAlert = podState.configuredAlerts[slot] {
                log.default("Alert slot triggered: %{public}@", String(describing: slot))
                if let pumpManagerAlert = getPumpManagerAlert(for: podAlert, slot: slot) {
                    issueAlert(alert: pumpManagerAlert)
                } else {
                    log.default("Ignoring alert: %{public}@", String(describing: podAlert))
                }
            } else {
                log.error("Unconfigured alert slot triggered: %{public}@", String(describing: slot))
                let pumpManagerAlert = PumpManagerAlert.unexpectedAlert(triggeringSlot: slot)
                issueAlert(alert: pumpManagerAlert)
            }
        }
        for alert in removed {
            log.default("Alert slot cleared: %{public}@", String(describing: alert))
        }
        // Re-wake quieting: once all pod alerts have cleared, let the connectionless alarm scan resume.
        if newAlerts.isEmpty {
            (podComms as? BlePodComms)?.resumeAlarmScanAfterAlertsCleared()
        }
    }

    private func getPumpManagerAlert(for podAlert: PodAlert, slot: AlertSlot) -> PumpManagerAlert? {

        switch podAlert {
        case .shutdownImminent:
            return PumpManagerAlert.podExpireImminent(triggeringSlot: slot)
        case .expirationReminder:
            guard let podState = state.podState, let expiresAt = podState.expiresAt else {
                preconditionFailure("trying to lookup expiresAt")
            }
            let timeToExpiry = TimeInterval(hours: expiresAt.timeIntervalSince(dateGenerator()).hours.rounded())
            return PumpManagerAlert.userPodExpiration(triggeringSlot: slot, scheduledExpirationReminderOffset: timeToExpiry)
        case .lowReservoir(let units, _):
            return PumpManagerAlert.lowReservoir(triggeringSlot: slot, lowReservoirReminderValue: units)
        case .suspendTimeExpired:
            return PumpManagerAlert.suspendEnded(triggeringSlot: slot)
        case .expired:
            return PumpManagerAlert.podExpiring(triggeringSlot: slot)
        default:
            // No PumpManagerAlerts are used for any other pod alerts (including suspendInProgress).
            return nil
        }
    }

    private func acknowledgeAlertSlots(_ slots: AlertSet, for alert: PumpManagerAlert) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) -> Void in
            self.runSession(withName: "Acknowledge Alert") { (result) in
                switch result {
                case .success(let session):
                    self.handleSilencePodEnd(session: session)

                    // A retry from silenceAcknowledgedAlerts may have cleared it already
                    guard self.state.alertsWithPendingAcknowledgment.contains(alert) else {
                        continuation.resume()
                        return
                    }
                    do {
                        let beepBlock = self.beepMessageBlock(beepType: .beep)
                        let _ = try session.acknowledgeAlerts(alerts: slots, beepBlock: beepBlock)
                        self.setState { state in
                            state.alertsWithPendingAcknowledgment.remove(alert)
                        }
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Once the pod has expired, its earlier expiration reminder no longer means anything, but the pod keeps
    /// beeping for it until that slot is acknowledged too. True when acknowledging `alert` should clear it.
    private func expiryAlertSupersedesReminder(_ alert: PumpManagerAlert) -> Bool {
        switch alert {
        case .podExpiring, .podExpireImminent:
            return state.podState?.activeAlertSlots.contains(.slot3ExpirationReminder) == true
        default:
            return false
        }
    }

    private func retractExpirationReminder() {
        for alert in state.activeAlerts.union(state.alertsWithPendingAcknowledgment) {
            if case .userPodExpiration = alert {
                retractAlert(alert: alert)
                setState { state in
                    state.alertsWithPendingAcknowledgment.remove(alert)
                }
            }
        }
    }

    private func silenceAcknowledgedAlerts() {
        // Only attempt to clear one per cycle (more than one should be rare)
        if let alert = state.alertsWithPendingAcknowledgment.first {
            if let slot = alert.triggeringSlot {
                self.runSession(withName: "Silence already acknowledged alert") { (result) in
                    switch result {
                    case .success(let session):
                        // Another queued session may have cleared it already
                        guard self.state.alertsWithPendingAcknowledgment.contains(alert) else {
                            return
                        }
                        do {
                            let _ = try session.acknowledgeAlerts(alerts: AlertSet(slots: [slot]))
                        } catch {
                            return
                        }
                        self.setState { state in
                            state.activeAlerts.remove(alert)
                            state.alertsWithPendingAcknowledgment.remove(alert)
                        }
                    case .failure:
                        return
                    }
                }
            }
        }
    }

    private func notifyPodFault(fault: DetailedStatus) {
        // Record the fault as a pump event so it is persisted to the pump event store and
        // uploaded to remote services (e.g. Nightscout, as a note). This fires once per
        // fault, on the no-fault→fault transition in podComms(_:didChange:).
        pumpDelegate.notify { delegate in
            let date = Date()
            let event = NewPumpEvent(date: date,
                                     dose: nil,
                                     raw: "Pod Fault \(fault.faultEventCode.rawValue) \(date)".data(using: .utf8)!,
                                     title: fault.faultEventCode.description,
                                     type: .alarm)
            try? await delegate?.pumpManager(self, hasNewPumpEvents: [event], lastReconciliation: self.lastSync, replacePendingEvents: false)

            // The alert now, and a repeating reminder that keeps its Deactivate Pod action in reach
            // until the pod is forgotten, as the suspend-ended alert repeats.
            await delegate?.issueAlert(Self.podFaultAlert(managerIdentifier: self.pluginIdentifier, fault: fault, repeating: false))
            await delegate?.issueAlert(Self.podFaultAlert(managerIdentifier: self.pluginIdentifier, fault: fault, repeating: true))
        }
    }

    // MARK: - Pod fault alert

    /// The fault alert's action that deactivates the pod, as the pod settings' Deactivate Pod does.
    static let deactivatePodAlertAction = "deactivatePod"

    /// How often the fault alert's reminder repeats until the faulted pod is forgotten.
    static let podFaultAlertRepeatInterval: TimeInterval = .minutes(15)

    static let podDeactivationFailedAlertIdentifier = "podDeactivationFailed"

    /// The pod's fault alarm, with the action that ends it. Filed under the manager's own identifier,
    /// so the host passes the looper's choice to `handleAlertAction`. The repeating reminder is the
    /// same alert under its own identifier.
    static func podFaultAlert(managerIdentifier: String, fault: DetailedStatus, repeating: Bool) -> Alert {
        let content = Alert.Content(title: fault.faultEventCode.notificationTitle,
                                    body: fault.faultEventCode.notificationBody,
                                    actions: [
                                        Alert.UserAlertAction(label: LocalizedString("OK", comment: "Alert acknowledgment OK button"),
                                                              identifier: "acknowledge"),
                                        Alert.UserAlertAction(label: LocalizedString("Deactivate Pod", comment: "Pod fault alert action that deactivates the pod"),
                                                              identifier: deactivatePodAlertAction, style: .destructive),
                                    ])
        let alertIdentifier = fault.faultEventCode.description + (repeating ? "-repeating" : "")
        return Alert(identifier: Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: alertIdentifier),
                     foregroundContent: content, backgroundContent: content,
                     trigger: repeating ? .repeating(repeatInterval: podFaultAlertRepeatInterval) : .immediate)
    }

    /// Every alert a faulted pod can have showing or scheduled: retracted when the pod is forgotten.
    static func podFaultAlertIdentifiers(managerIdentifier: String, fault: DetailedStatus) -> [Alert.Identifier] {
        [podFaultAlert(managerIdentifier: managerIdentifier, fault: fault, repeating: false).identifier,
         podFaultAlert(managerIdentifier: managerIdentifier, fault: fault, repeating: true).identifier,
         Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: podDeactivationFailedAlertIdentifier)]
    }

    /// Told when the fault alert's Deactivate Pod failed, with the action to try it again.
    static func podDeactivationFailedAlert(managerIdentifier: String, error: Error) -> Alert {
        let content = Alert.Content(title: LocalizedString("Pod Not Deactivated", comment: "Alert title when deactivating the pod from its fault alert failed"),
                                    body: error.localizedDescription,
                                    actions: [
                                        Alert.UserAlertAction(label: LocalizedString("OK", comment: "Alert acknowledgment OK button"),
                                                              identifier: "acknowledge"),
                                        Alert.UserAlertAction(label: LocalizedString("Try Again", comment: "Alert action that tries again to deactivate the faulted pod"),
                                                              identifier: deactivatePodAlertAction, style: .destructive),
                                    ])
        return Alert(identifier: Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: podDeactivationFailedAlertIdentifier),
                     foregroundContent: content, backgroundContent: content, trigger: .immediate)
    }

    /// The pod settings' Deactivate Pod: deactivate, then forget the pod, booking its end here.
    /// The fault alert, its reminder and the watch's button can each ask while another's request
    /// is still running, and `deactivatePod` does not handle concurrent calls: a request made
    /// meanwhile waits for the one under way and ends as it does.
    func deactivateAndForgetPod() async throws {
        try await podDeactivation.start { [weak self] in
            try await self?.deactivateThenForgetPod()
        }.value
    }

    private func deactivateThenForgetPod() async throws {
        let error: OmniPumpManagerError? = await withCheckedContinuation { done in
            DispatchQueue.main.async { self.deactivatePod { done.resume(returning: $0) } }
        }
        if let error { throw error }
        // The deactivation reports from inside its session, and the status read queued at its connection
        // runs next. Forgetting the pod now would cut that read off and hold the main thread on the pod's
        // state until the read gave up, while the read waited on the main thread to store doses. The pod
        // settings leave a tap between the two steps; here the queued sessions end first.
        await withCheckedContinuation { done in
            self.podComms.afterQueuedSessions { done.resume() }
        }
        await withCheckedContinuation { done in
            DispatchQueue.main.async { self.forgetPod { done.resume() } }
        }
    }


    // MARK: - Reporting Doses

    // This cannot be called from within the lockedState lock!
    func store(doses: [UnfinalizedDose], in session: PodCommsSession) -> Bool {
        session.assertOnSessionQueue()

        // We block the session until the data's confirmed stored by the delegate.
        let semaphore = DispatchSemaphore(value: 0)
        var success = false

        store(doses: doses) { (error) in
            success = (error == nil)
            semaphore.signal()
        }

        // Bounded wait to guarantee liveness. The delegate stores the doses where it chooses (Loop: the main
        // actor), while this runs on the pod command queue HOLDING podStateLock (BlePodComms.bleRunSession).
        // If the main thread is itself blocked acquiring podStateLock — e.g. a concurrent forgetPod /
        // handleDiscardedPodDosing during pod deactivation — an untimed wait() deadlocks the command queue
        // forever (observed: deactivating a faulted pod hung ~10 min until force-kill). On timeout, bail and
        // return false so dosesForStorage RETAINS the doses for a later flush (re-storing is idempotent —
        // DoseStore dedupes by syncIdentifier). Returning unwinds the session and releases podStateLock,
        // breaking the deadlock. Legitimate stores complete in well under a second.
        if semaphore.wait(timeout: .now() + .seconds(10)) == .timedOut {
            self.log.error("store(doses:) timed out waiting for delegate confirmation — retaining %d dose(s) for retry (avoids podStateLock deadlock)", doses.count)
            return false
        }

        if success {
            setState { (state) in
                state.lastPumpDataReportDate = Date()
            }
        }
        return success
    }

    func store(doses: [UnfinalizedDose], completion: @escaping (_ error: Error?) -> Void) {
        let lastSync = self.lastSync

        pumpDelegate.notify { (delegate) in
            guard let delegate = delegate else {
                preconditionFailure("pumpManagerDelegate cannot be nil")
            }

            do {
                try await delegate.pumpManager(self, hasNewPumpEvents: doses.map { NewPumpEvent($0) }, lastReconciliation: lastSync, replacePendingEvents: true)
                self.log.info("DU: Stored pod events: %@", String(describing: doses))
                completion(nil)
            } catch {
                self.log.error("Error storing pod events: %@", String(describing: error))
                completion(error)
            }
        }
    }
}

extension OmniPumpManager: MessageLogger {
    func didSend(_ message: Data) {
        self.logDeviceCommunication(message.hexadecimalString, type: .send)
    }

    func didReceive(_ message: Data) {
        self.logDeviceCommunication(message.hexadecimalString, type: .receive)
    }

    func didError(_ message: String) {
        self.logDeviceCommunication(message, type: .error)
    }
}

extension OmniPumpManager: PodCommsDelegate {

    // Not used for Eros pods
    func podCommsDidEstablishSession(_ podComms: PodComms) {

        // ExclusiveDeviceControl readiness, before the setup guard: a taken pod is already set up.
        pumpDelegate.notify { (delegate) in
            await delegate?.deviceManagerControlDidBecomeReady(self)
        }

        guard podComms.podState?.isSetupComplete == true else {
            self.log.debug("### Skipping post-connect processing with incomplete setup")
            return
        }

        self.runSession(withName: "Post-connect status fetch") { result in
            switch result {
            case .success(let session):
                let _ = self.handlePodUpdatesAsNeeded(session: session, canOptimize: true)
            case .failure:
                // Errors can be ignored here.
                break
            }
        }
    }

    func podComms(_ podComms: PodComms, didChange podState: PodState?) {
        if let podState = podState {
            let (newFault, oldAlerts, newAlerts) = setStateWithResult { (state) -> (DetailedStatus?,AlertSet,AlertSet) in
                if (state.suspendEngageState == .engaging && podState.isSuspended) ||
                   (state.suspendEngageState == .disengaging && !podState.isSuspended)
                {
                    state.suspendEngageState = .stable
                }

                let newFault: DetailedStatus?

                // Check for new fault state
                if state.podState?.fault == nil, let fault = podState.fault {
                    newFault = fault
                } else {
                    newFault = nil
                }

                let oldAlerts: AlertSet = state.podState?.activeAlertSlots ?? AlertSet.none
                let newAlerts: AlertSet = podState.activeAlertSlots

                state.updatePodStateFromPodComms(podState)

                return (newFault, oldAlerts, newAlerts)
            }

            if let newFault = newFault {
                notifyPodFault(fault: newFault)
            }

            if oldAlerts != newAlerts {
                self.alertsChanged(oldAlerts: oldAlerts, newAlerts: newAlerts)
            }
        } else {
            // Resetting podState
            setState { state in
                state.updatePodStateFromPodComms(podState)
            }
        }
    }
}

extension OmniPumpManager: AlertSoundVendor {
    public func getSoundBaseURL() -> URL? {
        return nil
    }

    public func getSounds() -> [Alert.Sound] {
        return []
    }
}


/// Work that must not overlap itself: a request made while a run is under way gets that run, not
/// a second one.
final class SharedRun {
    private let lock = NSLock()
    private var underWay: Task<Void, Error>?

    /// The run under way, or a new run of `work` when there is none.
    func start(_ work: @escaping () async throws -> Void) -> Task<Void, Error> {
        lock.lock()
        defer { lock.unlock() }
        if let underWay { return underWay }
        let run = Task { [weak self] in
            defer { self?.ended() }
            try await work()
        }
        underWay = run
        return run
    }

    private func ended() {
        lock.lock()
        underWay = nil
        lock.unlock()
    }
}

// MARK: - AlertResponder implementation

extension OmniPumpManager {
    /// The fault alert's Deactivate Pod. Only a faulted pod: an alert left over from an earlier pod
    /// ends nothing on a working one. A failure is told in an alert of its own, since the host gets
    /// no error; that alert offers the same action again.
    public func handleAlertAction(actionIdentifier: String, from alert: Alert) async throws {
        guard actionIdentifier == Self.deactivatePodAlertAction, state.podState?.fault != nil else { return }
        do {
            try await deactivateAndForgetPod()
        } catch {
            log.error("Deactivating the pod from its fault alert failed: %{public}@", String(describing: error))
            let failed = Self.podDeactivationFailedAlert(managerIdentifier: pluginIdentifier, error: error)
            pumpDelegate.notify { delegate in
                await delegate?.issueAlert(failed)
            }
        }
    }

    public func acknowledgeAlert(alertIdentifier: Alert.AlertIdentifier) async throws {
        guard self.hasActivePod else {
            return
        }

        var found = false
        for alert in state.activeAlerts {
            if alert.alertIdentifier == alertIdentifier || alert.repeatingAlertIdentifier == alertIdentifier {
                found = true
                // If this alert was triggered by the pod find the slot to clear it.
                if let slot = alert.triggeringSlot {
                    // Special case handling for the suspend time expired alert
                    if (self.state.podState?.isSuspended == true || self.state.podState?.lastDeliveryStatusReceived?.suspended == true) &&
                        slot == .slot6SuspendTimeExpired
                    {
                        // Don't clear this pod alert here with the pod still suspended so that the suspend time expired
                        // pod alert beeping will continue until the pod is resumed which will then deactivate this alert.
                        log.default("Skipping acknowledgement of suspend time expired alert with a suspended pod")
                        return
                    }

                    let clearsExpirationReminder = self.expiryAlertSupersedesReminder(alert)
                    let slots = AlertSet(slots: clearsExpirationReminder ? [slot, .slot3ExpirationReminder] : [slot])

                    // Loop records the acknowledgement as soon as it is tapped. Persist it here too, before
                    // the session runs, so that if the app dies while waiting on the pod the next status
                    // update still clears the pod alert (see silenceAcknowledgedAlerts).
                    self.setState { state in
                        state.alertsWithPendingAcknowledgment.insert(alert)
                    }

                    do {
                        try await self.acknowledgeAlertSlots(slots, for: alert)
                    } catch {
                        // A link that drops mid-command fails the first attempt, and a fresh session usually
                        // succeeds. Retry once before reporting a failure the user can't act on.
                        log.default("Acknowledging %{public}@ failed, retrying once: %{public}@", String(describing: slots), String(describing: error))
                        try await self.acknowledgeAlertSlots(slots, for: alert)
                    }
                    self.setState { state in
                        state.activeAlerts.remove(alert)
                    }
                    if clearsExpirationReminder {
                        self.retractExpirationReminder()
                    }
                } else {
                    // Non-pod alert
                    self.setState { state in
                        state.activeAlerts.remove(alert)
                        if alert == .timeOffsetChangeDetected {
                            state.acknowledgedTimeOffsetAlert = true
                        }
                    }
                }
            }
        }

        if !found {
            log.error("@@@ acknowledge alert %{public}@ not found!", alertIdentifier)
        }
    }
}

extension OmniPumpManager {
    /// A pod that completed setup or faulted. A pod abandoned during setup isn't kept as the previous pod or reported.
    static func isNotable(_ pod: PodState) -> Bool {
        return pod.isSetupComplete || pod.isFaulted
    }

    /// The previous pod after `podState` is retired. It's unchanged when switching pod types (no pod) or when the pod was abandoned during setup.
    static func previousPod(retiring podState: PodState?, current previous: PodState?) -> PodState? {
        guard var retired = podState, isNotable(retired) else {
            return previous
        }
        // Not already set by fault handling or deactivation (always the case for a simulator)
        if retired.deliveryStoppedAt == nil {
            retired.deliveryStoppedAt = Date()
        }
        return retired
    }

    /// A Pod Change is reported when a pod completes setup, or faults before completing it
    static func isPodChange(from old: PodState?, to new: PodState?) -> Bool {
        guard let new else {
            return false
        }
        if new.isSetupComplete {
            return old?.setupProgress != new.setupProgress
        }
        return new.isFaulted && old?.isFaulted != true
    }

    static func componentReplacement(newPod: PodState, previousPod: PodState?) -> ComponentReplacement {
        let previous = previousPod.flatMap { isNotable($0) ? previousComponent(for: $0) : nil }
        // A pod that didn't complete setup may not have primed, and never inserted its cannula
        var primes: [ComponentReplacement.Prime] = []
        if newPod.isSetupComplete {
            let cannulaUnits = Pod.cannulaInsertionUnits + Pod.cannulaInsertionUnitsExtra
            var primeUnits = Pod.primeUnits
            if let setupUnitsDelivered = newPod.setupUnitsDelivered, setupUnitsDelivered >= cannulaUnits {
                primeUnits = setupUnitsDelivered - cannulaUnits
            }
            primes = [
                .init(target: .tubing, volume: primeUnits),
                .init(target: .cannula, volume: cannulaUnits)
            ]
        }
        return ComponentReplacement(
            previous: previous,
            primes: primes,
            expirationDate: newPod.expiresAt ?? newPod.activatedAt.map { $0 + Pod.nominalPodLife },
            componentIdentifier: "\(newPod.lotNo)-\(newPod.lotSeq)"
        )
    }

    static func previousComponent(for previousPod: PodState) -> ComponentReplacement.PreviousComponent {
        let reason: ComponentReplacement.Reason
        if let fault = previousPod.fault?.faultEventCode {
            if fault.faultType == .exceededMaximumPodLife80Hrs {
                reason = .expired
            } else {
                let code = String(format: "0x%02X", fault.rawValue)
                reason = fault.isOcclusion ? .occlusion(code: code) : .fault(code: code)
            }
        } else if previousPod.isFaulted {
            reason = .fault(code: nil)
        } else if let stopped = previousPod.deliveryStoppedAt, let expiresAt = previousPod.expiresAt {
            reason = stopped >= expiresAt ? .expired : .userInitiated
        } else {
            reason = .unknown
        }
        var remainingUnits = previousPod.lastInsulinMeasurements?.reservoirLevel
        if remainingUnits == Pod.reservoirLevelAboveThresholdMagicNumber {
            remainingUnits = nil
        }
        return .init(stopDate: previousPod.deliveryStoppedAt, remainingUnits: remainingUnits, reason: reason)
    }
}

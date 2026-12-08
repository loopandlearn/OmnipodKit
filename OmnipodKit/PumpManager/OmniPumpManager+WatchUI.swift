//
//  OmniPumpManager+WatchUI.swift
//  OmnipodKit
//
//  The pod's view on the watch (LoopKit's PumpManagerWatchUI), limited to one job: Deactivate Pod for
//  a faulted pod, which alarms until it is deactivated, as in the pod settings on the phone.
//

#if os(watchOS)
import SwiftUI
import LoopKit
import os.log

extension OmniPumpManager: PumpManagerWatchUI {
    @MainActor public func watchControlsView() -> AnyView {
        AnyView(PodWatchControlsView(model: PodWatchControlsModel(pumpManager: self)))
    }
}

/// The pod as the watch's controls show it, kept current by the manager's pod state updates.
@MainActor
final class PodWatchControlsModel: ObservableObject, PodStateObserver {
    enum Step: Equatable {
        case ready
        case deactivating
        case failed(String)
    }

    @Published private(set) var faultTitle: String?
    @Published private(set) var step: Step = .ready

    private weak var pumpManager: OmniPumpManager?

    init(pumpManager: OmniPumpManager) {
        self.pumpManager = pumpManager
        read(pumpManager.state.podState)
        pumpManager.addPodStateObserver(self, queue: .main)
    }

    nonisolated func podStateDidUpdate(_ state: PodState?) {
        Task { @MainActor in self.read(state) }
    }

    nonisolated func podConnectionStateDidChange(isConnected: Bool) {}

    private func read(_ pod: PodState?) {
        faultTitle = pod?.localizedFaultDescription
    }

    /// The pod settings' Deactivate Pod: deactivate, then forget the pod. A failure stays on show
    /// with the button, to try again.
    func deactivate() {
        guard step != .deactivating, let pumpManager else { return }
        step = .deactivating
        pumpManager.log.default("Deactivate Pod chosen on the watch's pod controls")
        Task {
            do {
                try await pumpManager.deactivateAndForgetPod()
                step = .ready
            } catch {
                step = .failed(error.localizedDescription)
            }
        }
    }
}

struct PodWatchControlsView: View {
    @ObservedObject var model: PodWatchControlsModel

    var body: some View {
        VStack(spacing: 3) {
            if model.faultTitle != nil {
                if model.step == .deactivating {
                    HStack(spacing: 6) {
                        ProgressView().frame(width: 18, height: 18)
                        Text(LocalizedString("Deactivating…", comment: "Watch: shown while a faulted pod is being deactivated"))
                            .font(.footnote)
                    }
                    .frame(height: 34)
                } else {
                    Button(role: .destructive) { model.deactivate() } label: {
                        Text(LocalizedString("Deactivate Pod", comment: "Watch button that deactivates a faulted pod"))
                            .font(.system(size: 15, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    if case .failed(let message) = model.step {
                        Text(message)
                            .font(.system(size: 11))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                    }
                }
            } else {
                Text(LocalizedString("Pod working", comment: "Watch: the pod's controls when the pod needs nothing"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }
}
#endif

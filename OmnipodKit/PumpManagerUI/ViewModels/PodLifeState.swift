//
//  PodLifeState.swift
//  OmnipodKit
//
//  Based on OmniBLE/PumpManagerUI/ViewModels/PodLifeState.swift
//  Created by Pete Schwamb on 3/9/20.
//  Copyright © 2021 LoopKit Authors. All rights reserved.
//

import Foundation
import SwiftUI
import LoopKitUI


enum PodLifeState {
    case podActivating(screen: OmniUIScreen)
    // Time remaining
    case timeRemaining(timeUntilExpiration: TimeInterval, timeUntilExpirationReminder: TimeInterval)
    // Time since expiry
    case expired
    case podDeactivating
    case noPod
    
    var progress: Double {
        switch self {
        case .timeRemaining(let timeRemaining, _):
            return max(0, min(1, (1 - (timeRemaining / Pod.nominalPodLife))))
        case .expired:
            return 1
        case .podDeactivating:
            return 1
        case .noPod, .podActivating:
            return 0
        }
    }
    
    // Components of the time until expiration shown on the pod life row.
    // A day or more remaining shows days and hours, less than a day shows
    // hours and minutes, and less than an hour shows only minutes.
    var daysRemaining: Int? {
        if case .timeRemaining(let remaining, _) = self, remaining >= .days(1) {
            return Int(remaining.days)
        }
        return nil
    }

    var hoursRemaining: Int? {
        if case .timeRemaining(let remaining, _) = self, remaining >= .hours(1) {
            return Int(remaining.hours.truncatingRemainder(dividingBy: 24))
        }
        return nil
    }

    var minutesRemaining: Int? {
        if case .timeRemaining(let remaining, _) = self, remaining < .days(1) {
            return Int(remaining.minutes.truncatingRemainder(dividingBy: 60))
        }
        return nil
    }

    func progressColor(guidanceColors: GuidanceColors) -> Color {
        switch self {
        case .expired:
            return guidanceColors.critical
        case .timeRemaining(_, let timeUntilExpirationReminder):
            return timeUntilExpirationReminder <= Pod.timeRemainingWarningThreshold ? guidanceColors.warning : .accentColor
        default:
            return Color.secondary
        }
    }
    
    func labelColor(using guidanceColors: GuidanceColors) -> Color  {
        switch self {
        case .expired:
            return guidanceColors.critical
        default:
            return .secondary
        }
    }

    
    var localizedLabelText: String {
        switch self {
        case .podActivating:
            return LocalizedString("Unfinished Activation", comment: "Label for pod life state when pod not fully activated")
        case .timeRemaining:
            return LocalizedString("Pod expires in", comment: "Label for pod life state when time remaining")
        case .expired:
            return LocalizedString("Pod expired", comment: "Label for pod life state when within pod expiration window")
        case .podDeactivating:
            return LocalizedString("Unfinished deactivation", comment: "Label for pod life state when pod not fully deactivated")
        case .noPod:
            return LocalizedString("No Pod", comment: "Label for pod life state when no pod paired")
        }
    }

    var nextPodLifecycleAction: OmniUIScreen {
        switch self {
        case .noPod:
            return .pairAndPrime
        case .podActivating(let screen):
            return screen // .pairAndPrime, .confirmAttachment or .insertCannula
        default:
            return .deactivate
        }
    }
    
    var nextPodLifecycleActionDescription: String {
        switch self {
        case .noPod:
            return LocalizedString("Pair Pod", comment: "Settings page link description when next lifecycle action is to pair new pod")
        case .podActivating:
            return LocalizedString("Finish Setup", comment: "Settings page link description when next lifecycle action is to finish setup")
        case .podDeactivating:
            return LocalizedString("Finish deactivation", comment: "Settings page link description when next lifecycle action is to finish deactivation")
        default:
            return LocalizedString("Deactivate Pod", comment: "Settings page link description when next lifecycle action is to deactivate pod")
        }
    }
    
    var nextPodLifecycleActionColor: Color {
        switch self {
        case .podActivating, .noPod:
            return .accentColor
        default:
            return .red
        }
    }

    var isActive: Bool {
        switch self {
        case .expired, .timeRemaining:
            return true
        default:
            return false
        }
    }

    var allowsPumpManagerRemoval: Bool {
        if case .noPod = self {
            return true
        }
        return false
    }
}

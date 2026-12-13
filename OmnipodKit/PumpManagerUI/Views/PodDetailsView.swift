//
//  PodDetailsView.swift
//  OmnipodKit
//
//  From OmniBLE/PumpManageUI/Views/PodDetailsView.swift
//  Created by Pete Schwamb on 4/14/20.
//  Copyright © 2021 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopKitUI


struct PodDetails {
    var podType: PodType
    var address: UInt32
    var lotNumber: UInt32
    var sequenceNumber: UInt32
    var firmwareVersion: String
    var iFirmwareVersion: String
    var deviceName: String?
    var totalDelivery: Double?
    var lastStatus: Date?
    var fault: DetailedStatus?
    var activatedAt: Date?
    var deliveryStoppedAt: Date?
    var podTime: TimeInterval
    var isSimulated: Bool = false
    var isUnverified: Bool = false
}

struct PodDetailsView: View {
    @Environment(\.guidanceColors) var guidanceColors
    
    var podDetails: PodDetails
    var title: String
    
    let statusAgeFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()

        formatter.allowedUnits = [.day, .hour, .minute, .second]
        formatter.maximumUnitCount = 1
        formatter.unitsStyle = .short

        return formatter
    }()

    let activeTimeFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()

        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 2
        formatter.unitsStyle = .full

        return formatter
    }()

    let dateFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.timeStyle = .short
        dateFormatter.dateStyle = .medium
        dateFormatter.doesRelativeDateFormatting = true
        return dateFormatter
    }()

    private func row(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
        }
    }

    var totalDeliveryText: String {
        if let delivery = podDetails.totalDelivery {
            return String(format: LocalizedString("%@ U", comment: "Format string for total delivery on pod details screen"), delivery.twoDecimals)
        } else {
            return LocalizedString("NA", comment: "String shown on pod details for total delivery when not available.")
        }
    }

    /// Returns the string for the number of hours pod was active to two decimals. This value is always
    /// based on the pod's internal clock whether it is from a faulted, deactivated or currently active pod.
    var podHoursText: String {
        let podTime: TimeInterval

        if let faultTime = podDetails.fault?.faultEventTimeSinceActivation {
            /// Since the pod has a valid faultEventTimeSinceActivation, use this rather than the pod's time.
            /// Reset type pod faults return atypical fault time values that will not be considered valid on decode.
            podTime = faultTime
        } else {
            /// Otherwise use the always increasing podTime to compute the pod
            /// hours for reset pod faults, deactivated pods, or currently active pods.
            podTime = podDetails.podTime
        }
        return podTime.hours.twoDecimals
    }

    var lastStatusText: String {
        if let lastStatus = podDetails.lastStatus, let ageString = statusAgeFormatter.string(from: Date().timeIntervalSince(lastStatus)) {
            return String(format: LocalizedString("%@ ago", comment: "Format string for last status date on pod details screen"), ageString)
        } else {
            return LocalizedString("NA", comment: "String shown on pod details for last status date when not available.")
        }
    }

    var body: some View {
        List {
            row(LocalizedString("Pod Type", comment: "description label for pod type pod details row"), value: String(describing: podDetails.podType.description))
            if podDetails.isSimulated {
                row(LocalizedString("Certificate", comment: "description label for the pod certificate pod details row"),
                    value: LocalizedString("Simulated pod", comment: "Pod details value when the pod's certificate is from the pod simulator"))
            } else if podDetails.isUnverified {
                row(LocalizedString("Certificate", comment: "description label for the pod certificate pod details row"),
                    value: LocalizedString("Not from Insulet", comment: "Pod details value when the user chose to pair with a pod whose certificate is not Insulet's"))
            }
            if let deviceName = podDetails.deviceName {
                row(LocalizedString("Device Name", comment: "description label for device name pod details row"), value: deviceName)
            }
            row(LocalizedString("Address", comment: "description label for address pod details row"), value: String(format: "0x%08X", podDetails.address))
            if podDetails.podType.isEros {
                row(LocalizedString("Lot", comment: "description label for lot pod details row"),
                    value: String(format: "L%05u", podDetails.lotNumber))
            } else {
                row(LocalizedString("Lot", comment: "description label for lot pod details row"),
                    value: lotDecode(lot: podDetails.lotNumber).readableText)
                row(LocalizedString("Lot Number", comment: "description label for lot number pod details row"),
                    value: String(describing: podDetails.lotNumber))
            }
            row(LocalizedString("Sequence Number", comment: "description label for sequence number pod details row"), value: String(format: "%07d", podDetails.sequenceNumber))
            row(LocalizedString("Firmware Version", comment: "description label for firmware version pod details row"), value: podDetails.firmwareVersion)
            if podDetails.podType.isEros {
                row(LocalizedString("RF Firmware Version", comment: "description label for rf firmware version pod details row"), value: podDetails.iFirmwareVersion)
            } else {
                row(LocalizedString("BLE Firmware Version", comment: "description label for ble firmware version pod details row"), value: podDetails.iFirmwareVersion)
            }
            row(LocalizedString("Total Delivery", comment: "description label for total delivery pod details row"), value: totalDeliveryText)
            row(LocalizedString("Pod Hours", comment: "description label for pod hours pod details row"), value: podHoursText)
            if let activatedAt = podDetails.activatedAt {
                row(LocalizedString("Activation", comment: "description label for activation pod details row"), value: dateFormatter.string(from: activatedAt))
            }
            if let deliveryStoppedAt = podDetails.deliveryStoppedAt {
                if podDetails.fault != nil {
                    row(LocalizedString("Faulted", comment: "description label for faulted pod details row"), value: dateFormatter.string(from: deliveryStoppedAt))
                } else {
                    row(LocalizedString("Deactivation", comment: "description label for deactivation pod details row"), value: dateFormatter.string(from: deliveryStoppedAt))
                }
            } else {
                row(LocalizedString("Last Status", comment: "description label for last status date pod details row"), value: lastStatusText)
            }
            if let fault = podDetails.fault, let pdmRef = fault.pdmRef {
                Section {
                    VStack(alignment: .leading) {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(guidanceColors.critical)
                            Text(LocalizedString("Pod Fault Details", comment: "description label for pod fault details"))
                                .fontWeight(.semibold)
                        }.padding(.vertical, 4)
                        let faultCode = fault.faultEventCode
                        Text(String(format: LocalizedString("Internal Pod fault code %1$@\n%2$@\nRef: %3$@\n",
                                comment: "The format string for the pod fault info: (1: fault code) (2: fault description) (3: pdm ref string)"),
                                String(format: "%03u", faultCode.rawValue), faultCode.faultDescription, pdmRef))
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.automatic)
    }
}

struct PodDetailsView_Previews: PreviewProvider {
    static var previews: some View {
        PodDetailsView(podDetails: PodDetails(podType: dashType, address: 0x17012345, lotNumber: 123456789, sequenceNumber: 1234567, firmwareVersion: "4.3.2", iFirmwareVersion: "1.2.3", deviceName: "DashPreviewPod", totalDelivery: 99, lastStatus: Date(), fault: nil, activatedAt: Date().addingTimeInterval(.days(2)), deliveryStoppedAt: nil, podTime: .days(2)), title: "Pod Details")
    }
}

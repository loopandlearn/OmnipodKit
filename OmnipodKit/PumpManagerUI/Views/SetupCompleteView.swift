//
//  SetupCompleteView.swift
//  OmnipodKit
//
//  From OmniBLE/PumpManageUI/Views/SetupCompleteView.swift
//  Created by Pete Schwamb on 3/2/21.
//  Copyright © 2021 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopKitUI


struct SetupCompleteView: View {
    
    @Environment(\.verticalSizeClass) var verticalSizeClass
    @Environment(\.appName) private var appName

    
    private var onSaveScheduledExpirationReminder: ((_ selectedDate: Date?, _ completion: @escaping (_ error: Error?) -> Void) -> Void)?
    private var onSaveReservoirFillAmount: ((_ selectedValue: Int) -> Void)?
    private var onSaveDefaultReservoirFillAmount: ((_ selectedValue: Int) -> Void)?
    private var didFinish: () -> Void
    private var didRequestDeactivation: () -> Void
    private var dateFormatter: DateFormatter

    @State private var scheduledReminderDate: Date?

    @State private var scheduleReminderDateEditViewIsShown: Bool = false

    @State private var reservoirFillAmount: Int // 0 when not set

    @State private var defaultReservoirFillAmount: Int // 0 when not set

    var allowedDates: [Date]

    init(scheduledReminderDate: Date?, dateFormatter: DateFormatter, allowedDates: [Date], onSaveScheduledExpirationReminder: ((_ selectedDate: Date?, _ completion: @escaping (_ error: Error?) -> Void) -> Void)?, reservoirFillAmount: Int, defaultReservoirFillAmount: Int, onSaveReservoirFillAmount: ((_ selectedValue: Int) -> Void)?, onSaveDefaultReservoirFillAmount: ((_ selectedValue: Int) -> Void)?, didFinish: @escaping () -> Void, didRequestDeactivation: @escaping () -> Void)
    {
        self._scheduledReminderDate = State(initialValue: scheduledReminderDate)
        self.dateFormatter = dateFormatter
        self.allowedDates = allowedDates
        self.onSaveScheduledExpirationReminder = onSaveScheduledExpirationReminder
        self._reservoirFillAmount = State(initialValue: reservoirFillAmount)
        self._defaultReservoirFillAmount = State(initialValue: defaultReservoirFillAmount)
        self.onSaveReservoirFillAmount = onSaveReservoirFillAmount
        self.onSaveDefaultReservoirFillAmount = onSaveDefaultReservoirFillAmount
        self.didFinish = didFinish
        self.didRequestDeactivation = didRequestDeactivation
    }
    
    var body: some View {
        GuidePage(content: {
            VStack {
                LeadingImage("Pod")
                Text(LocalizedString("Your Pod is ready for use.\n\nThe default expiration reminder and low reservoir alerts have been configured. You can change the alerts for the current Pod in the Notification Settings.", comment: "Format string for instructions for setup complete view"))
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
                VStack(alignment: .leading) {
                    Text(LocalizedString("Scheduled Reminder", comment: "Scheduled reminder card title on SetupCompleteView"))
                    Divider()
                    NavigationLink(
                        destination: ScheduledExpirationReminderEditView(
                            scheduledExpirationReminderDate: scheduledReminderDate,
                            allowedDates: allowedDates,
                            dateFormatter: dateFormatter,
                            onSave: { (newDate, completion) in
                                onSaveScheduledExpirationReminder?(newDate) { (error) in
                                    if error == nil {
                                        scheduledReminderDate = newDate
                                    }
                                    completion(error)
                                }
                            },
                            onFinish: { scheduleReminderDateEditViewIsShown = false }),
                        isActive: $scheduleReminderDateEditViewIsShown)
                    {
                        RoundedCardValueRow(
                            label: LocalizedString("Time", comment: "Label for expiration reminder row"),
                            value: scheduledReminderDateString(scheduledReminderDate),
                            highlightValue: false
                        )
                    }
                }
            }
            .padding(.bottom, 8)
            .accessibility(sortPriority: 1)

            // A separate list row, since tapping a row opens every NavigationLink in it
            NavigationLink(
                destination: ReservoirFillAmountView(
                    reservoirFillAmount: reservoirFillAmount,
                    defaultReservoirFillAmount: defaultReservoirFillAmount,
                    hasActivePod: true,
                    onSaveReservoirFillAmount: { newValue in
                        onSaveReservoirFillAmount?(newValue)
                        reservoirFillAmount = newValue
                    },
                    onSaveDefaultReservoirFillAmount: { newValue in
                        onSaveDefaultReservoirFillAmount?(newValue)
                        defaultReservoirFillAmount = newValue
                    })
            ) {
                RoundedCardValueRow(
                    label: LocalizedString("Reservoir Fill Amount", comment: "Label for reservoir fill amount row on SetupCompleteView"),
                    value: formatReservoirFillAmount(reservoirFillAmount),
                    spokenValue: spokenReservoirFillAmount(reservoirFillAmount),
                    highlightValue: false
                )
            }
        }) {
            Button(action: {
                didFinish()
            }) {
                Text(LocalizedString("Finish Setup", comment: "Action button title to continue at Setup Complete"))
                    .actionButtonStyle(.primary)
            }
            .padding()
            .background(Color(UIColor.systemBackground))
            .zIndex(1)
        }
        .navigationTitle(LocalizedString("Setup Complete", comment: "Title of SetupCompleteView"))
        .navigationBarTitleDisplayMode(.automatic)
    }
    
    private func scheduledReminderDateString(_ scheduledDate: Date?) -> String {
        if let scheduledDate = scheduledDate {
            return dateFormatter.string(from: scheduledDate)
        } else {
            return LocalizedString("No Reminder", comment: "Value text for no expiration reminder")
        }
    }
}

struct SetupCompleteView_Previews: PreviewProvider {
    static var previews: some View {
        SetupCompleteView(
            scheduledReminderDate: Date(),
            dateFormatter: DateFormatter(),
            allowedDates: [Date()],
            onSaveScheduledExpirationReminder: { (date, completion) in
            },
            reservoirFillAmount: 150,
            defaultReservoirFillAmount: 200,
            onSaveReservoirFillAmount: { _ in },
            onSaveDefaultReservoirFillAmount: { _ in },
            didFinish: {
            },
            didRequestDeactivation: {
            }
        )
    }
}

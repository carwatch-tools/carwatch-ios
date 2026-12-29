import SwiftUI
import Combine
import CoreTransferable
import UniformTypeIdentifiers

struct MuseBedtimeView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var alarmVM: AlarmViewModel
    @ObservedObject private var monitor = MuseOvernightMonitor.shared
    @AppStorage("muse.sampleAlertEnabled") private var sampleAlertEnabled = false
    @State private var testResult: LocalizedStringKey?
    @State private var testScheduling = false
    @State private var clockBackupConfirmed = false
    @State private var now = Date()
    @State private var overnightResumeAt = Date().addingTimeInterval(5 * 60 * 60)
    @State private var showDiagnosticExporter = false
    @State private var diagnosticExport: MuseCSVExport?
    @State private var preparingOvernightExport = false
    @State private var saveOvernightDiagnostics = false
    @State private var diagnosticExportError = false
    private let clock = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    let openSchedule: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Headband") {
                    Text(monitor.status)
                    if let pairedName = monitor.pairedName {
                        LabeledContent("Saved headband", value: pairedName)
                    }
                    if let firmware = monitor.firmware {
                        LabeledContent("Firmware", value: firmware)
                    }
                    if let battery = monitor.battery {
                        LabeledContent("Battery", value: "\(battery)%")
                    }
                    if let lastSignal = monitor.lastSignalAt {
                        if now.timeIntervalSince(lastSignal) >= 5 {
                            Text("Muse signal interrupted").foregroundStyle(.secondary)
                        }
                        LabeledContent("Last EEG received") {
                            Text(lastSignal, format: .dateTime.hour().minute().second())
                        }
                        if !monitor.channelQuality.isEmpty {
                            LabeledContent("Usable EEG channels (filtered)") {
                                Text("\(monitor.usableChannels) of 4")
                            }
                            DisclosureGroup("EEG channel details") {
                                ForEach(Array(monitor.channelQuality.enumerated()), id: \.offset) { index, quality in
                                    LabeledContent(AthenaWakeDetector.electrodeNames[index]) {
                                        Text(qualityLabel(quality))
                                    }
                                }
                            }
                        }
                    }
                    if !monitor.isPauseTestRunning && monitor.estimate == nil && !monitor.awaitingManualWakeup {
                        connectionControls
                    }
                }

                pauseTestSection

                Section("Overnight diagnostics") {
                    if monitor.isOvernightDiagnosticsRecording {
                        Label("Recording overnight EEG and motion", systemImage: "record.circle")
                        Button("Finish diagnostic recording") { monitor.stopOvernightDiagnostics() }
                    } else if monitor.canConfigureOvernightDiagnostics {
                        Toggle("Save overnight EEG and motion", isOn: $saveOvernightDiagnostics)
                        Text("Start overnight tracking to save the complete recording as one CSV.")
                            .foregroundStyle(.secondary)
                    }
                    if monitor.overnightDiagnosticsFailed {
                        Text("CARWatch could not save all overnight data.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(monitor.overnightRecordings) { recording in
                        Button {
                            exportOvernight(recording)
                        } label: {
                            LabeledContent("Export overnight CSV") {
                                Text(recording.startedAt, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        .disabled(preparingOvernightExport)
                        if recording.hasSamples == false {
                            Text("No EEG or motion data in this recording.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if preparingOvernightExport { ProgressView("Preparing overnight export…") }
                }

                Section("Backup wake-up alarm") {
                    if let backup = alarmVM.nextBackupWakeup() {
                        let alarmScheduled = NotificationManager.instance.isWakeupAlarmScheduled(id: backup.id, at: backup.date)
                        LabeledContent("Scheduled wake-up time") {
                            Text(backup.date, format: .dateTime.weekday().month().day().hour().minute())
                        }
                        if alarmScheduled {
                            Label("Backup alarm set", systemImage: "alarm.fill")
                        } else {
                            Text("Set an alarm for this time in the iPhone Clock app.")
                            Toggle("I set the Clock backup alarm", isOn: $clockBackupConfirmed)
                        }
                    } else {
                        Text("Set your wake-up time and turn on the wake-up reminder in Schedule.")
                    }
                    Button("Open Schedule", action: openSchedule)
                }

                Section("Overnight tracking") {
                    if let estimate = monitor.estimate {
                        LabeledContent("Estimated wake-up") {
                            Text(estimate.onset, format: .dateTime.hour().minute())
                        }
                        Text("Review the estimate on the Wakeup tab.")
                    } else if monitor.awaitingManualWakeup {
                        Text("Report your wake-up time on the Wakeup tab.")
                    } else if monitor.isTracking {
                        Label("Overnight tracking started", systemImage: "moon.fill")
                        Button("Stop overnight tracking", role: .destructive) {
                            monitor.finish(reason: "stopped_by_participant")
                        }
                    } else {
                        Toggle("Sound an alarm when wake-up is detected", isOn: $sampleAlertEnabled)
                        Button("Start overnight tracking") {
                            guard let backup = alarmVM.nextBackupWakeup(), backupReady else { return }
                            monitor.start(
                                backupAt: backup.date, alertOnDetection: sampleAlertEnabled,
                                saveOvernightDiagnostics: saveOvernightDiagnostics
                            )
                        }
                        .disabled(!canStartTracking)
                        Text("After two hours of tracking, Muse can look for wake-up during the 90 minutes before the backup alarm. Review the estimate before using it for study samples.")
                            .foregroundStyle(.secondary)
                    }
#if DEBUG
                    Button("Test sample alert in 10 seconds", action: testAlert)
                        .disabled(testScheduling)
                    if let testResult { Text(testResult).foregroundStyle(.secondary) }
#endif
                }
            }
            .navigationTitle("Muse EEG")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                monitor.refresh()
                monitor.loadOvernightRecordings()
                if let backup = alarmVM.nextBackupWakeup(),
                   backup.date.addingTimeInterval(-3 * 60 * 60) > Date() {
                    overnightResumeAt = backup.date.addingTimeInterval(-3 * 60 * 60)
                }
            }
            .onReceive(clock) { date in
                now = date
                monitor.refresh(at: date)
            }
            .onDisappear { monitor.closePreview() }
            .fileExporter(
                isPresented: $showDiagnosticExporter,
                item: diagnosticExport,
                contentTypes: [.commaSeparatedText],
                defaultFilename: diagnosticExport?.filename,
                onCompletion: { result in
                    diagnosticExport = nil
                    if case .failure = result { diagnosticExportError = true }
                },
                onCancellation: { diagnosticExport = nil }
            )
            .alert("Could not export the overnight CSV", isPresented: $diagnosticExportError) {
                Button("OK", role: .cancel) { }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { monitor.refresh() }
            }
        }
    }

    private var pauseTestSection: some View {
        Section("Muse pause and resume test") {
            if let test = monitor.pauseTest {
                testTime("Pause requested", at: test.pausedAt)
                testTime("Target resume time", at: test.target)
                if let quietObservedAt = test.quietObservedAt {
                    testTime("EEG and motion paused", at: quietObservedAt)
                }
                if let battery = test.batteryAtPause {
                    LabeledContent("Battery at pause", value: "\(battery)%")
                }
                if let disconnectedAt = test.disconnectedAt {
                    testTime("Bluetooth disconnected", at: disconnectedAt)
                }
                if let requestedAt = test.resumeRequestedAt {
                    testTime("Resume requested", at: requestedAt)
                    if let source = test.resumeSource {
                        switch source {
                        case .manual: Text("Resume started manually.")
                        case .appTimer: Text("Resume started by CARWatch.")
                        case .backgroundRefresh: Text("Resume started by iOS background refresh.")
                        }
                    }
                }
                if let firstEEGAt = test.firstEEGAt {
                    testTime("First EEG after resume", at: firstEEGAt)
                }
                if let firstMotionAt = test.firstMotionAt {
                    testTime("First motion after resume", at: firstMotionAt)
                }
                if let outcome = test.outcome {
                    switch outcome {
                    case .resumed: Text("Muse EEG and motion resumed.")
                    case .timedOut: Text("Muse EEG and motion did not both resume.")
                    case .cancelled: Text("Test cancelled.")
                    case .pauseFailed: Text("Muse sensor data continued after the pause request.")
                    }
                } else {
                    if !test.backgroundScheduled {
                        Text("Background scheduling was unavailable. Open Muse EEG at the target time or use Resume now.")
                            .foregroundStyle(.secondary)
                    }
                    if test.resumeRequestedAt == nil {
                        Button("Resume now") { monitor.resumePauseTest() }
                    }
                    Button("Cancel test", role: .cancel) { monitor.cancelPauseTest() }
                }
            }

            if !monitor.isPauseTestRunning {
                Button("Quick test · 3 minutes") {
                    monitor.startPauseTest(resumeAt: Date().addingTimeInterval(3 * 60))
                }
                .disabled(!monitor.canStartPauseTest)
                DatePicker("Overnight resume time", selection: $overnightResumeAt, in: now...)
                Button("Start overnight pause test") {
                    monitor.startPauseTest(resumeAt: overnightResumeAt)
                }
                .disabled(!monitor.canStartPauseTest || overnightResumeAt.timeIntervalSince(now) <= 10)
                Text("Connect Muse and wait for live EEG before starting. iOS may delay an automatic resume while the phone is locked.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func testTime(_ label: LocalizedStringKey, at date: Date) -> some View {
        LabeledContent(label) {
            Text(date, format: .dateTime.month().day().hour().minute().second())
        }
    }

    private func exportOvernight(_ recording: MuseOvernightDiagnostics.Recording) {
        preparingOvernightExport = true
        Task { @MainActor in
            defer { preparingOvernightExport = false }
            do {
                let id = recording.id
                let csv = try await Task.detached(priority: .userInitiated) {
                    let root = try MuseOvernightDiagnostics.storageDirectory()
                    return try MuseOvernightDiagnostics.csvForExport(id, in: root)
                }.value
                let date = recording.startedAt.formatted(.iso8601.year().month().day().dateSeparator(.dash))
                diagnosticExport = MuseCSVExport(url: csv, filename: "CARWatch-Muse-Overnight-\(date).csv")
                showDiagnosticExporter = true
            } catch {
                diagnosticExportError = true
            }
        }
    }

    private func qualityLabel(_ quality: AthenaWakeDetector.ChannelQuality) -> LocalizedStringKey {
        switch quality {
        case .usable: "Usable"
        case .flat: "Very little variation"
        case .clipped: "Signal reached sensor limit"
        case .largeSwings: "Large signal swings"
        case .electricalNoise: "Electrical interference"
        }
    }

    private var canStartTracking: Bool {
        guard !monitor.isPauseTestRunning, monitor.isConnected, monitor.usableChannels >= 2, let lastSignal = monitor.lastSignalAt,
              now.timeIntervalSince(lastSignal) < 3 else { return false }
        return backupReady
    }

    private var backupReady: Bool {
        guard let backup = alarmVM.nextBackupWakeup() else { return false }
        return clockBackupConfirmed || NotificationManager.instance.isWakeupAlarmScheduled(id: backup.id, at: backup.date)
    }

    @ViewBuilder
    private var connectionControls: some View {
        if !monitor.isConnected {
            if monitor.pairedName != nil && !monitor.isBusy {
                Button("Reconnect saved headband") { monitor.reconnect() }
            }
            if !monitor.isTracking {
                ForEach(monitor.devices) { device in
                    Button(device.name) { monitor.connect(to: device.id) }
                }
                Button("Find Muse headbands") { monitor.scan() }
            } else if !monitor.isBusy {
                Button("Reconnect saved headband") { monitor.reconnect() }
            }
        } else if !monitor.isTracking {
            Button("Disconnect headband") { monitor.closePreview() }
        }
    }

#if DEBUG
    private func testAlert() {
        testScheduling = true
        Task { @MainActor in
            let id = MuseOvernightMonitor.alertPrefix + "test"
            NotificationManager.instance.cancelMuseAlert(id: id)
            let delivery = await NotificationManager.instance.scheduleMuseAlert(id: id, test: true)
            switch delivery {
            case "alarm_kit": testResult = "Test alarm scheduled. You can lock your iPhone."
            case "notification": testResult = "Test sent as a notification. Check CARWatch alarm access in Settings."
            default: testResult = "Could not schedule a test alert. Check CARWatch permissions in Settings."
            }
            testScheduling = false
        }
    }
#endif
}


private struct MuseCSVExport: Transferable {
    let url: URL
    let filename: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .commaSeparatedText) { recording in
            SentTransferredFile(recording.url)
        }
    }
}

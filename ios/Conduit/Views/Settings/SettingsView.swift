import SwiftUI

/// Settings screen: webhook, sync intervals, data types, about.
struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var viewModel: SettingsViewModel?
    @State private var saveError: String? = nil
    @State private var showAdvanced = false
    @State private var showExportSheet = false
    @State private var exportText = ""
    @State private var showResetAlert = false
    @State private var showResetSyncAlert = false

    var body: some View {
        NavigationStack {
            Group {
                if let vm = viewModel {
                    SettingsContent(
                        viewModel: vm,
                        saveError: $saveError,
                        showAdvanced: $showAdvanced,
                        showExportSheet: $showExportSheet,
                        exportText: $exportText,
                        showResetAlert: $showResetAlert,
                        showResetSyncAlert: $showResetSyncAlert,
                        appState: appState
                    )
                } else {
                    ProgressView()
                        .onAppear {
                            let vm = SettingsViewModel(appState: appState)
                            vm.load()
                            viewModel = vm
                        }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
        }
        .sheet(isPresented: $showExportSheet) {
            ActivityView(text: exportText)
        }
        .alert("Reset Onboarding", isPresented: $showResetAlert) {
            Button("Reset", role: .destructive) {
                appState.resetOnboarding()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will restart the onboarding wizard. Your webhook configuration and sync history will be preserved.")
        }
        .alert("Reset Sync & Clear Queue", isPresented: $showResetSyncAlert) {
            Button("Clear Queue", role: .destructive) {
                appState.resetSyncQueue()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every sample waiting to upload and resets sync so Conduit captures only new data going forward. Already-delivered data on your server is unaffected. Use this once if a full history backfill was queued.")
        }
    }
}

private struct SettingsContent: View {
    @Bindable var viewModel: SettingsViewModel
    @Binding var saveError: String?
    @Binding var showAdvanced: Bool
    @Binding var showExportSheet: Bool
    @Binding var exportText: String
    @Binding var showResetAlert: Bool
    @Binding var showResetSyncAlert: Bool
    let appState: AppState

    var body: some View {
        List {
            // MARK: Webhook
            Section("Webhook") {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("URL")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField("https://your-server.example.com/webhook", text: $viewModel.webhookURL)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityLabel("Webhook URL")
                    }

                    MaskedTokenField(
                        label: "Bearer Token",
                        hasStoredToken: viewModel.hasToken,
                        input: $viewModel.tokenInput
                    )

                    WebhookTestView(
                        isTesting: viewModel.isTesting,
                        result: viewModel.testResult,
                        onTest: { Task { await viewModel.testConnection() } }
                    )
                }
                .padding(.vertical, 4)
            }

            // MARK: Save
            if let error = saveError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .font(.subheadline)
                }
            }

            Section {
                Button(action: {
                    do {
                        try viewModel.save()
                        saveError = nil
                    } catch {
                        saveError = error.localizedDescription
                    }
                }) {
                    Text("Save Changes")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Save settings changes")
            }

            // MARK: Sync
            Section("Sync") {
                Picker("Minimum Interval", selection: $viewModel.minIntervalSeconds) {
                    ForEach(SettingsViewModel.minIntervalOptions, id: \.seconds) { option in
                        Text(option.label).tag(option.seconds)
                    }
                }
                .accessibilityLabel("Minimum sync interval")
                .accessibilityHint("How often Conduit will upload new health samples")

                DisclosureGroup(isExpanded: $showAdvanced) {
                    Stepper("Batch size: \(viewModel.batchMaxSize)",
                            value: $viewModel.batchMaxSize,
                            in: 10...2000, step: 50)
                    .accessibilityLabel("Maximum batch size: \(viewModel.batchMaxSize) samples")

                    Stepper("Force flush at \(viewModel.forceFlushThreshold) pending",
                            value: $viewModel.forceFlushThreshold,
                            in: 10...1000, step: 10)
                    .accessibilityLabel("Force flush threshold: \(viewModel.forceFlushThreshold) samples")

                    Stepper("Outbox cap: \(viewModel.outboxCap.formatted())",
                            value: $viewModel.outboxCap,
                            in: 1000...500_000, step: 5000)
                    .accessibilityLabel("Outbox cap: \(viewModel.outboxCap.formatted()) samples")
                } label: {
                    Text("Advanced")
                        .accessibilityLabel("Advanced sync settings")
                }
            }

            // MARK: Alerts
            SyncStoppedAlertSection(viewModel: viewModel)

            // MARK: Data Types
            Section("Data Types") {
                ForEach(HealthCategory.allCases, id: \.self) { category in
                    let types = HealthTypeRegistry.shared.types(in: category)
                    if !types.isEmpty {
                        NavigationLink(destination: DataTypesCategoryView(
                            category: category,
                            viewModel: viewModel
                        )) {
                            HStack {
                                Text(category.rawValue)
                                Spacer()
                                let enabledCount = types.filter { viewModel.enabledTypeIDs.contains($0.identifier) }.count
                                Text("\(enabledCount)/\(types.count)")
                                    .foregroundStyle(.secondary)
                                    .font(.subheadline)
                            }
                        }
                        .accessibilityLabel("\(category.rawValue): \(types.filter { viewModel.enabledTypeIDs.contains($0.identifier) }.count) of \(types.count) enabled")
                    }
                }

                if viewModel.sensitiveTypesBlockedByDemoReceiver {
                    DemoReceiverNotice()
                }

                NavigationLink(destination: HKPermissionsDetailView(viewModel: viewModel)) {
                    Label("Health Permissions", systemImage: "heart.fill")
                }
                .accessibilityLabel("View Health permissions information")
            }

            // MARK: Import History
            Section {
                NavigationLink(destination: ImportHistoryView(viewModel: viewModel)) {
                    Label("Import History", systemImage: "clock.arrow.circlepath")
                }
                .accessibilityLabel("Import past Health history")
                .accessibilityHint("Deliberately upload past Apple Health data for a time range you choose")
            } header: {
                Text("History")
            } footer: {
                Text("Conduit captures only new data going forward. Use this to deliberately upload PAST Health data — you choose how far back.")
            }

            // MARK: About
            Section("About") {
                LabeledContent("Version", value: viewModel.appVersion)
                    .accessibilityLabel("App version: \(viewModel.appVersion)")

                Link(destination: URL(string: "https://health.noebrito.dev/privacy")!) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
                .accessibilityLabel("Open privacy policy in browser")

                ReviewHelpLinks(onHelp: { appState.reviewPrompt.suppressSession() })

                // The only entry point to the tip jar anywhere in the app.
                NavigationLink {
                    SupportView()
                        .onAppear { appState.reviewPrompt.suppressSession() }
                } label: {
                    Label("Support Conduit", systemImage: "cup.and.saucer")
                }
                .accessibilityHint("Optional tips to the developer. Nothing is unlocked.")

                NavigationLink("Open Source Licenses") {
                    LicensesView()
                }

                Button(action: {
                    viewModel.buildExportJSON()
                    exportText = viewModel.exportConfigJSON ?? "{}"
                    showExportSheet = true
                }) {
                    Label("Export Configuration", systemImage: "square.and.arrow.up")
                }
                .accessibilityLabel("Export configuration as JSON")
                .accessibilityHint("Share your Conduit configuration for backup or transfer")

                Button(role: .destructive, action: { appState.reviewPrompt.suppressSession(); showResetSyncAlert = true }) {
                    Label("Reset Sync & Clear Queue", systemImage: "trash.circle")
                }
                .accessibilityLabel("Reset sync and clear pending queue")
                .accessibilityHint("Deletes all pending uploads and resumes capturing only new data going forward")

                Button(role: .destructive, action: { appState.reviewPrompt.suppressSession(); showResetAlert = true }) {
                    Label("Reset & Re-run Onboarding", systemImage: "arrow.counterclockwise")
                }
                .accessibilityLabel("Reset onboarding")
                .accessibilityHint("Restarts the setup flow; webhook configuration is preserved")
            }
        }
        .listStyle(.insetGrouped)
        .alert(
            "Resend Failed Readings?",
            isPresented: Binding(
                get: { viewModel.resendFailedOffer != nil },
                set: { if !$0 { viewModel.declineResendFailed() } }
            ),
            presenting: viewModel.resendFailedOffer
        ) { _ in
            Button("Resend") { viewModel.resendFailed() }
            Button("Not Now", role: .cancel) { viewModel.declineResendFailed() }
        } message: { count in
            Text("\(count.formatted()) reading\(count == 1 ? "" : "s") failed to deliver earlier. Send \(count == 1 ? "it" : "them") again with the new settings?")
        }
        .onChange(of: [viewModel.webhookURL, viewModel.tokenInput,
                       String(viewModel.minIntervalSeconds), String(viewModel.batchMaxSize),
                       String(viewModel.forceFlushThreshold), String(viewModel.outboxCap)]) { _, _ in
            appState.reviewPrompt.suppressSession()
        }
    }
}

/// The opt-in "sync has stopped" notification: a toggle (which is where
/// notification permission is asked) and how long a silence counts as stopped.
struct SyncStoppedAlertSection: View {
    let viewModel: SettingsViewModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Section {
            Toggle("Alert When Sync Stops", isOn: Binding(
                get: { viewModel.syncAlertEnabled },
                set: { isOn in Task { await viewModel.setSyncAlertEnabled(isOn) } }
            ))
            .disabled(viewModel.isChangingSyncAlert)
            .accessibilityIdentifier("settings.syncAlert.toggle")
            .accessibilityHint("Sends a notification when nothing has been delivered for the period you choose, or when your receiver rejects deliveries")

            if viewModel.syncAlertEnabled {
                Picker("Alert After", selection: Binding(
                    get: { viewModel.syncAlertPeriodHours },
                    set: { hours in Task { await viewModel.setSyncAlertPeriod(hours: hours) } }
                )) {
                    ForEach(SyncStoppedAlert.periodOptions, id: \.hours) { option in
                        Text(option.label).tag(option.hours)
                    }
                }
                .accessibilityIdentifier("settings.syncAlert.period")
                .accessibilityHint("How long without a delivery before Conduit alerts you")
            }

            if viewModel.showsSyncAlertPermissionNotice {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Notifications are off for Conduit.", systemImage: "bell.slash")
                        .foregroundStyle(.red)
                        .font(.subheadline)
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        Link("Turn On in Settings", destination: url)
                            .font(.subheadline)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Alerts")
        } footer: {
            Text("One notification when nothing has reached your receiver for this long, or when your receiver starts rejecting deliveries. It clears once a sync succeeds.")
        }
        .task { await viewModel.refreshSyncAlertPermission() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await viewModel.refreshSyncAlertPermission() } }
        }
    }
}

/// Explicit destinations; manual review never calls discretionary requestReview.
struct ReviewHelpLinks: View {
    static let reviewURL = URL(string: "https://apps.apple.com/app/id6786544769?action=write-review")!
    static let helpURL = URL(string: "https://github.com/noebrito/conduit/issues")!
    static let payloadDocsURL = URL(string: "https://github.com/noebrito/conduit/blob/main/docs/webhook/README.md")!
    @Environment(\.openURL) private var openURL
    var onHelp: () -> Void

    var body: some View {
        Link(destination: Self.reviewURL) {
            Label("Write an App Store Review", systemImage: "star")
        }
        Button {
            onHelp()
            openURL(Self.helpURL)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Label("Help & Feedback", systemImage: "questionmark.circle")
                Text("Opens public GitHub issues")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
        .accessibilityHint("Opens the public Conduit issue tracker on GitHub. No data is attached.")
        Link(destination: Self.payloadDocsURL) {
            VStack(alignment: .leading, spacing: 4) {
                Label("Webhook Payload Format", systemImage: "doc.text")
                Text("Opens the public webhook docs on GitHub")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
        .accessibilityHint("Opens the webhook payload documentation on GitHub, including the schema your endpoint receives.")
    }
}

// MARK: - Per-category type toggle list

struct DataTypesCategoryView: View {
    let category: HealthCategory
    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        let enabledIDs = viewModel.enabledTypeIDs
        List {
            Section {
                ForEach(HealthTypeRegistry.shared.types(in: category)) { type in
                    let isEnabled = enabledIDs.contains(type.identifier)
                    Toggle(isOn: Binding(
                        get: { viewModel.enabledTypeIDs.contains(type.identifier) },
                        set: { _ in viewModel.toggleType(type.identifier) }
                    )) {
                        Text(type.displayName)
                    }
                    .disabled(type.stream == .medicationDose && !type.isAvailableOnThisOS)
                    .accessibilityLabel(type.displayName)
                    .accessibilityHint(isEnabled ? "Enabled. Tap to disable." : "Disabled. Tap to enable.")
                }
            } footer: {
                if let footer = DemoReceiver.consentFooter(for: category) {
                    Text(footer)
                }
            }

            if category == .medications, let medication = HealthTypeRegistry.shared.medicationDose {
                MedicationsPickerSection(medication: medication, viewModel: viewModel)
            }

            if category.isSensitive && viewModel.sensitiveTypesBlockedByDemoReceiver {
                Section {
                    DemoReceiverNotice()
                }
            }
        }
        .navigationTitle(category.rawValue)
    }
}

/// The "Choose Medications to Share…" button. Medications have their own
/// per-medication sheet instead of the normal permission request (see
/// `HealthKitAuthorizer.requestMedicationAccess`), and it is the only way to add
/// or remove a shared medication from inside Conduit.
private struct MedicationsPickerSection: View {
    let medication: HealthDataType
    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        Section {
            if medication.isAvailableOnThisOS {
                Button {
                    Task { await viewModel.chooseMedicationsToShare() }
                } label: {
                    Label("Choose Medications to Share…", systemImage: "pills")
                }
                .accessibilityHint("Opens the iOS sheet where you pick which medications Conduit may read, and turns Medications on")
            } else {
                Label("Medications need iOS 26 or later.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
        } footer: {
            if medication.isAvailableOnThisOS {
                Text("iOS lists the medications in your Health app. Tap again any time to add or remove one; a medication you add to Health later asks there whether to share it with Conduit.")
            }
        }
    }
}

/// Shown while the webhook URL is the public demo receiver and a sensitive type
/// is enabled: those types are held back, not sent (`DemoReceiver`).
struct DemoReceiverNotice: View {
    var body: some View {
        Label {
            Text(DemoReceiver.refusalMessage)
                .font(.subheadline)
        } icon: {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Import History

/// Deliberate, user-triggered import of PAST Health data over a chosen range.
///
/// This is the opt-in counterpart to Conduit's forward-only default. The import
/// is paged and outbox-cap-bounded (see `SyncEngine.importHistory`) and never
/// touches the live forward-capture anchors, so ongoing capture is unaffected.
private struct ImportHistoryView: View {
    @Environment(AppState.self) private var appState
    @Bindable var viewModel: SettingsViewModel
    @State private var showConfirm = false
    @State private var isVisible = false
    /// Keeps the iPhone awake while an import runs on this screen; the iPhone
    /// locking would otherwise pause the import.
    @State private var idleTimer = ImportIdleTimerGuard { UIApplication.shared.isIdleTimerDisabled = $0 }
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            importStatusSection

            Section {
                Picker("Data types", selection: $viewModel.importAllTypes) {
                    Text("All enabled").tag(true)
                    Text("Choose").tag(false)
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Data types to import")

                if !viewModel.importAllTypes {
                    NavigationLink {
                        ImportTypeChooserView(viewModel: viewModel)
                    } label: {
                        LabeledContent(
                            "Chosen",
                            value: "\(viewModel.importTypes.count) of \(viewModel.enabledImportTypes.count)"
                        )
                    }
                    .accessibilityLabel("Choose data types, \(viewModel.importTypes.count) of \(viewModel.enabledImportTypes.count) chosen")
                }
            } header: {
                Text("Data types")
            } footer: {
                Text(viewModel.importAllTypes
                     ? "Every data type you've enabled is imported."
                     : "Only the data types you choose are imported — handy for a type you just turned on.")
            }
            .disabled(viewModel.isImportActive)

            Section {
                Picker("Time range", selection: $viewModel.importRange) {
                    ForEach(ImportRange.allCases) { range in
                        Text(range.label).tag(range)
                    }
                }
                .accessibilityLabel("Import time range")

                if viewModel.importRange == .custom {
                    DatePicker(
                        "Start date",
                        selection: $viewModel.customImportStart,
                        // Clamped to iOS's floor ONLY when every enabled type
                        // shares the same one — a grant can be limited per
                        // type, so clamping against a mixed grant would
                        // misrepresent whichever type it doesn't describe.
                        in: (viewModel.commonHistoryAccessFloor ?? .distantPast)...Date(),
                        displayedComponents: .date
                    )
                    .accessibilityLabel("Custom import start date")
                }

                DatePicker(
                    "End date",
                    selection: Binding(
                        get: { viewModel.effectiveImportEndDate },
                        set: { viewModel.setImportEndDate($0) }
                    ),
                    in: viewModel.importEndLowerBound...Date(),
                    displayedComponents: .date
                )
                .accessibilityLabel("Import end date")
            } header: {
                Text("Dates")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Imports from the start through the end of the end date; today means up to now. Duplicate samples already captured are skipped automatically.")
                    // Deliberately annotates rather than hiding/disabling any
                    // preset (including "All time") — the limitation can be
                    // per data type, so a global hide would be wrong whenever
                    // the grant is mixed across types.
                    if viewModel.hasLimitedHistoryAccess {
                        Text(viewModel.historyAccessFooterText)
                    }
                }
            }
            .disabled(viewModel.isImportActive)

            Section {
                Toggle("Upload on Wi-Fi only", isOn: Binding(
                    get: { viewModel.importWifiOnly },
                    set: { viewModel.setImportWifiOnly($0) }
                ))
                .accessibilityHint("Holds import uploads until the iPhone is on Wi-Fi")
            } header: {
                Text("Uploads")
            } footer: {
                Text("Import uploads always wait while Low Data Mode is on. With this on, they also wait for Wi-Fi. New data from live syncing still sends on any network.")
            }

            Section {
                if viewModel.isImportActive {
                    // Live progress lives in the Status section above, so this
                    // section stays purely the action the user can take. Cancel is
                    // offered for ANY live run, including one onboarding started.
                    Button(role: .cancel) {
                        viewModel.cancelImport()
                    } label: {
                        Label(
                            viewModel.isCancellingImport ? "Cancelling…" : "Cancel Import",
                            systemImage: "stop.circle"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    // The run stops at its next page boundary, so a second tap
                    // would be a no-op — don't invite one.
                    .disabled(viewModel.isCancellingImport)
                    .accessibilityLabel(viewModel.isCancellingImport ? "Cancelling import" : "Cancel import")
                    .accessibilityHint(
                        viewModel.isCancellingImport
                            ? "Stopping at the end of the page it's already reading"
                            : "Stops the import; anything already queued still uploads"
                    )
                } else {
                    if viewModel.canResumeImport {
                        Button {
                            viewModel.resumeImport()
                        } label: {
                            Label("Resume Import", systemImage: "play.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Resume import")
                        .accessibilityHint("Continues from where the import stopped instead of starting over")

                        Button {
                            showConfirm = true
                        } label: {
                            Label("Start Over", systemImage: "arrow.counterclockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!viewModel.canStartImport)
                        .accessibilityLabel("Start import over")
                        .accessibilityHint("Discards the paused progress and re-reads \(viewModel.importRange.label) from the most recent data")
                    } else {
                        Button {
                            showConfirm = true
                        } label: {
                            Label("Import History", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        // An import started elsewhere (onboarding's opt-in) is
                        // still a live run — don't offer to start a second one.
                        .disabled(viewModel.isImportActive || !viewModel.canStartImport)
                        .accessibilityLabel("Start import")
                        .accessibilityHint("Imports \(viewModel.importRange.label) of past Health data, most recent first")
                    }
                }
            }
        }
        .navigationTitle("Import History")
        .navigationBarTitleDisplayMode(.inline)
        // Status is read back out of the database, so an import interrupted by a
        // force-quit still reports "interrupted / resumable" after a relaunch.
        .onAppear {
            appState.reviewPrompt.suppressSession()
            viewModel.loadImportState()
            viewModel.observeImportState()
            Task { await viewModel.loadHistoryAccessFloors() }
            isVisible = true
            updateIdleTimer()
        }
        .onDisappear {
            isVisible = false
            idleTimer.release()
        }
        // The import finishing, failing or being cancelled flips this off and
        // gives the idle timer back.
        .onChange(of: viewModel.isImportActive) { _, _ in updateIdleTimer() }
        .onChange(of: viewModel.importWaitingForNetwork) { _, _ in updateIdleTimer() }
        // Widening access happens in the iOS Settings app — the exact round trip
        // the history-limited status copy asks for — and returning from it does
        // not re-fire `.onAppear` on a screen that stayed mounted. Without this,
        // the footer keeps asserting a floor that no longer applies and the
        // custom-date picker keeps refusing dates the user can now read.
        .onChange(of: scenePhase) { _, phase in
            updateIdleTimer(phase: phase)
            guard phase == .active else { return }
            Task { await viewModel.loadHistoryAccessFloors() }
        }
        .alert(alertTitle, isPresented: $showConfirm) {
            Button(alertConfirmLabel, role: viewModel.importNeedsVolumeWarning ? .destructive : nil) {
                viewModel.discardImportRun()
                viewModel.startImport()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
    }

    private func updateIdleTimer(phase: ScenePhase? = nil) {
        idleTimer.update(
            importRunning: viewModel.isImportActive,
            waitingForNetwork: viewModel.importWaitingForNetwork,
            screenVisible: isVisible && (phase ?? scenePhase) == .active
        )
    }

    // MARK: - Status

    /// The truthful, relaunch-surviving status of the most recent run.
    ///
    /// Its styling is driven by the persisted `ImportRunStatus`, so a truncated
    /// (interrupted / failed) import can never render as a green checkmark.
    @ViewBuilder
    private var importStatusSection: some View {
        if viewModel.isImportActive || viewModel.importRun != nil {
            Section {
                if viewModel.isImportActive {
                    statusRow(
                        icon: "arrow.triangle.2.circlepath",
                        tint: viewModel.isCancellingImport ? .orange : .accentColor,
                        title: viewModel.isCancellingImport ? "Cancelling…" : "Importing…",
                        detail: viewModel.importProgressText
                    )
                } else if let run = viewModel.importRun {
                    statusRow(
                        icon: icon(for: run),
                        tint: tint(for: run),
                        title: title(for: run),
                        detail: viewModel.importProgressText
                    )
                }

                LabeledContent("Staged this run", value: viewModel.importStagedCount.formatted())
                    .font(.subheadline)

                if let oldest = viewModel.importOldestReached {
                    LabeledContent(
                        "Every type reached back to",
                        value: oldest.formatted(date: .abbreviated, time: .omitted)
                    )
                    .font(.subheadline)
                }

                if let run = viewModel.importRun {
                    LabeledContent("Data types finished", value: "\(run.typesCompleted)/\(run.typesTotal)")
                        .font(.subheadline)
                }

                if let error = viewModel.importError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Import failed: \(error)")
                }
            } header: {
                Text("Status")
            } footer: {
                Text("While an import runs on this screen, Conduit keeps the iPhone from auto-locking. You can leave the app. The import stops at a clean point, keeps its place, and continues automatically when you reopen Conduit. iOS may also grant background time to continue sooner — that's up to iOS, so it isn't guaranteed.")
            }
        }
    }

    private func statusRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if viewModel.isImportActive {
                ProgressView()
            } else {
                Image(systemName: icon).foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Keys off the run row, not just its status: a known floor and an
    /// unconfirmable one each get an icon distinct from a plain
    /// pause/interruption, so a truncated or unconfirmed import never LOOKS
    /// like the same thing as an ordinary resumable pause, let alone a green
    /// checkmark.
    private func icon(for run: ImportRunState) -> String {
        switch run.status {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .interrupted:
            switch run.stopCause {
            case .historyLimited: return "exclamationmark.triangle.fill"
            case .historyAccessUnknown: return "questionmark.circle.fill"
            case .deviceLocked: return "lock.circle.fill"
            default: return "pause.circle.fill"
            }
        case .running: return "arrow.triangle.2.circlepath"
        }
    }

    private func tint(for run: ImportRunState) -> Color {
        switch run.status {
        case .completed: return .green
        case .failed: return .red
        case .interrupted: return .orange
        case .running: return .accentColor
        }
    }

    private func title(for run: ImportRunState) -> String {
        SettingsViewModel.statusTitle(for: run)
    }

    // MARK: - Confirmation

    private var alertTitle: String {
        viewModel.canResumeImport
            ? "Start over from the beginning?"
            : "Import \(viewModel.importRange.label)?"
    }

    private var alertConfirmLabel: String {
        viewModel.canResumeImport ? "Start Over" : "Import"
    }

    private var confirmMessage: String {
        // Honest about what leaving the app does: a clean pause that resumes
        // itself — NOT "it keeps importing in the background".
        let keepOpen = "You can leave the app: the import pauses at a clean point and picks itself back up when you return, or in background time iOS grants it."
        // An explicit bulk upload of sensitive history is named, not implied by
        // "the data types you've enabled".
        let sensitiveNames = viewModel.importSensitiveCategories.map(\.rawValue)
        let sensitive = sensitiveNames.isEmpty ? "" : " This includes your \(sensitiveNames.joined(separator: " and ")) history."
        if viewModel.canResumeImport {
            return "This discards the paused import's progress and re-reads \(viewModel.importRange.label) from the most recent data.\(sensitive) \(keepOpen)"
        }
        if viewModel.importNeedsVolumeWarning {
            return "This can stage a large amount of data — potentially hundreds of thousands to millions of samples for a multi-year range. It's paged and capped so it won't overwhelm the queue, but it may take a while and use significant network to upload.\(sensitive) \(keepOpen) Continue?"
        }
        return "Conduit will read past Health data for the selected range and queue it for upload.\(sensitive) \(keepOpen) Continue?"
    }
}

/// "Choose" under Import History's Data types: the enabled types, grouped as
/// in Settings, each one a checkmark row.
private struct ImportTypeChooserView: View {
    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        List {
            ForEach(HealthCategory.allCases, id: \.self) { category in
                let types = HealthTypeRegistry.shared.types(in: category)
                    .filter { viewModel.enabledTypeIDs.contains($0.identifier) }
                if !types.isEmpty {
                    Section(category.rawValue) {
                        ForEach(types) { type in
                            let isChosen = viewModel.importChosenTypeIDs.contains(type.identifier)
                            Button {
                                viewModel.toggleImportType(type.identifier)
                            } label: {
                                HStack {
                                    Text(type.displayName).foregroundStyle(.primary)
                                    Spacer()
                                    if isChosen {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    }
                                }
                            }
                            .accessibilityLabel(type.displayName)
                            .accessibilityAddTraits(isChosen ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .navigationTitle("Choose Data Types")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Licenses

private struct LicensesView: View {
    var body: some View {
        List {
            Section("GRDB.swift") {
                Text("Copyright (c) Gwendal Roué\nMIT License")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Swift Protobuf") {
                Text("Copyright (c) Apple Inc.\nApache 2.0 License")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Licenses")
    }
}

// MARK: - Activity share sheet

private struct ActivityView: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

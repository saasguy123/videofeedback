import AppKit
import SwiftUI
import VideofeedbackCore

struct LauncherView: View {
    @ObservedObject var controller: AppController

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
                .background(Color.white.opacity(0.08))

            if let errorMessage = controller.errorMessage {
                errorBanner(errorMessage)
            } else if !controller.hasScreenPermission && controller.activeTab == .record {
                screenPermissionBanner
            }

            Group {
                switch controller.activeTab {
                case .record:
                    recordTab
                case .recordings:
                    recordingsTab
                case .settings:
                    settingsTab
                }
            }
            .padding(14)
        }
        .frame(width: 376)
        .background(
            VisualEffectBackground(material: .hudWindow, blendingMode: .behindWindow, cornerRadius: 16)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .preferredColorScheme(.dark)
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "record.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.30, blue: 0.32))
                Text("Videofeedback")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Spacer(minLength: 4)

            // Compact segmented tab strip
            HStack(spacing: 2) {
                ForEach(LauncherTab.allCases) { tab in
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            controller.activeTab = tab
                        }
                        if tab == .recordings {
                            controller.refreshSessions()
                        } else if tab == .settings {
                            controller.refreshPermissions()
                            Task { await controller.refreshSTTAvailability() }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(tab.title)
                                .font(.system(size: 11, weight: controller.activeTab == tab ? .semibold : .medium))
                            if tab == .recordings && !controller.sessions.isEmpty {
                                Text("\(controller.sessions.count)")
                                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.white.opacity(controller.activeTab == tab ? 0.22 : 0.12))
                                    .clipShape(Capsule())
                            }
                        }
                        .foregroundStyle(controller.activeTab == tab ? .white : .white.opacity(0.62))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            controller.activeTab == tab
                                ? Color.white.opacity(0.16)
                                : Color.clear
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.black.opacity(0.28))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Button {
                controller.hideLauncher()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Hide to menu bar")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - Banners

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                controller.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.16))
    }

    private var screenPermissionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 12))
                .foregroundStyle(.yellow)
            Text("Screen Recording permission needed")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
            Spacer()
            Button("Grant") {
                controller.requestScreenRecordingPermission()
            }
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.yellow.opacity(0.24))
            .foregroundStyle(.yellow)
            .clipShape(Capsule())
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.yellow.opacity(0.10))
    }

    // MARK: - Record Tab

    private var recordTab: some View {
        VStack(spacing: 12) {
            // 3 Capture Mode Cards
            HStack(spacing: 8) {
                captureModeCard(mode: .fullDisplay, icon: "display", label: "Display")
                captureModeCard(mode: .window, icon: "macwindow", label: "Window")
                captureModeCard(mode: .area, icon: "rectangle.dashed", label: "Area")
            }

            // Contextual target details
            modeDetailSection

            // Audio section (Mic + live level meter + optional System Audio)
            audioSection

            // Countdown + Primary Record button
            HStack(spacing: 10) {
                countdownPicker

                Button {
                    controller.startRecordingFlow()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "record.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Record")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer(minLength: 2)
                        Text(controller.formattedShortcut)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.24))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .frame(maxWidth: .infinity)
                    .background(
                        LinearGradient(
                            colors: [
                                Color(red: 0.94, green: 0.24, blue: 0.28),
                                Color(red: 0.80, green: 0.16, blue: 0.22),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.phase != .idle || controller.isStartingRecording)
            }
        }
    }

    private func captureModeCard(mode: CaptureMode, icon: String, label: String) -> some View {
        let isSelected = controller.captureMode == mode
        return Button {
            controller.selectCaptureMode(mode)
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                Text(label)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
            }
            .foregroundStyle(isSelected ? .white : .white.opacity(0.68))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                isSelected
                    ? Color.cyan.opacity(0.20)
                    : Color.white.opacity(0.05)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.cyan.opacity(0.65) : Color.white.opacity(0.08),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var modeDetailSection: some View {
        switch controller.captureMode {
        case .fullDisplay:
            displayDetailRow
        case .window:
            windowDetailSection
        case .area:
            areaDetailRow
        }
    }

    private var displayDetailRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "display")
                .font(.system(size: 12))
                .foregroundStyle(.cyan)
                .frame(width: 18)

            if controller.displays.count > 1 {
                Picker("Display", selection: Binding(
                    get: { controller.selectedDisplayID ?? controller.displays.first?.displayID ?? 0 },
                    set: { controller.selectedDisplayID = $0 }
                )) {
                    ForEach(controller.displays) { display in
                        Text("\(display.name) (\(Int(display.frame.width))×\(Int(display.frame.height)))")
                            .tag(display.displayID)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
            } else if let display = controller.displays.first {
                Text(display.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                Spacer()
                Text("\(Int(display.frame.width)) × \(Int(display.frame.height))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
            } else {
                Text("Primary Display")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
        )
    }

    private var windowDetailSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "macwindow")
                    .font(.system(size: 13))
                    .foregroundStyle(.cyan)
                    .frame(width: 18)

                if let win = controller.selectedWindow {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(win.appName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(win.title.isEmpty ? "\(Int(win.frame.width)) × \(Int(win.frame.height))" : win.title)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                } else {
                    Text("No window selected")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.6))
                }

                Spacer(minLength: 4)

                Button(controller.selectedWindow == nil ? "Pick Window" : "Repick") {
                    controller.beginWindowSelection()
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.cyan)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.cyan.opacity(0.16))
                .clipShape(Capsule())
                .buttonStyle(.plain)
            }

            Divider()
                .background(Color.white.opacity(0.07))

            // Visible Focus Mode toggle right in the mini window!
            HStack(spacing: 8) {
                Image(systemName: controller.focusWindowOnly ? "viewfinder.circle.fill" : "macwindow.on.rectangle")
                    .font(.system(size: 12))
                    .foregroundStyle(controller.focusWindowOnly ? .cyan : .white.opacity(0.6))
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Focus Mode (Isolate window)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                    Text(
                        controller.focusWindowOnly
                            ? "Window only — hides overlapping popups & menus"
                            : "Default — follows window & captures popups/menus"
                    )
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.52))
                }

                Spacer(minLength: 4)

                Toggle("", isOn: Binding(
                    get: { controller.focusWindowOnly },
                    set: { controller.setFocusWindowOnly($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
        )
    }

    private var areaDetailRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.dashed")
                .font(.system(size: 13))
                .foregroundStyle(.cyan)
                .frame(width: 18)

            if let rect = controller.selectedAreaRect {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(Int(rect.width)) × \(Int(rect.height)) pt")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                    Text("Origin (\(Int(rect.x)), \(Int(rect.y)))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }
            } else {
                Text("Drag to choose a screen region")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
            }

            Spacer(minLength: 4)

            Button(controller.selectedAreaRect == nil ? "Select Area" : "Reselect") {
                controller.beginAreaSelection()
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.cyan)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.cyan.opacity(0.16))
            .clipShape(Capsule())
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
        )
    }

    // MARK: - Audio Controls + Live Mic Level Meter

    private var audioSection: some View {
        VStack(spacing: 8) {
            // Mic row with mute toggle, selector, and live animated level bar
            HStack(spacing: 8) {
                Button {
                    controller.toggleMicrophone()
                } label: {
                    Image(systemName: controller.isMicrophoneEnabled ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(
                            controller.isMicrophoneEnabled
                                ? (controller.hasMicPermission ? Color.green : Color.orange)
                                : Color.white.opacity(0.45)
                        )
                        .frame(width: 24, height: 24)
                        .background(
                            controller.isMicrophoneEnabled
                                ? Color.green.opacity(0.14)
                                : Color.white.opacity(0.06)
                        )
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(controller.isMicrophoneEnabled ? "Mute microphone" : "Enable microphone")

                if controller.microphones.isEmpty {
                    Text(controller.isMicrophoneEnabled ? "System Default Mic" : "Microphone Muted")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(controller.isMicrophoneEnabled ? .white.opacity(0.88) : .white.opacity(0.45))
                        .lineLimit(1)
                } else {
                    Picker("Microphone", selection: Binding(
                        get: { controller.selectedMicrophoneID ?? controller.microphones.first?.id ?? "" },
                        set: { controller.selectMicrophone($0) }
                    )) {
                        ForEach(controller.microphones) { mic in
                            Text(mic.name).tag(mic.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .disabled(!controller.isMicrophoneEnabled)
                    .opacity(controller.isMicrophoneEnabled ? 1.0 : 0.45)
                }

                Spacer(minLength: 4)

                if controller.isMicrophoneEnabled && !controller.hasMicPermission {
                    Button("Allow Mic") {
                        controller.requestMicrophonePermission()
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.16))
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
                } else {
                    MicLevelMeterView(
                        level: controller.micLevel,
                        isEnabled: controller.isMicrophoneEnabled && controller.hasMicPermission
                    )
                }
            }

            Divider()
                .background(Color.white.opacity(0.07))

            // Optional System Audio row (off by default)
            HStack(spacing: 8) {
                Image(systemName: controller.captureSystemAudio ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(controller.captureSystemAudio ? .cyan : .white.opacity(0.5))
                    .frame(width: 24)

                Text("System Audio")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))

                Spacer()

                Toggle("", isOn: Binding(
                    get: { controller.captureSystemAudio },
                    set: { controller.setSystemAudioEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
        )
    }

    private var countdownPicker: some View {
        HStack(spacing: 2) {
            ForEach(CountdownDuration.allCases) { duration in
                let isSelected = controller.settings.countdown == duration
                Button {
                    controller.setCountdown(duration)
                } label: {
                    Text(duration == .off ? "0s" : duration.label)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(isSelected ? .white : .white.opacity(0.55))
                        .frame(width: 30, height: 30)
                        .background(isSelected ? Color.white.opacity(0.18) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Countdown: \(duration.label)")
            }
        }
        .padding(3)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Recordings Tab

    private var recordingsTab: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Recent Recordings")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Spacer()
                Button {
                    controller.openRecordingsRootFolder()
                } label: {
                    Label("Open Folder", systemImage: "folder")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
            }

            if controller.sessions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 24))
                        .foregroundStyle(.white.opacity(0.32))
                    Text("No recordings yet")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                    Text("Press \(controller.formattedShortcut) or click Record. Stopping automatically copies an AI-ready summary to your clipboard.")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 34)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(controller.sessions) { session in
                            sessionRow(session)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 300)
            }

            HStack {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10))
                Text(controller.settings.retentionDays > 0
                    ? "Auto-clean > \(controller.settings.retentionDays)d"
                    : "Auto-clean off")
                    .font(.system(size: 10.5))
                Spacer()
                Text(controller.sessionStore.rootDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(.white.opacity(0.45))
        }
    }

    private func sessionRow(_ session: SessionSummary) -> some View {
        let isCopied = controller.copiedSessionID == session.id

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(session.targetApp ?? session.captureMode.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(TimeFormatter.mmss(session.durationSeconds))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Capsule())

                Text("\(session.frameCount)f")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.cyan.opacity(0.9))

                Spacer(minLength: 4)

                Text(Self.sessionDateFormatter.string(from: session.createdAt))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.48))
            }

            let snippet = session.transcriptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            Text(snippet.isEmpty ? "No speech transcript" : snippet)
                .font(.system(size: 11))
                .italic(snippet.isEmpty)
                .foregroundStyle(snippet.isEmpty ? .white.opacity(0.38) : .white.opacity(0.74))
                .lineLimit(2)

            HStack(spacing: 6) {
                Button {
                    controller.copyForAI(session)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.clipboard")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(isCopied ? "Copied!" : "Copy for AI")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(isCopied ? .green : .white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(isCopied ? Color.green.opacity(0.18) : Color.cyan.opacity(0.22))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    controller.openSessionFolder(session)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 10.5))
                        Text("Folder")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.78))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    controller.deleteSession(session)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.48))
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Delete recording")
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Settings Tab

    private var settingsTab: some View {
        ScrollView {
            VStack(spacing: 12) {
                // Local STT Backend Selector
                settingsCard(title: "Local Speech-to-Text") {
                    VStack(spacing: 6) {
                        ForEach(STTBackend.allCases) { backend in
                            let isSelected = controller.settings.sttBackend == backend
                            let isAvailable = controller.sttAvailability[backend]
                            Button {
                                controller.setSTTBackend(backend)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                        .font(.system(size: 12))
                                        .foregroundStyle(isSelected ? .cyan : .white.opacity(0.4))

                                    Text(backend.displayName)
                                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .lineLimit(1)

                                    Spacer(minLength: 4)

                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(availabilityColor(isAvailable))
                                            .frame(width: 7, height: 7)
                                        Text(availabilityLabel(isAvailable))
                                            .font(.system(size: 10))
                                            .foregroundStyle(.white.opacity(0.55))
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(isSelected ? Color.cyan.opacity(0.12) : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Recording Defaults
                settingsCard(title: "Capture & Cleanup") {
                    VStack(spacing: 9) {
                        HStack {
                            Text("Countdown")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                            Spacer()
                            countdownPicker
                        }

                        Divider().background(Color.white.opacity(0.07))

                        HStack {
                            Text("Auto-clean recordings")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                            Spacer()
                            Picker("Retention", selection: Binding(
                                get: { controller.settings.retentionDays },
                                set: { controller.setRetentionDays($0) }
                            )) {
                                Text("7 days").tag(7)
                                Text("14 days").tag(14)
                                Text("30 days").tag(30)
                                Text("90 days").tag(90)
                                Text("Off").tag(0)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .controlSize(.small)
                        }

                        Divider().background(Color.white.opacity(0.07))

                        HStack {
                            Text("Global Shortcut")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                            Spacer()
                            Button {
                                if controller.isRecordingShortcut {
                                    controller.stopShortcutRecording()
                                    controller.registerGlobalShortcut()
                                } else {
                                    controller.startShortcutRecording()
                                }
                            } label: {
                                Text(controller.isRecordingShortcut ? "Press keys…" : controller.formattedShortcut)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(controller.isRecordingShortcut ? .cyan : .white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        controller.isRecordingShortcut
                                            ? Color.cyan.opacity(0.20)
                                            : Color.white.opacity(0.10)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            if controller.settings.globalShortcutKeyCode != ShortcutFormatter.defaultKeyCode
                                || controller.settings.globalShortcutModifiers != ShortcutFormatter.defaultModifiers {
                                Button("Reset") {
                                    controller.resetGlobalShortcutToDefault()
                                }
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.6))
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // Permissions
                settingsCard(title: "macOS Permissions") {
                    VStack(spacing: 8) {
                        permissionRow(
                            title: "Screen Recording",
                            subtitle: "Required for video and UI frame capture",
                            granted: controller.hasScreenPermission,
                            actionTitle: "Open Settings"
                        ) {
                            controller.requestScreenRecordingPermission()
                        }

                        Divider().background(Color.white.opacity(0.07))

                        permissionRow(
                            title: "Microphone",
                            subtitle: "Required for live voice narration & transcript",
                            granted: controller.hasMicPermission,
                            actionTitle: "Allow"
                        ) {
                            controller.requestMicrophonePermission()
                        }

                        Divider().background(Color.white.opacity(0.07))

                        permissionRow(
                            title: "Accessibility (Optional)",
                            subtitle: "Optional: adds clicked UI element names & browser URLs",
                            granted: controller.hasAccessibilityPermission,
                            actionTitle: "Open Settings",
                            isOptional: true
                        ) {
                            controller.requestAccessibilityPermission()
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxHeight: 350)
    }

    private func settingsCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.48))
            content()
        }
        .padding(10)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
        )
    }

    private func permissionRow(
        title: String,
        subtitle: String,
        granted: Bool,
        actionTitle: String,
        isOptional: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : (isOptional ? "circle.dashed" : "exclamationmark.circle.fill"))
                .font(.system(size: 13))
                .foregroundStyle(granted ? .green : (isOptional ? .white.opacity(0.45) : .orange))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.52))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            if granted {
                Text("Enabled")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.green.opacity(0.9))
            } else {
                Button(actionTitle, action: action)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isOptional ? .white.opacity(0.85) : .orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(isOptional ? Color.white.opacity(0.10) : Color.orange.opacity(0.18))
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
            }
        }
    }

    private func availabilityColor(_ available: Bool?) -> Color {
        switch available {
        case true: return .green
        case false: return .orange
        case nil: return .gray.opacity(0.6)
        }
    }

    private func availabilityLabel(_ available: Bool?) -> String {
        switch available {
        case true: return "Ready"
        case false: return "Unavailable"
        case nil: return "Checking…"
        }
    }

    private static let sessionDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        df.doesRelativeDateFormatting = true
        return df
    }()
}

// MARK: - Live Microphone Level Indicator

struct MicLevelMeterView: View {
    let level: Float
    let isEnabled: Bool

    private let barCount = 10

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<barCount, id: \.self) { index in
                let threshold = Float(index + 1) / Float(barCount)
                // Boost quiet speech curves gently so normal talking clearly animates bars.
                let boosted = min(1.0, pow(max(0.0, level), 0.55) * 1.15)
                let lit = isEnabled && boosted >= threshold * 0.85

                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(barColor(index: index, lit: lit))
                    .frame(width: 3, height: barHeight(index: index))
                    .animation(.easeOut(duration: 0.08), value: lit)
            }
        }
        .frame(height: 16)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.black.opacity(0.25))
        .clipShape(Capsule())
        .accessibilityLabel("Microphone input level")
    }

    private func barHeight(index: Int) -> CGFloat {
        let base: CGFloat = 5
        let step: CGFloat = 0.9
        return base + CGFloat(index) * step
    }

    private func barColor(index: Int, lit: Bool) -> Color {
        guard lit else {
            return Color.white.opacity(isEnabled ? 0.14 : 0.07)
        }
        if index >= 8 {
            return Color(red: 1.0, green: 0.36, blue: 0.34)
        } else if index >= 6 {
            return Color.yellow
        } else {
            return Color.green
        }
    }
}

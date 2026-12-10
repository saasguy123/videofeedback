import SwiftUI
import VideofeedbackCore

// MARK: - Floating Recording Pill (Invisible in Recordings)

struct RecordingPillView: View {
    @ObservedObject var controller: AppController
    @State private var pulseOpacity: Double = 1.0

    var body: some View {
        HStack(spacing: 10) {
            if controller.phase == .finalizing {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text("Finalizing & copying for AI…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
            } else {
                // Status dot + live MM:SS timer
                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.phase == .paused ? Color.orange : Color(red: 1.0, green: 0.27, blue: 0.29))
                        .frame(width: 9, height: 9)
                        .opacity(controller.phase == .recording ? pulseOpacity : 1.0)
                        .shadow(
                            color: (controller.phase == .paused ? Color.orange : Color.red).opacity(0.65),
                            radius: 4
                        )

                    Text(TimeFormatter.mmss(controller.elapsedSeconds))
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .monospacedDigit()
                }

                // Subtle live mic + still count badges
                HStack(spacing: 6) {
                    Image(systemName: controller.isMicrophoneEnabled && controller.hasMicPermission ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(
                            controller.isMicrophoneEnabled && controller.hasMicPermission
                                ? (controller.phase == .paused ? .white.opacity(0.45) : .green)
                                : .white.opacity(0.35)
                        )

                    HStack(spacing: 3) {
                        Image(systemName: "photo.stack")
                            .font(.system(size: 10))
                        Text("\(controller.capturedStillsCount)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    }
                    .foregroundStyle(.white.opacity(0.72))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Capsule())
                    .help("Key UI stills captured live")
                }

                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 1, height: 18)

                // Pause / Resume
                Button {
                    controller.togglePauseResume()
                } label: {
                    Image(systemName: controller.phase == .paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(
                            controller.phase == .paused
                                ? Color.orange.opacity(0.30)
                                : Color.white.opacity(0.12)
                        )
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(controller.phase == .paused ? "Resume recording" : "Pause recording")

                // Stop (Primary red action -> instant finalize + clipboard copy)
                Button {
                    controller.stopRecording()
                } label: {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(.white)
                            .frame(width: 8, height: 8)
                        Text("Stop")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Color(red: 0.92, green: 0.22, blue: 0.26))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Stop & copy for AI (\(controller.formattedShortcut))")

                // Discard
                Button {
                    controller.discardRecording()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.07))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Discard recording")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            VisualEffectBackground(material: .hudWindow, blendingMode: .behindWindow, cornerRadius: 24)
        )
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .preferredColorScheme(.dark)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                pulseOpacity = 0.30
            }
        }
    }
}

// MARK: - 3-2-1 Countdown HUD (Invisible in Recordings)

struct CountdownHUDView: View {
    @ObservedObject var controller: AppController

    private var remaining: Int {
        if case .countdown(let seconds) = controller.phase {
            return seconds
        }
        return 0
    }

    var body: some View {
        VStack(spacing: 6) {
            Text("\(max(remaining, 1))")
                .font(.system(size: 64, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.2), value: remaining)

            Text("Esc to cancel")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.58))
        }
        .frame(width: 146, height: 146)
        .background(
            VisualEffectBackground(material: .hudWindow, blendingMode: .behindWindow, cornerRadius: 28)
        )
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1.2)
        )
        .preferredColorScheme(.dark)
    }
}

// MARK: - Non-Blocking Copy Confirmation Toast (Invisible in Recordings)

struct ToastHUDView: View {
    let banner: ToastBanner
    let onOpenFolder: () -> Void
    let onOpenRecordings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(banner.isError ? .orange : .green)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(banner.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                if let subtitle = banner.subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.70))
                        .lineLimit(1)
                }
            }

            if banner.folderPath != nil {
                Button("Folder") {
                    onOpenFolder()
                    onDismiss()
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.cyan)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.cyan.opacity(0.16))
                .clipShape(Capsule())
                .buttonStyle(.plain)

                Button("History") {
                    onOpenRecordings()
                    onDismiss()
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.10))
                .clipShape(Capsule())
                .buttonStyle(.plain)
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            VisualEffectBackground(material: .hudWindow, blendingMode: .behindWindow, cornerRadius: 14)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .preferredColorScheme(.dark)
    }
}

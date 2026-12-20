import SwiftUI
import AppKit
import Carbon
import Darwin
import Speech
import AVFoundation

let mint = Color(red:0.46,green:0.86,blue:1.0)

/// Native macOS frosted vibrancy backdrop for the expanded glass drawer and floating status pill.
struct GlassBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let appearance: NSAppearance.Name?
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        if let appearance {v.appearance = NSAppearance(named: appearance)}
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        if let appearance {nsView.appearance = NSAppearance(named: appearance)}
    }
}

struct Palette: View {
    @ObservedObject var s: Session
    @ObservedObject var camera: CameraController
    @FocusState private var active: Bool
    @State private var hoveringOrb = false
    @State private var didDrag = false
    let toggleExpanded: () -> Void
    let collapse: () -> Void
    let dragWindow: (Bool) -> Void
    let resize: (CGSize) -> Void

    private var orbState: OrbVisualState {
        if s.channel != nil || !s.approval.isEmpty || (s.hasPausedGoal && !s.busy) {return .attention}
        if camera.isOpen {return .acting}
        if s.handsFree && !s.busy {return .listening}
        if s.busy {return s.goal != nil ? .thinking : .acting}
        return .idle
    }

    private var pillLabel: String? {
        if s.toastVisible && !s.busy && s.verificationState == .needsAttention {
            return String(s.status.prefix(44))
        }
        if s.hasPausedGoal && !s.busy {
            return "Paused · Say continue"
        }
        if s.handsFree {
            if s.speaking {return "Speaking"}
            if !s.heard.isEmpty {return String(s.heard.prefix(38))}
            if s.busy {return s.listening ? "Thinking" : "Working"}
            return "Listening"
        }
        if s.busy {
            if let note = s.goal?.note, !note.isEmpty {return String(note.prefix(38))}
            if s.quietActions, let g = s.goal {
                return g.actionsCompleted > 0 ? "Working · Step \(g.actionsCompleted)" : "Working"
            }
            return String(s.status.prefix(38))
        }
        if s.toastVisible && !s.status.isEmpty && s.status != "Ready." && s.status != "Describe a task or ask about this window." {
            return String(s.status.prefix(44))
        }
        if hoveringOrb {
            return s.trusted ? "Blueski · Click to open" : "Enable Accessibility"
        }
        return nil
    }

    private var showPillStop: Bool {
        s.handsFree || s.busy
    }

    func chip(_ title: String, _ icon: String, _ cmd: String) -> some View {
        Button {s.submit(cmd)} label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10).frame(height: 28)
            .background(.white.opacity(0.08), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.08), lineWidth: 0.75))
        }
    }

    var body: some View {
        Color.clear
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    // 1. Signature floating Blueski Logo Orb — ALWAYS centered at the top anchor.
                    // Click to expand/collapse features; drag to reposition anywhere on screen.
                    Button {
                        guard !didDrag else {return}
                        toggleExpanded()
                    } label: {
                        BlueskiOrbView(size: s.expanded ? 46 : 54, state: orbState, trusted: s.trusted, micLevel: s.handsFree ? s.micLevel : 0, submitPulseID: s.submitPulseID)
                            .scaleEffect(hoveringOrb && !s.expanded ? 1.06 : 1.0)
                            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: hoveringOrb)
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { _ in
                                didDrag = true
                                dragWindow(true)
                            }
                            .onEnded { _ in
                                dragWindow(false)
                                DispatchQueue.main.async {didDrag = false}
                            }
                    )
                    .padding(.top, 4)
                    .onHover { hoveringOrb = $0 }
                    .help(s.expanded ? "Shrink Blueski to logo" : "Click to open Blueski · ⌥ Space")

            // 2. Live Camera Vision HUD Card (Skydive-style live mirrored viewfinder below the orb)
            if let task = camera.liveTask {
                LivePanel(camera:camera,task:task) {s.stop("Live task ended.")}
            } else if camera.isOpen {
                VStack(spacing: 10) {
                    ZStack(alignment: .topLeading) {
                        CameraPreviewView(session: camera.captureSession)
                            .frame(width: 310, height: 194)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(mint.opacity(0.65), lineWidth: 1.5))

                        HStack(spacing: 6) {
                            Circle().fill(Color.red).frame(width: 7, height: 7)
                            Text(camera.countdown > 0 ? "CAPTURING IN \(camera.countdown)s" : "LIVE CAMERA")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(.black.opacity(0.58), in: Capsule())
                        .padding(10)
                    }

                    Text(camera.statusText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        if camera.capturePending {
                            Button {camera.snapNow()} label: {
                                Label("Capture now", systemImage: "camera.shutter.button.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 14).padding(.vertical, 7)
                                    .background(mint, in: Capsule())
                            }
                            Button {s.stop("Camera cancelled.")} label: {
                                Text("Cancel")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.8))
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(.white.opacity(0.1), in: Capsule())
                            }
                        } else {
                            Button {
                                guard !s.busy, s.pending == nil, s.channel == nil else {return}
                                if let frame = camera.snapshotCurrentFrame() {
                                    camera.close()
                                    s.beginCameraGoal("Read and execute the tasks written in what I am holding.", existingImage: frame)
                                }
                            } label: {
                                Label("Read & Execute", systemImage: "sparkles")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(mint, in: Capsule())
                            }
                            .disabled(s.busy || s.pending != nil || s.channel != nil)
                            Button {
                                do {
                                    let res = try camera.saveCurrentPhoto()
                                    s.status = res.summary
                                    s.flashToast(duration: 2.8)
                                } catch {
                                    s.status = error.localizedDescription
                                    s.flashToast(duration: 2.5)
                                }
                            } label: {
                                Label("Save Photo", systemImage: "photo")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 11).padding(.vertical, 7)
                                    .background(.white.opacity(0.12), in: Capsule())
                            }
                            Button {camera.close(); s.status = "Camera closed."} label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.8))
                                    .frame(width: 28, height: 28)
                                    .background(.white.opacity(0.1), in: Circle())
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(14)
                .frame(width: 338)
                .background(
                    ZStack {
                        GlassBackdrop(material: .hudWindow, appearance: .darkAqua)
                        LinearGradient(
                            colors: [Color(red: 0.05, green: 0.14, blue: 0.27).opacity(0.84), Color(red: 0.025, green: 0.055, blue: 0.11).opacity(0.92)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                )
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.38), radius: 22, y: 10)
                .preferredColorScheme(.dark)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
            } else if !s.expanded {
            // 3. Shrunk HUD pill (matches Skydive's sleek translucent `Listening [■]` pill below the orb)
                if let label = pillLabel {
                    HStack(spacing: 8) {
                        if s.handsFree && !s.busy {
                            HStack(spacing: 2) {
                                ForEach(0..<4, id: \.self) { idx in
                                    let shape:[Double] = [0.55, 1.0, 0.82, 0.48]
                                    let h = 4.0 + max(0.08, s.micLevel * shape[idx]) * 11.0
                                    Capsule()
                                        .fill(Color(red: 0.08, green: 0.48, blue: 0.94))
                                        .frame(width: 2.5, height: h)
                                }
                            }
                            .frame(height: 16)
                            .animation(.easeOut(duration: 0.08), value: s.micLevel)
                        }
                        Text(label)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color(red: 0.12, green: 0.14, blue: 0.18))
                            .lineLimit(1)
                        if showPillStop {
                            Button {s.stop("Stopped.")} label: {
                                ZStack {
                                    Circle()
                                        .fill(Color(red: 0.14, green: 0.16, blue: 0.22))
                                        .frame(width: 20, height: 20)
                                    RoundedRectangle(cornerRadius: 2.2)
                                        .fill(Color.white)
                                        .frame(width: 7.5, height: 7.5)
                                }
                            }
                            .buttonStyle(.plain)
                            .help("Stop (Esc or ⌥ Space)")
                        } else if s.hasPausedGoal && !s.busy {
                            HStack(spacing: 4) {
                                Button {s.resumePausedGoal()} label: {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 20, height: 20)
                                        .background(Color(red: 0.08, green: 0.48, blue: 0.94), in: Circle())
                                }
                                .buttonStyle(.plain)
                                .help("Resume paused task")
                                Button {s.clearPausedGoal(); s.status = "Paused task cancelled."} label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 20, height: 20)
                                        .background(Color(red: 0.14, green: 0.16, blue: 0.22), in: Circle())
                                }
                                .buttonStyle(.plain)
                                .help("Cancel paused task")
                            }
                        } else if !s.trusted && hoveringOrb {
                            Button {s.requestPermission()} label: {
                                Image(systemName: "arrow.up.right.circle.fill")
                                    .font(.system(size: 15))
                                    .foregroundStyle(Color(red: 0.08, green: 0.45, blue: 0.92))
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.leading, 13)
                    .padding(.trailing, (showPillStop || (s.hasPausedGoal && !s.busy)) ? 6 : 13)
                    .frame(height: 30)
                    .background(
                        ZStack {
                            GlassBackdrop(material: .popover, appearance: .aqua)
                            Color.white.opacity(0.62)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    )
                    .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(Color.white.opacity(0.75), lineWidth: 0.9))
                    .shadow(color: Color.black.opacity(0.18), radius: 10, y: 4)
                    .onTapGesture {
                        if !showPillStop {toggleExpanded()}
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .top)))
                }
            }

            // 4. Expanded Frosted-Glass Feature Drawer (unfurls cleanly below the Blueski logo orb)
            if (s.channel != nil) || (s.expanded && !camera.isOpen && camera.liveTask == nil) {
                VStack(alignment: .leading, spacing: 13) {
                    // Header strip
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Circle().fill(s.trusted ? mint : Color.orange).frame(width: 7, height: 7)
                                .help(s.trusted ? "Accessibility enabled" : "Desktop control needs Accessibility")
                            Text(s.activeHost.isEmpty ? s.name : s.name + " · " + s.activeHost)
                                .lineLimit(1)
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.white.opacity(0.08), in: Capsule())

                        Spacer()

                        Button {s.settingsOpen.toggle(); s.help = false} label: {
                            Image(systemName: "slider.horizontal.3").font(.system(size: 13, weight: .medium))
                                .foregroundStyle(s.settingsOpen ? mint : .white.opacity(0.85))
                                .frame(width: 26, height: 26)
                                .background(s.settingsOpen ? mint.opacity(0.18) : .white.opacity(0.06), in: Circle())
                                .overlay(Circle().strokeBorder(s.settingsOpen ? mint.opacity(0.55) : .clear, lineWidth: 0.75))
                        }.help("Settings").disabled(s.busy || s.handsFree || s.pending != nil || s.channel != nil)

                        Button {s.help.toggle(); if s.help {s.forget(); s.clear()}} label: {
                            Image(systemName: "questionmark").font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(s.help ? mint : .white.opacity(0.85))
                                .frame(width: 26, height: 26)
                                .background(s.help ? mint.opacity(0.18) : .white.opacity(0.06), in: Circle())
                        }.help("Command guide").disabled(s.settingsOpen || s.channel != nil)

                        Button(action: collapse) {
                            Image(systemName: "chevron.up").font(.system(size: 12, weight: .semibold))
                                .frame(width: 26, height: 26).background(.white.opacity(0.06), in: Circle())
                        }.help("Shrink to Blueski logo")
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { _ in dragWindow(true) }
                            .onEnded { _ in dragWindow(false) }
                    )

                    if let channel = s.channel {
                        Text("Agent request · " + channel.request.client).font(.headline)
                        Text("Target: " + s.name + " · Client name unverified").font(.caption).foregroundStyle(.orange)
                        ScrollView {
                            Text(channel.request.description ?? "").frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }.frame(height: 92)
                        HStack {
                            Button("Decline") {s.declineAgent()}.keyboardShortcut(.cancelAction)
                            Spacer()
                            Button("Allow once") {s.allowAgent()}
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(mint, in: Capsule()).foregroundStyle(.black).font(.system(size: 12.5, weight: .semibold))
                        }
                    } else if s.settingsOpen {
                        Connections(s: s, config: s.provider)
                    } else {
                        if let goal = s.goal {
                            HStack(spacing: 6) {
                                Image(systemName: "sparkles").foregroundStyle(mint)
                                Text(goal.note.isEmpty ? goal.request : goal.note).lineLimit(2)
                                Spacer()
                                if !goal.history.isEmpty {Text("Step \(goal.history.count)").foregroundStyle(.secondary)}
                            }.font(.system(size: 12, weight: .medium))
                        }

                        if s.approval.isEmpty {
                            // Command input + Voice mic orb button
                            HStack(spacing: 10) {
                                if s.handsFree {
                                    Image(systemName: "waveform").foregroundStyle(mint)
                                    Text(s.speaking ? "Speaking…" : s.heard.isEmpty ? (s.busy ? "Working…" : "Listening…") : s.heard)
                                        .font(.system(size: 16)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    TextField("Ask Blueski anything…", text: $s.text)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 16.5))
                                        .focused($active)
                                        .onSubmit {s.submit(s.text)}
                                        .disabled(s.busy)
                                }
                                if s.busy {
                                    Button {s.stop()} label: {
                                        Image(systemName: "stop.circle.fill").font(.system(size: 26)).foregroundStyle(.orange)
                                    }.help("Stop")
                                } else {
                                    if !s.text.isEmpty && !s.handsFree {
                                        Button {s.submit(s.text)} label: {
                                            Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)).foregroundStyle(mint)
                                        }.help("Run command")
                                    }
                                    Button {s.microphone()} label: {
                                        Image(systemName: s.handsFree ? "stop.fill" : "mic.fill")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.black)
                                            .frame(width: 32, height: 32)
                                            .background(s.handsFree ? Color.orange : mint, in: Circle())
                                    }.help(s.handsFree ? "Stop listening" : "Talk hands-free (shrinks to orb)")
                                }
                            }
                            .padding(.horizontal, 14).frame(height: 48)
                            .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 15))
                            .overlay(RoundedRectangle(cornerRadius: 15).stroke(mint.opacity(active ? 0.50 : 0.16), lineWidth: 1))

                            Text(s.status)
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.75))
                                .fixedSize(horizontal: false, vertical: true)

                            if !s.busy || s.speaking {
                                if s.needsScreen {
                                    Button("Allow Screen Recording for Vision & fast OCR ↗") {
                                        if !CGRequestScreenCaptureAccess() {
                                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                                        }
                                    }.font(.system(size: 12, weight: .medium)).foregroundStyle(mint)
                                }
                                if !s.output.isEmpty {
                                    HStack {
                                        Text(s.outputTitle).font(.system(size: 10, weight: .bold)).foregroundStyle(mint)
                                        Spacer()
                                        Button("Copy") {NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s.output, forType: .string)}.font(.caption)
                                        Button("Clear") {s.forget(); s.status = "Output cleared."}.font(.caption)
                                    }
                                    ScrollView {
                                        Text(s.output).textSelection(.enabled).font(.system(size: 13.5)).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
                                    }.frame(height: 132).padding(10).background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                                }
                                if !s.trusted && s.output.isEmpty && !s.needsScreen {
                                    Button {s.requestPermission()} label: {
                                        Label("Enable Accessibility to control apps ↗", systemImage: "hand.raised")
                                            .font(.system(size: 12, weight: .medium)).foregroundStyle(mint)
                                    }
                                }
                                if !s.controls.isEmpty {
                                    ScrollView {
                                        VStack(spacing: 5) {
                                            ForEach(s.controls.indices, id: \.self) { i in
                                                Button {s.submit("click " + String(i + 1))} label: {
                                                    HStack {
                                                        Text(String(i + 1)).monospacedDigit().foregroundStyle(mint).frame(width: 24)
                                                        Text(s.controls[i].label).lineLimit(1); Spacer()
                                                        Text("(\(s.controls[i].normX),\(s.controls[i].normY))").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                                    }.padding(7).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                                                }
                                            }
                                        }
                                    }.frame(height: min(142, CGFloat(s.controls.count) * 36))
                                    Button("Clear labels") {s.clear(); s.status = "Labels cleared."}.font(.caption)
                                } else if s.hasPausedGoal && !s.busy {
                                    HStack(spacing: 7) {
                                        Button { s.resumePausedGoal() } label: {
                                            Label("Resume paused task", systemImage: "play.fill")
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.orange)
                                        .controlSize(.small)

                                        Button("Discard") {
                                            s.clearPausedGoal()
                                            s.status = "Paused task discarded."
                                        }
                                        .buttonStyle(.plain)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        Spacer(minLength: 0)
                                    }
                                } else if !s.handsFree {
                                    HStack(spacing: 7) {
                                        chip("Screenshot", "camera.viewfinder", "take a screenshot")
                                        chip("Camera", "video.fill", "open camera")
                                        chip("Controls", "number", "show controls")
                                        if s.provider.ready {
                                            chip("Summarize", "sparkles", "summarize")
                                        } else {chip("Read", "text.viewfinder", "read window")}
                                        Spacer(minLength: 0)
                                    }
                                }
                            }
                            if s.help && !s.busy {
                                Divider().opacity(0.4)
                                Text("Try saying or typing").font(.system(size: 12, weight: .semibold))
                                ForEach(["Take a screenshot and copy it to Downloads", "Open camera and execute the tasks written in my diary", "Create a folder called Physics on Desktop", "Open Chrome and open Wikipedia in a new tab", "Write an email to Alex saying I'll be 10 min late"], id: \.self) { example in
                                    Button(example) {s.text = example; active = true}.font(.system(size: 12)).foregroundStyle(mint)
                                }
                                Text("Click the Blueski logo anytime to shrink into the floating orb. Press Esc or ⌥ Space to stop.").font(.caption).foregroundStyle(.secondary)
                            }
                        } else {
                            if s.handsFree {
                                Label(s.heard.isEmpty ? "Say “confirm” or “cancel”" : s.heard, systemImage: "waveform")
                                    .foregroundStyle(mint).lineLimit(2)
                            }
                            ScrollView {Text(s.approval).font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity, alignment: .leading)}.frame(height: 60)
                            HStack {
                                Button("Cancel") {s.stop("Cancelled.")}; Spacer(); Text("⌘ Return").font(.caption).foregroundStyle(.secondary)
                                Button {s.confirm()} label: {
                                    Text("Confirm").bold().padding(.horizontal, 14).padding(.vertical, 7).foregroundStyle(.black).background(mint, in: Capsule())
                                }
                            }
                        }
                    }

                    if !s.settingsOpen {
                    Divider().opacity(0.22)

                    // Sleek Footer strip
                    HStack(spacing: 8) {
                        Button {s.settingsOpen.toggle(); s.help = false} label: {
                            HStack(spacing: 4) {
                                Image(systemName: "sparkles")
                                Text(s.provider.ready ? s.provider.backend.rawValue : "Commands").lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }.foregroundStyle(mint)
                        }.disabled(s.busy || s.handsFree || s.pending != nil || s.channel != nil).help("Switch AI brain")

                        Spacer(minLength: 4)

                        Button {
                            s.executionMode = s.executionMode.next
                            let modeHint:String
                            switch s.executionMode {
                            case .drive: modeHint = "Drive mode · full mouse & keyboard control."
                            case .background: modeHint = "Background mode · acts in target app via AX without moving your mouse."
                            case .guide: modeHint = "Guide mode · circles/points & explains only (never clicks or types)."
                            case .dryRun: modeHint = "Dry-run mode · previews planned actions without touching your Mac."
                            }
                            s.status = modeHint
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: s.executionMode.icon)
                                Text(s.executionMode.rawValue).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }.foregroundStyle(s.executionMode == .drive ? mint : (s.executionMode == .guide ? Color.green : Color.orange))
                        }.disabled(s.busy || s.pending != nil || s.settingsOpen || s.channel != nil).help("Cycle mode: Drive / Background / Guide / Dry-run")

                        Button {
                            s.autoRun.toggle()
                            if !s.autoRun && s.unleashed { s.setUnleashed(false) }
                            s.status = s.autoRun
                                ? "Auto mode on · executes automatically (Esc or ⌥ Space stops)."
                                : "Ask mode · confirms before clicking, typing, or shortcuts."
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: s.autoRun ? "bolt.fill" : "hand.raised")
                                Text(s.autoRun ? "Auto" : "Ask").lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }.foregroundStyle(s.autoRun ? Color.yellow : Color.secondary)
                        }.disabled(!s.approval.isEmpty || s.settingsOpen || s.channel != nil)

                        Button {
                            s.toggleUnleash()
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: s.unleashed ? "flame.fill" : "flame")
                                Text("Unleash").lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }
                            .padding(.horizontal, s.unleashed ? 7 : 0)
                            .padding(.vertical, s.unleashed ? 2.5 : 0)
                            .background(s.unleashed ? Color.orange.opacity(0.22) : Color.clear, in: Capsule())
                            .foregroundStyle(s.unleashed ? Color.orange : Color.secondary)
                        }
                        .disabled(s.settingsOpen || s.channel != nil)
                        .help(s.unleashed ? "Unleash ON · full unrestricted access (no confirmations or blocks)" : "Turn on Unleash for full unrestricted access without confirmation popups")

                        Button {
                            if !s.visionEnabled && !CGPreflightScreenCaptureAccess() {
                                s.needsScreen = true
                                s.status = "Allow Screen Recording, then turn on Vision."
                            } else {
                                s.visionEnabled.toggle()
                                s.conversation = []; s.conversationMemory.clear(); s.forget()
                                s.status = s.visionEnabled ? "Vision + fast OCR enabled." : "Vision off · using Accessibility controls only."
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: s.visionEnabled ? "eye" : "eye.slash")
                                Text(WindowReader.excluded(s.target?.bundleIdentifier) ? "Excluded" : (s.visionEnabled ? "Vision" : "Vision off")).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }.foregroundStyle(s.visionEnabled ? mint : Color.secondary)
                        }.disabled(s.busy || !s.approval.isEmpty || s.settingsOpen || s.channel != nil)
                        .help("Right-click to exclude an app from window images and OCR. Accessibility text remains available.")
                        .contextMenu {
                            if let id = s.target?.bundleIdentifier {
                                let excluded = WindowReader.excluded(id)
                                Button(excluded ? "Allow window vision for " + s.name : "Exclude " + s.name + " from window vision") {
                                    guard s.target?.bundleIdentifier == id, !s.busy, s.channel == nil else {return}
                                    s.stop()
                                    WindowReader.exclude(id, enabled:!excluded)
                                    s.windowCache = nil
                                    s.status = excluded ? "Window vision allowed for " + s.name : "Window images and OCR excluded for " + s.name + ". Accessibility text remains available."
                                }
                            }
                        }

                        Button {
                            s.privateSession.toggle()
                            s.status = s.privateSession
                                ? "Private session on · no reflexes or history saved."
                                : "Private session off."
                        } label: {
                            Image(systemName: s.privateSession ? "eye.trianglebadge.exclamationmark.fill" : "lock.open")
                                .foregroundStyle(s.privateSession ? Color.purple : Color.secondary)
                        }.disabled(s.busy || s.pending != nil || s.channel != nil).help(s.privateSession ? "Private session active (click to exit)" : "Start Private session (no memory saved)")

                        Button {s.readReplies.toggle()} label: {
                            Image(systemName: s.readReplies ? "speaker.wave.2.fill" : "speaker.slash")
                                .foregroundStyle(s.readReplies ? mint : Color.secondary)
                        }.disabled(s.busy).help(s.readReplies ? "Mute spoken replies" : "Speak AI replies aloud")

                        Button("Quit") {s.stop(); NSApp.terminate(nil)}.lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.leading, 2)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
                    }
                }
                .buttonStyle(.plain)
                .padding(18)
                .frame(width: 516)
                .background(
                    ZStack {
                        GlassBackdrop(material: .hudWindow, appearance: .darkAqua)
                        LinearGradient(
                            colors: [Color(red: 0.05, green: 0.14, blue: 0.27).opacity(0.80), Color(red: 0.025, green: 0.055, blue: 0.11).opacity(0.88)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                )
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.16), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.36), radius: 24, y: 12)
                .preferredColorScheme(.dark)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
            }
        }
        .padding(.horizontal, (s.expanded || camera.isOpen || camera.liveTask != nil) ? 22 : 16)
        .padding(.bottom, (s.expanded || camera.isOpen || camera.liveTask != nil) ? 26 : 16)
        .fixedSize()
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {resize(proxy.size)}
                    .onChange(of: proxy.size) {_, newSize in resize(newSize)}
            }
        )
            }
        .onAppear {if s.expanded {active = true}}
        .onChange(of: s.focus) {_, _ in if s.expanded {active = true}}
        .onChange(of: s.expanded) {_, isOpen in if isOpen {active = true}}
    }
}

final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {true}
    override var mouseDownCanMoveWindow: Bool {false}
}

final class Panel: NSPanel {
    override var canBecomeKey: Bool {true}
    override var canBecomeMain: Bool {false}
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    let s = Session(loadSavedProvider: true)
    var panel: Panel!
    var item: NSStatusItem!
    var popover: NSPopover!
    let onboarding = OnboardingController()
    var hotkey: EventHotKeyRef?
    private var positioned = false
    private var anchorCenterX: CGFloat = 0
    private var anchorTopY: CGFloat = 0
    private var lastAppliedSize = CGSize.zero
    private var dragOrigin: (mouse: NSPoint, window: NSPoint)?
    private var hotkeyHoldTask: Task<Void, Never>?
    private var hotkeyDidPTT = false
    private var lastEscAt: TimeInterval = 0
    private var lastExpandedAt: TimeInterval = 0
    private var permPollTick = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        SoundTriggerMonitor.shared.attach(session: s)
        SoundTriggerMonitor.shared.syncWithPreferences()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = BlueskiBrandAssets.menuBarImage()
        item.button?.image?.accessibilityDescription = "Blueski"
        item.button?.target = self; item.button?.action = #selector(toggleMenuPopover)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: MenuBarPopoverView(
            s: s,
            toggleOrbDrawer: { [weak self] in self?.showExpanded() },
            openOnboarding: { [weak self] in
                guard let self else { return }
                self.onboarding.present(session: self.s)
            },
            closePopover: { [weak self] in self?.popover.performClose(nil) }
        ))

        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialSize = CGSize(width: 102, height: 96)
        let initialRect = NSRect(x: screen.midX - initialSize.width / 2, y: screen.maxY - initialSize.height - 6, width: initialSize.width, height: initialSize.height)
        panel = Panel(contentRect: initialRect, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let hosting = ClickThroughHostingView(rootView: Palette(
            s: s,
            camera: s.camera,
            toggleExpanded: { [weak self] in
                guard let self else {return}
                if self.s.camera.liveTask != nil {self.s.stop("Live task ended."); return}
                if self.s.expanded {self.collapseToOrb()} else {self.showExpanded()}
            },
            collapse: { [weak self] in self?.collapseToOrb() },
            dragWindow: { [weak self] active in self?.handleDrag(active: active) },
            resize: { [weak self] size in
                DispatchQueue.main.async { [weak self] in
                    self?.resizeTopCentered(to: size)
                }
            }
        ))
        // Prevent NSHostingView Auto Layout feedback loop crash during panel resizing on macOS 27.
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        s.showAgent = { [weak self] in
            guard let self else {return}
            self.s.expanded = true
            self.showExpanded()
        }
        s.setAgents(UserDefaults.standard.object(forKey: "agentsEnabled") as? Bool ?? true)
        HarnessRuntime.shared.prewarm(backend: s.provider.backend, model: s.provider.effectiveModel, preferences:s.provider.customPreferences)
        LocalBrain.prewarm()
        _ = VisionSampler.warmup
        s.panelContains = { [weak self] point in
            guard let self, let top = NSScreen.screens.first?.frame.maxY else {return false}
            return self.panel.frame.contains(CGPoint(x: point.x, y: top - point.y))
        }
        s.movePanel = { [weak self] away in
            guard let self else {return}
            if away {self.panel.orderOut(nil)}
            else {
                self.panel.orderFrontRegardless()
                if self.s.expanded {self.panel.makeKey(); self.s.focus = UUID()}
            }
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.panel.isVisible else {return}
                self.permPollTick &+= 1
                if !self.s.trusted || self.permPollTick % 5 == 0 {
                    self.s.updatePermission()
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(changed), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else {return}
            Task { @MainActor in
                self?.recordEscapePress(isLocal: false)
            }
        }
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.handleOutsideClick()
            }
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else {return event}
            if event.keyCode == 36 && event.modifierFlags.contains(.command) && !self.s.approval.isEmpty {
                self.s.confirm(); return nil
            }
            if event.keyCode == 53 {
                self.recordEscapePress(isLocal: true)
                return nil
            }
            return event
        }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        InstallEventHandler(GetApplicationEventTarget(), {_, eventRef, _ in
            let kind = GetEventKind(eventRef)
            DispatchQueue.main.async {
                guard let del = NSApp.delegate as? Delegate else {return}
                if kind == UInt32(kEventHotKeyPressed) {del.hotkeyPressed()}
                else if kind == UInt32(kEventHotKeyReleased) {del.hotkeyReleased()}
            }
            return noErr
        }, 2, &specs, nil, nil)
        let result = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), EventHotKeyID(signature: 0x424c5545, id: 1), GetApplicationEventTarget(), 0, &hotkey)
        if result != noErr {s.status = "Shortcut unavailable. Use the menu bar icon."}

        // Launch right into the sleek shrunk floating Blueski logo orb below the notch.
        s.expanded = false
        showOrb()
        if CommandLine.arguments.contains("--demo") {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                DemoPlanner.runDryDemo(on: self.s)
            }
        } else if OnboardingController.shouldShowOnLaunch {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                self.onboarding.present(session: self.s)
            }
        }
        if CommandLine.arguments.contains("--check-control") {
            let ver = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
            print("Blueski \(ver) Accessibility=\(AXIsProcessTrusted()) postEvents=\(CGPreflightPostEventAccess()) shortcut=\(result == noErr) screen=\(CGPreflightScreenCaptureAccess()) vision=\(s.visionEnabled)")
            fflush(stdout)
        }
        if CommandLine.arguments.contains("--smoke-ui") {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(900))
                let f1 = self.panel.frame
                print("SMOKE orb frame=(\(Int(f1.minX)),\(Int(f1.minY)),\(Int(f1.width)),\(Int(f1.height))) visible=\(self.panel.isVisible)")
                fflush(stdout)
                self.showExpanded()
                try? await Task.sleep(for: .milliseconds(900))
                let f2 = self.panel.frame
                print("SMOKE expanded frame=(\(Int(f2.minX)),\(Int(f2.minY)),\(Int(f2.width)),\(Int(f2.height))) visible=\(self.panel.isVisible)")
                fflush(stdout)
                self.s.settingsOpen = true
                try? await Task.sleep(for: .milliseconds(700))
                let f3 = self.panel.frame
                print("SMOKE settings frame=(\(Int(f3.minX)),\(Int(f3.minY)),\(Int(f3.width)),\(Int(f3.height))) visible=\(self.panel.isVisible)")
                fflush(stdout)
                self.collapseToOrb()
                try? await Task.sleep(for: .milliseconds(900))
                let f4 = self.panel.frame
                print("SMOKE collapsed frame=(\(Int(f4.minX)),\(Int(f4.minY)),\(Int(f4.width)),\(Int(f4.height))) visible=\(self.panel.isVisible)")
                fflush(stdout)
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showExpanded()
        return true
    }

    /// Global Double-Esc emergency kill switch (works from any app, releases all held modifiers).
    private func recordEscapePress(isLocal: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEscAt <= 0.85 {
            lastEscAt = 0
            s.emergencyStop()
            return
        }
        lastEscAt = now
        if isLocal {
            if s.camera.isOpen || s.channel != nil || s.settingsOpen || s.handsFree || s.busy || !s.output.isEmpty || !s.controls.isEmpty || !s.approval.isEmpty {
                s.stop()
            } else if s.expanded {
                collapseToOrb()
            }
        }
    }

    private func hotkeyPressed() {
        hotkeyHoldTask?.cancel()
        hotkeyDidPTT = false
        if s.returning || s.handsFree || s.busy || s.settingsOpen || s.channel != nil || s.pending != nil {return}
        hotkeyHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard let self, !Task.isCancelled, !self.s.busy, !self.s.handsFree, !self.s.settingsOpen, self.s.channel == nil, self.s.pending == nil else {return}
            self.hotkeyDidPTT = true
            self.s.startPushToTalk()
        }
    }

    private func hotkeyReleased() {
        hotkeyHoldTask?.cancel()
        hotkeyHoldTask = nil
        if hotkeyDidPTT || s.pushToTalkActive {
            hotkeyDidPTT = false
            s.releasePushToTalk()
        } else {
            toggle()
        }
    }

    private func handleDrag(active: Bool) {
        if !active {dragOrigin = nil; return}
        let mouse = NSEvent.mouseLocation
        if let anchor = dragOrigin {
            let newOrigin = NSPoint(
                x: round(anchor.window.x + (mouse.x - anchor.mouse.x)),
                y: round(anchor.window.y + (mouse.y - anchor.mouse.y))
            )
            panel.setFrameOrigin(newOrigin)
            anchorCenterX = round(panel.frame.midX)
            anchorTopY = round(panel.frame.maxY)
        } else {
            dragOrigin = (mouse, panel.frame.origin)
        }
    }

    private func resizeTopCentered(to size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 10, size.height > 10 else {return}
        let norm = PanelAnchorLayout.normalizedSize(for: size)
        if positioned, abs(norm.width - lastAppliedSize.width) < 2, abs(norm.height - lastAppliedSize.height) < 2 {return}
        lastAppliedSize = norm
        let screen = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if !positioned {
            // Place cleanly centered right beneath the MacBook notch / menu bar.
            anchorCenterX = round(screen.midX)
            anchorTopY = round(screen.maxY - 6)
            positioned = true
        } else {
            let anchorPt = NSPoint(x: anchorCenterX, y: anchorTopY - 24)
            let onAnyScreen = NSScreen.screens.contains { $0.frame.insetBy(dx: -40, dy: -40).contains(anchorPt) }
            if !onAnyScreen {
                anchorCenterX = round(screen.midX)
                anchorTopY = round(screen.maxY - 6)
            }
        }
        let targetFrame = PanelAnchorLayout.frame(for: norm, anchorCenterX: anchorCenterX, anchorTopY: anchorTopY, in: screen)
        if targetFrame != panel.frame {
            panel.setFrame(targetFrame, display: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Events.releaseAllModifiers()
        s.stop()
        WarmLocalSTTServer.shared.stop()
        SoundTriggerMonitor.shared.stop()
        HarnessRuntime.shared.reset()
        GeminiLiveClient.shared.reset()
        s.socket.stop()
    }
    @objc func changed() {
        s.refresh()
        if panel.isVisible && (s.expanded || s.handsFree || s.pushToTalkActive) {
            s.prewarmWindow()
        }
    }
    private func handleOutsideClick() {
        let elapsed = ProcessInfo.processInfo.systemUptime - lastExpandedAt
        guard PanelAnchorLayout.shouldCollapseOnOutsideClick(
            expanded: s.expanded,
            busy: s.busy,
            returning: s.returning,
            hasAgentChannel: s.channel != nil,
            hasPendingApproval: s.pending != nil || !s.approval.isEmpty,
            cameraActive: s.camera.isOpen || s.camera.liveTask != nil,
            sinceExpanded: elapsed
        ) else {return}
        collapseToOrb()
    }
    func showOrb() {s.refresh(); panel.orderFrontRegardless()}
    func showExpanded() {
        lastExpandedAt = ProcessInfo.processInfo.systemUptime
        s.refresh(); s.prewarmWindow(); s.expanded = true; panel.orderFrontRegardless(); panel.makeKey(); s.focus = UUID()
    }
    func collapseToOrb() {
        s.settingsOpen = false; s.help = false; s.expanded = false
        if panel.isKeyWindow {panel.orderOut(nil)}
        panel.orderFrontRegardless()
    }
    @objc func toggleMenuPopover(_ sender: Any?) {
        if let ev = NSApp.currentEvent, ev.type == .rightMouseUp {
            popover.performClose(nil)
            toggle()
            return
        }
        if popover.isShown {
            popover.performClose(sender)
        } else if let btn = item.button {
            if !s.busy {s.refresh()}
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
        }
    }
    @objc func toggle() {
        if s.returning || s.handsFree || s.busy {
            s.stop()
        } else if !panel.isVisible {
            showExpanded()
        } else if s.expanded {
            collapseToOrb()
        } else {
            showExpanded()
        }
    }
}

// Run before constructing the overlay or opening any sockets. Do not prompt or contact providers.
@MainActor func printSetupReport() {
    print("Blueski setup · local checks only")
    for backend in [Backend.codexCLI, .claudeCode, .antigravity] {
        let state:String
        if CLILocator.binary(for:backend) != nil {
            state = "found · sign-in untested"
        } else if let appPath = CLILocator.installedAppPath(for:backend), let cliName = CLILocator.cliName(for:backend) {
            let appName = URL(fileURLWithPath:appPath).lastPathComponent
            state = "missing · \(appName) found, install the \(cliName) CLI or add it to PATH"
        } else {
            state = "missing · install the CLI or add it to PATH"
        }
        print("\(backend.rawValue) CLI · \(state)")
    }
    let locale = Voice.activeLocaleIdentifier()
    print("Speech engine · \(STTEngineKind.selected.rawValue)")
    print("Apple Speech (\(locale)) · " + (Voice.supportsOnDevice(localeID:locale) ? "on-device supported" : "on-device unavailable, recognition may use the network"))
    print("Apple Intelligence · " + (LocalBrain.available ? "available" : "unavailable · optional"))
    print("Remote live audio · " + (Session.nativeRealtimeVoice ? "selected for compatible providers" : "off"))
    print("Permissions for this process · System Settings → Privacy & Security")
    let checks = [("Accessibility", AXIsProcessTrusted()), ("Screen Recording", CGPreflightScreenCaptureAccess()),
                  ("Microphone", AVCaptureDevice.authorizationStatus(for:.audio) == .authorized),
                  ("Speech Recognition", SFSpeechRecognizer.authorizationStatus() == .authorized)]
    for (label,ok) in checks {print(label + (ok ? " · granted" : " · not granted"))}
    let bridge = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/blueski-mcp")
    print("MCP bridge · " + (FileManager.default.isExecutableFile(atPath:bridge.path) ? "installed" : "missing · rebuild the app"))
    let enabled = UserDefaults.standard.object(forKey:"agentsEnabled") as? Bool ?? true
    let socketPresent = FileManager.default.fileExists(atPath:AgentSocket().path)
    print("Agent requests · " + (!enabled ? "off · enable in Settings → Privacy" :
        socketPresent ? "enabled · run scripts/verify_clients.py to check connectivity" :
        "enabled but socket missing · launch Blueski and check Settings → Privacy"))
}

MainActor.assumeIsolated {
signal(SIGPIPE, SIG_IGN)
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
if CommandLine.arguments.contains("--doctor") {printSetupReport(); return}
if let legacy = UserDefaults.standard.persistentDomain(forName:"local.bluesky.desktop") {
    LegacyPreferences.importMissing(legacy,into:.standard)
}
let application = NSApplication.shared
let delegate = Delegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
}

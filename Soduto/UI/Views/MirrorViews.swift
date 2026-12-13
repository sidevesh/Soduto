//
//  MirrorViews.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import Combine
import SwiftUI

// MARK: - Root view

struct MirrorRootView: View {

    @ObservedObject var session: MirrorSession

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black
                MirrorVideoView(session: session)

                if session.phase == .running && session.launcherVisible {
                    // The launcher dims the picture and takes the clicks meant for it
                    MirrorLauncherView(session: session)
                        .background(Color.black.opacity(0.78))
                        .transition(.opacity)
                }

                MirrorStatusView(session: session, size: proxy.size)

                VStack {
                    Spacer()
                    MirrorNoticeBanner(session: session)
                        .padding(.bottom, 14)
                }

            }
            .animation(.easeInOut(duration: 0.18), value: session.launcherVisible)
        }
        .ignoresSafeArea()
    }
}


// MARK: - The strip above the phone

/// What appears above the phone when the pointer goes near its top: the window buttons on the left, the toolbar in
/// the middle, and the whole strip drags the window
struct MirrorChromeBar: View {

    @ObservedObject var session: MirrorSession
    let onClose: () -> Void
    let onMinimize: () -> Void
    let onZoom: () -> Void
    let onDrag: () -> Void
    let onDragEnd: () -> Void

    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            HStack {
                MirrorTrafficLights(onClose: onClose, onMinimize: onMinimize, onZoom: onZoom)
                    .padding(.leading, 12)
                Spacer()
            }
            MirrorToolbar(session: session)
        }
        .environment(\.colorScheme, .dark)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 12,
                                          style: .continuous))
        .gesture(DragGesture(minimumDistance: 2).onChanged { _ in onDrag() }.onEnded { _ in onDragEnd() })
    }
}

/// The close, minimise and zoom buttons, drawn the way the system's are (they show their symbol on hover)
private struct MirrorTrafficLights: View {

    let onClose: () -> Void
    let onMinimize: () -> Void
    let onZoom: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            light(.red, symbol: "xmark", action: onClose)
            light(.yellow, symbol: "minus", action: onMinimize)
            light(.green, symbol: "plus", action: onZoom)
        }
        .onHover { hovering = $0 }
    }

    private func light(_ color: Color, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(color)
                if hovering {
                    Image(systemName: symbol).font(.system(size: 7, weight: .black)).foregroundStyle(.black.opacity(0.55))
                }
            }
            .frame(width: 12, height: 12)
        }
        .buttonStyle(.plain)
    }
}


// MARK: - Notice banner

/// Trouble the phone reported while mirroring carries on, and what to do about it
private struct MirrorNoticeBanner: View {

    @ObservedObject var session: MirrorSession

    private static let texts: [String: String] = [
        "input_blocked": "The phone is blocking taps and typing from the computer. On the phone, turn on Developer options \u{203A} USB debugging (Security settings), then restart it. Xiaomi, Redmi, POCO and some other makers need this.",
        "encoder_failed": "The phone\u{2019}s video encoder had trouble. If the picture freezes, choose Standard smoothness and sharpness in Soduto Settings \u{203A} Mirroring.",
    ]

    var body: some View {
        if let code = session.notice, let text = Self.texts[code] {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                Button { session.dismissNotice() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.7))
            }
            .padding(10)
            .frame(maxWidth: 340)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)
        }
    }
}


// MARK: - Toolbar

/// The little capsule at the top: back, home, a switch between the phone and tablet shape, the phone's sound
/// and a menu with the rest. It is only there while the pointer is up there.
private struct MirrorToolbar: View {

    @ObservedObject var session: MirrorSession

    /// Wide enough that Android lays the apps out as on a tablet
    private var isTablet: Bool { session.windowWidth >= 600 }

    var body: some View {
        HStack(spacing: 2) {
            toolbarButton("chevron.backward", help: "Back (⌘[)") { session.goBack() }
            toolbarButton(session.mode == .screen ? "circle" : "square.grid.2x2", help: "Home (⌘1)") { session.showLauncher() }
            if session.mode == .screen {
                toolbarButton("square.on.square", help: "Recent apps") { session.showRecents() }
            } else {
                toolbarButton(isTablet ? "iphone.gen3" : "ipad.landscape",
                              help: isTablet ? "Phone shape" : "Tablet shape") {
                    session.onPreset?(isTablet ? .phone : .tablet)
                }
            }
            if let audio = session.audio {
                MirrorSoundButton(audio: audio)
            }
            Menu {
                if session.mode == .screen {
                    Button("Show Notifications") { session.showNotifications() }
                    Button(session.phoneScreenOff ? "Turn the Phone\u{2019}s Screen On" : "Turn the Phone\u{2019}s Screen Off") {
                        session.setPhoneScreen(on: session.phoneScreenOff)
                    }
                } else {
                    Button("Rotate") { session.onRotate?() }
                    Divider()
                    Button("Zoom In") { session.zoomIn() }
                    Button("Actual Size") { session.resetZoom() }
                    Button("Zoom Out") { session.zoomOut() }
                    Divider()
                    Button("New Window") { session.onNewWindow?() }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.white.opacity(0.9))
            .help("More")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        .opacity(session.phase == .running ? 1 : 0)
        .allowsHitTesting(session.phase == .running)
    }

    private func toolbarButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.9))
        .help(help)
    }
}


/// The speaker button: only there once the phone is sending sound
private struct MirrorSoundButton: View {

    @ObservedObject var audio: MirrorAudioSource

    var body: some View {
        if audio.hasAudio {
            Button { audio.toggleMute() } label: {
                Image(systemName: audio.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.9))
            .help(audio.isMuted ? "Unmute the phone" : "Mute the phone")
        }
    }
}


// MARK: - Settings tab

/// The Mirroring tab of Settings: picture quality, sound, and keeping the phone's display awake. Changes apply to
/// windows opened afterwards.
struct MirroringSettingsView: View {

    @AppStorage(MirrorSettings.frameRateKey) private var frameRate = 60
    @AppStorage(MirrorSettings.bitrateKey) private var bitrate = 10
    @AppStorage(MirrorSettings.audioKey) private var audio = true
    @AppStorage(MirrorSettings.keepAwakeKey) private var keepAwake = true
    @AppStorage(MirrorSettings.screenOffKey) private var screenOff = false

    /// The usual scrcpy caveats across Android versions and phone makers, in a few lines
    private static let troubleshooting = [
        "\u{2022} Taps and typing do nothing (Xiaomi, Redmi, POCO and some others): on the phone, turn on Developer options \u{203A} USB debugging (Security settings), then restart it.",
        "\u{2022} An app shows black: it blocks screen capture (banking apps, protected video).",
        "\u{2022} No sound: it needs Android 11 or later, and on Android 11 the phone must be unlocked when mirroring starts.",
        "\u{2022} Apps in windows need Android 10 or later; Mirror Phone Screen works from Android 6 with Shizuku.",
        "\u{2022} Wireless debugging without Shizuku needs Android 11 or later.",
        "\u{2022} An app that refuses to resize may restart, or stay phone-shaped, in a wide window.",
    ].joined(separator: "\n")

    var body: some View {
        Form {
            Section {
                Picker("Smoothness", selection: $frameRate) {
                    Text("Standard (30 fps)").tag(30)
                    Text("Smooth (60 fps)").tag(60)
                }
                Picker("Sharpness", selection: $bitrate) {
                    Text("Saves data (4 Mbit/s)").tag(4)
                    Text("Standard (10 Mbit/s)").tag(10)
                    Text("Sharp (20 Mbit/s)").tag(20)
                }
            } header: {
                Text("Picture")
            } footer: {
                Text("Higher settings look better and use more of the Wi-Fi and the phone\u{2019}s battery. They apply to windows you open next.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(isOn: $audio) {
                    Text("Play the Phone\u{2019}s Sound on This Mac")
                    Text("The phone itself stays silent while it is mirrored. Needs Android 11 or later.")
                }
                Toggle(isOn: $keepAwake) {
                    Text("Keep the Mirrored Display Awake")
                    Text("Stops an app from going to sleep while its window is open. The phone\u{2019}s own screen isn\u{2019}t affected.")
                }
            }

            Section {
                Toggle(isOn: $screenOff) {
                    Text("Turn the Phone\u{2019}s Screen Off While Mirroring It")
                    Text("For Mirror Phone Screen: the phone\u{2019}s display goes dark while you use it from the Mac, and comes back on when the window closes.")
                }
            } header: {
                Text("Mirror Phone Screen")
            }

            Section {
                Text(Self.troubleshooting)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } header: {
                Text("If something doesn\u{2019}t work")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 560)
    }
}


// MARK: - Launcher

/// Every app on the phone, to start one on the virtual display: what iPhone Mirroring's Home Screen is for
private struct MirrorLauncherView: View {

    @ObservedObject var session: MirrorSession
    @State private var query = ""
    @FocusState private var searching: Bool

    private var matches: [MirrorSession.App] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return session.apps }
        return session.apps.filter { $0.label.localizedCaseInsensitiveContains(trimmed) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Apps", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit { if let first = matches.first { session.startApp(first) } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 16)
            .padding(.top, 44)
            .padding(.bottom, 12)

            if session.apps.isEmpty {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            } else if matches.isEmpty {
                Spacer()
                Text("No apps match \u{201C}\(query)\u{201D}").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 96), spacing: 6)], spacing: 14) {
                        ForEach(matches) { app in
                            Button { session.startApp(app) } label: { AppTile(app: app) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 20)
                }
            }
        }
        .onAppear { searching = false }
    }
}

private struct AppTile: View {
    let app: MirrorSession.App

    var body: some View {
        VStack(spacing: 5) {
            Group {
                if let icon = app.icon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    RoundedRectangle(cornerRadius: 14).fill(.gray.opacity(0.4))
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)

            Text(app.label)
                .font(.system(size: 11))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
    }
}


// MARK: - Status

/// What to show while the phone isn't streaming yet, or can't: starting, what is left to set up, errors
private struct MirrorStatusView: View {

    @ObservedObject var session: MirrorSession
    let size: CGSize

    var body: some View {
        switch session.phase {
        case .starting:
            VStack(spacing: 10) {
                ProgressView().controlSize(.regular)
                Text("Starting \(session.deviceName)\u{2026}")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.8))
            }
        case .running:
            EmptyView()
        case .ended:
            message(Notice(title: "Mirroring ended", detail: "The phone stopped sharing its screen.", retryLabel: "Start Again"))
        case .failed(let code):
            failure(code)
        }
    }

    /// What the window tells the user when there is nothing to show yet
    private struct Notice {
        let title: String
        let detail: String
        var retryLabel: String? = "Try Again"
        var link: (label: String, url: String)?
        /// Offers to mirror the phone's own screen instead
        var offersScreen = false
    }

    /// The phone's error codes, in plain words (see the Phone Mirroring section of protocol-extensions.md)
    private static let notices: [String: Notice] = [
        "shizuku_not_installed": Notice(
            title: "Shizuku is needed",
            detail: "Phone Mirroring runs through Shizuku. Install it on the phone, start it, and allow Soduto when it asks.",
            link: ("Get Shizuku", "https://shizuku.rikka.app/download/")),
        "shizuku_not_running": Notice(
            title: "Start Shizuku on the phone",
            detail: "Open Shizuku on the phone and start it (with Wireless debugging, or root). Then try again."),
        "shizuku_needs_permission": Notice(
            title: "Allow Soduto in Shizuku",
            detail: "Shizuku is asking on the phone. Tap Allow, and mirroring starts by itself."),
        "shizuku_outdated": Notice(
            title: "Update Shizuku",
            detail: "The Shizuku on the phone is too old. Update it and try again."),
        "adb_needs_pairing": Notice(
            title: "Pair Soduto with the phone",
            detail: "Without Shizuku, Phone Mirroring uses the phone\u{2019}s Wireless debugging. On the phone open Settings \u{2192} Developer options \u{2192} Wireless debugging \u{2192} Pair device with pairing code, then enter the code in the Soduto notification. Mirroring starts by itself. (Or install Shizuku, which needs no pairing.)"),
        "adb_unreachable": Notice(
            title: "Turn on Wireless debugging",
            detail: "Switch on Wireless debugging in the phone\u{2019}s Developer options. The phone has to be on Wi-Fi. Then try again."),
        "unsupported_android": Notice(
            title: "App windows need Android 10",
            detail: "Showing apps in windows of their own needs virtual displays, which came with Android 10. Mirroring the phone\u{2019}s own screen works on older phones too.",
            retryLabel: nil,
            offersScreen: true),
        "too_many_windows": Notice(
            title: "Too many windows",
            detail: "The phone can show up to four windows at once. Close one and try again."),
        "in_use": Notice(
            title: "In use",
            detail: "The phone is already being mirrored to another computer."),
    ]

    private func failure(_ code: String) -> some View {
        let notice = Self.notices[code] ?? Notice(
            title: "Couldn\u{2019}t start mirroring",
            detail: session.failureLog.map { String($0.suffix(400)) } ?? "The phone couldn\u{2019}t start its screen sharing (\(code)).")
        return message(notice)
    }

    private func message(_ notice: Notice) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "iphone.gen3").font(.system(size: 30)).foregroundStyle(.white.opacity(0.6))
            Text(notice.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            Text(notice.detail)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let link = notice.link, let url = URL(string: link.url) {
                    Button(link.label) { NSWorkspace.shared.open(url) }
                }
                if notice.offersScreen {
                    Button("Mirror Screen Instead") { session.onSwitchToScreen?() }
                        .keyboardShortcut(.defaultAction)
                }
                if let label = notice.retryLabel {
                    Button(label) {
                        session.retry(width: Int(Double(size.width) * session.pixelsPerPoint),
                                      height: Int(Double(size.height) * session.pixelsPerPoint))
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(28)
        .frame(maxWidth: 320)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
    }
}

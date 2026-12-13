//
//  MirroringSettingsView.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import SwiftUI

/// The Mirroring tab of Settings: picture quality, sound, and keeping the phone's display awake. Changes apply to
/// windows opened afterwards.
struct MirroringSettingsView: View {

    @AppStorage(MirrorSettings.frameRateKey) private var frameRate = 60
    @AppStorage(MirrorSettings.bitrateKey) private var bitrate = 10
    @AppStorage(MirrorSettings.audioKey) private var audio = true
    @AppStorage(MirrorSettings.keepAwakeKey) private var keepAwake = true
    @AppStorage(MirrorSettings.screenOffKey) private var screenOff = false
    @AppStorage(MirrorSettings.namedWindowsKey) private var namedWindows = true
    @State private var testing = false
    @State private var testResult: String?

    /// The usual scrcpy caveats across Android versions and phone makers, in a few lines
    private static let troubleshooting = [
        "\u{2022} Taps and typing do nothing (Xiaomi, Redmi, POCO and some others): on the phone, turn on Developer options \u{203A} USB debugging (Security settings), then restart it.",
        "\u{2022} An app shows black: it blocks screen capture (banking apps, protected video).",
        "\u{2022} No sound: it needs Android 11 or later, and on Android 11 the phone must be unlocked when mirroring starts.",
        "\u{2022} Apps in windows need Android 10 or later; Mirror Phone works from Android 6 with Shizuku.",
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
                    Text("For Mirror Phone: the phone\u{2019}s display goes dark while you use it from the Mac, and comes back on when the window closes.")
                }
            } header: {
                Text("Mirror Phone")
            }

            Section {
                Toggle(isOn: $namedWindows) {
                    Text("Show Each App Under Its Own Name")
                    Text("An app\u{2019}s window gets the app\u{2019}s name and icon in the Dock and the app switcher. If macOS doesn\u{2019}t allow that, the windows open as Soduto Mirror with the app\u{2019}s icon.")
                }
                HStack {
                    Button(testing ? "Testing\u{2026}" : "Test App Windows") { runTest() }
                        .disabled(testing)
                    if let testResult {
                        Text(testResult).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("App Windows")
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

    private func runTest() {
        testing = true
        testResult = nil
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                MirrorSelfTest.run { result in
                    testing = false
                    if !result.shared {
                        testResult = "Soduto Mirror couldn\u{2019}t be started. Reinstalling Soduto should fix this."
                    } else if result.named {
                        testResult = "Works: apps open under their own names."
                    } else {
                        testResult = "Windows open, but not under an app\u{2019}s own name: they show as Soduto Mirror, with the app\u{2019}s icon."
                    }
                }
            }
        }
    }
}

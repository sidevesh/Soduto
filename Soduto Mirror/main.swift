//
//  main.swift
//  Soduto Mirror
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit

// Soduto Mirror is the window of one mirrored phone screen or app. Soduto starts it with where to connect to;
// started by hand it has nothing to show and quits.
MainActor.assumeIsolated {
    guard let launch = MirrorLaunch(arguments: CommandLine.arguments) else { exit(0) }
    if let label = launch.label { MirrorProcessName.apply(label) }
    let application = NSApplication.shared
    let delegate = MirrorHelperDelegate(launch: launch)
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { application.run() }
}

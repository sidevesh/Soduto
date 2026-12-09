//
//  CallViews.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import Combine
import SwiftUI

/// The windows for phone calls, laid out like macOS's own calling UI for iPhone calls: an incoming-call
/// banner in the top-right corner with Decline and Accept, and a small floating in-call window with the
/// caller, a timer, mute, keypad, audio route and end.
@MainActor
final class CallWindows {

    static let shared = CallWindows()

    private var incomingPanel: NSPanel?
    private var inCallPanel: NSPanel?
    private var phoneWindow: NSWindow?
    private let phoneModel = DialerModel()

    // MARK: Incoming

    func showIncoming() {
        guard incomingPanel == nil else { return }
        let size = NSSize(width: 372, height: 84)
        let hosting = NSHostingView(rootView: IncomingCallView(manager: .shared))
        hosting.frame = NSRect(origin: .zero, size: size)

        let panel = Self.makePanel(size: size)
        panel.contentView = hosting
        panel.level = .statusBar

        // Slide in from the right edge, where notifications appear
        guard let screen = NSScreen.main else { return }
        let target = NSPoint(x: screen.visibleFrame.maxX - size.width - 12, y: screen.visibleFrame.maxY - size.height - 12)
        panel.setFrameOrigin(NSPoint(x: target.x + 40, y: target.y))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrameOrigin(target)
            panel.animator().alphaValue = 1
        }
        incomingPanel = panel
    }

    func hideIncoming() {
        guard let panel = incomingPanel else { return }
        incomingPanel = nil
        Self.fadeOut(panel)
    }

    // MARK: In call

    func showInCall() {
        if let panel = inCallPanel {
            panel.orderFrontRegardless()
            return
        }
        let controller = NSHostingController(rootView: InCallView(manager: .shared))
        controller.sizingOptions = [.preferredContentSize]
        let panel = Self.makePanel(size: NSSize(width: 300, height: 140))
        panel.contentViewController = controller
        panel.level = .floating
        panel.isMovableByWindowBackground = true

        if let screen = NSScreen.main {
            let frame = panel.frame
            panel.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.maxX - frame.width - 12, y: screen.visibleFrame.maxY - 12))
        }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 1
        }
        inCallPanel = panel
    }

    func hideInCall() {
        guard let panel = inCallPanel else { return }
        inCallPanel = nil
        Self.fadeOut(panel)
    }

    // MARK: Phone window

    /// The Phone window: Recents, Contacts and a Keypad for calling from the phone with the audio on this Mac
    func showPhone(section: PhoneSection? = nil, prefill: String? = nil) {
        if let section { phoneModel.section = section }
        CallManager.shared.refreshPhoneHistory()
        if let prefill {
            phoneModel.number = DialerModel.cleaned(prefill)
            phoneModel.section = .keypad
        }
        if phoneWindow == nil {
            let controller = NSHostingController(rootView: PhoneView(manager: .shared, model: phoneModel, history: .shared))
            controller.sizingOptions = [.preferredContentSize]
            let window = NSWindow(contentViewController: controller)
            window.title = "Phone"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("SodutoPhone")
            window.center()
            phoneWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        phoneWindow?.makeKeyAndOrderFront(nil)
    }

    /// The keypad, opened by "Call a Number…" and tel: links
    func showDialer(prefill: String? = nil) {
        showPhone(section: .keypad, prefill: prefill)
    }

    /// The number in a tel: link ("tel:+1-555-010-9999;phone-context=..." gives "+15550109999"), or nil
    nonisolated static func number(fromTelURL url: URL) -> String? {
        guard url.scheme?.lowercased() == "tel" else { return nil }
        var text = url.absoluteString.dropFirst("tel:".count)
        while text.hasPrefix("/") { text = text.dropFirst() }
        if let end = text.firstIndex(where: { $0 == ";" || $0 == "?" }) { text = text[..<end] }
        let cleaned = DialerModel.cleaned(String(text).removingPercentEncoding ?? String(text))
        return cleaned.isEmpty ? nil : cleaned
    }

    // MARK: Helpers

    private static func makePanel(size: NSSize) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    private static func fadeOut(_ panel: NSPanel) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }
}

// MARK: - Incoming call banner

private struct IncomingCallView: View {
    @ObservedObject var manager: CallManager

    var body: some View {
        HStack(spacing: 12) {
            CallerAvatar(name: manager.callerName, photo: manager.callerPhoto, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(callTitle(manager))
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(incomingSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            CircleButton(symbol: "phone.down.fill", tint: .red, help: "Decline") { manager.decline() }
            CircleButton(symbol: "phone.fill", tint: .green, help: "Accept") { manager.accept() }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(CallSurface())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Incoming call from \(callTitle(manager))")
    }

    private var incomingSubtitle: String {
        if manager.callerName != nil, let number = manager.call?.number {
            return "\(number) · Phone"
        }
        return "Incoming call · Phone"
    }
}

// MARK: - In-call window

private struct InCallView: View {
    @ObservedObject var manager: CallManager
    @State private var showsKeypad = false
    @State private var dialed = ""

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                CallerAvatar(name: manager.callerName, photo: manager.callerPhoto, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text(showsKeypad && !dialed.isEmpty ? dialed : callTitle(manager))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.head)
                    status
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            if showsKeypad {
                Keypad { digit in
                    dialed.append(digit)
                    manager.sendDigit(digit)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }

            HStack(spacing: 18) {
                ToggleCircle(symbol: manager.call?.isMuted == true ? "mic.slash.fill" : "mic.fill",
                             label: "Mute", isOn: manager.call?.isMuted == true) { manager.toggleMute() }
                ToggleCircle(symbol: "circle.grid.3x3.fill", label: "Keypad", isOn: showsKeypad) {
                    withAnimation(.easeInOut(duration: 0.2)) { showsKeypad.toggle() }
                }
                .disabled(manager.call?.phase != .active)
                ToggleCircle(symbol: manager.call?.audioOnMac == false ? "smartphone" : "laptopcomputer",
                             label: manager.call?.audioOnMac == false ? "Phone" : "Mac", isOn: false) { manager.toggleAudioRoute() }
                    .help(manager.call?.audioOnMac == false ? "Audio on the phone: move it to this Mac" : "Audio on this Mac: move it to the phone")
                VStack(spacing: 4) {
                    CircleButton(symbol: "phone.down.fill", tint: .red, help: "End Call") { manager.end() }
                    Text("End").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(width: 300)
        .modifier(CallSurface())
    }

    @ViewBuilder
    private var status: some View {
        switch manager.call?.phase {
        case .active:
            if let start = manager.call?.startedAt {
                TimelineView(.periodic(from: start, by: 1)) { context in
                    Text(Self.duration(from: start, to: context.date))
                }
            }
        case .outgoing:
            Text("Calling…")
        case .incoming:
            Text("Incoming call")
        case nil:
            Text("Call ended")
        }
    }

    private static func duration(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let rest = seconds % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

// MARK: - Dialer

enum PhoneSection: String, CaseIterable, Identifiable {
    case recents = "Recents"
    case contacts = "Contacts"
    case keypad = "Keypad"

    var id: String { rawValue }
}

/// What the Phone window shows, shared so a tel: link can fill a number into a window that is already open
@MainActor
final class DialerModel: ObservableObject {
    @Published var number = ""
    @Published var section: PhoneSection = .recents

    /// Digits, + * # and nothing else, so a pasted "(555) 010-9999" becomes "5550109999"
    nonisolated static func cleaned(_ value: String) -> String {
        String(value.filter { $0.isNumber || "+*#".contains($0) })
    }
}

private struct PhoneView: View {
    @ObservedObject var manager: CallManager
    @ObservedObject var model: DialerModel
    @ObservedObject var history: CallHistory

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.section) {
                ForEach(PhoneSection.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(12)

            Divider()

            Group {
                switch model.section {
                case .recents: RecentsPage(manager: manager, history: history)
                case .contacts: ContactsPage(manager: manager)
                case .keypad: KeypadPage(manager: manager, model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: model.section) { _, section in
                if section == .recents { manager.refreshPhoneHistory() }
            }

            if !manager.isHandlingCalls {
                Divider()
                Text(manager.statusDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
        .frame(width: 340, height: 500)
    }
}

// MARK: Recents

private struct RecentsPage: View {
    @ObservedObject var manager: CallManager
    @ObservedObject var history: CallHistory

    /// The phone's own call log when it can give one, otherwise what this Mac saw itself
    private var fromPhone: Bool { manager.phoneHistory != nil }
    private var records: [CallRecord] { manager.phoneHistory ?? history.records }

    var body: some View {
        if records.isEmpty {
            Text(fromPhone ? "The phone's call history is empty."
                 : "No recent calls.\nCalls you make or take on this Mac show up here.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(24)
        } else {
            VStack(spacing: 0) {
                List(records) { record in
                    RecentRow(record: record, canCall: manager.canDial && record.number != nil) {
                        if let number = record.number { manager.dial(number) }
                    }
                    .contextMenu {
                        Button("Call") { if let number = record.number { manager.dial(number) } }
                            .disabled(!manager.canDial || record.number == nil)
                        if !fromPhone { Button("Delete") { history.remove(record) } }
                    }
                }
                .listStyle(.plain)
                Divider()
                if fromPhone {
                    Text("The phone's call history")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(8)
                } else {
                    Button("Remove All Recents") { history.removeAll() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                        .padding(8)
                }
            }
        }
    }
}

private struct RecentRow: View {
    let record: CallRecord
    let canCall: Bool
    let call: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            CallerAvatar(name: record.name, photo: nil, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(record.name ?? record.number ?? "Unknown")
                    .foregroundStyle(record.kind == .missed || record.kind == .declined ? Color.red : Color.primary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: record.kind == .outgoing ? "phone.arrow.up.right" : "phone.arrow.down.left")
                    Text(subtitle).lineLimit(1)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Text(record.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Button(action: call) {
                Image(systemName: "phone.fill").foregroundStyle(canCall ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!canCall)
            .help("Call")
            .accessibilityLabel("Call")
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if canCall { call() } }
    }

    private var subtitle: String {
        let label: String
        switch record.kind {
        case .missed: label = "Missed"
        case .declined: label = "Declined"
        case .incoming: label = "Incoming"
        case .outgoing: label = "Outgoing"
        }
        var parts: [String] = [label]
        if record.name != nil, let number = record.number { parts.append(number) }
        if let duration = record.duration {
            let seconds = max(0, Int(duration))
            parts.append(seconds >= 60 ? "\(seconds / 60) min" : "\(seconds) sec")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: Contacts

private struct ContactsPage: View {
    @ObservedObject var manager: CallManager
    @State private var query = ""

    var body: some View {
        VStack(spacing: 8) {
            TextField("Search contacts", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding([.horizontal, .top], 12)
            let contacts = matches
            if contacts.isEmpty {
                Text(query.isEmpty
                     ? "No contacts from the phone yet. Turn on contacts sync for it in KDE Connect."
                     : "No contacts match.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(24)
                    .frame(maxHeight: .infinity)
            } else {
                List(contacts) { contact in
                    HStack(spacing: 10) {
                        CallerAvatar(name: contact.name, photo: nil, size: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(contact.name).lineLimit(1)
                            Text(contact.number).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 6)
                        Button {
                            manager.dial(contact.number)
                        } label: {
                            Image(systemName: "phone.fill").foregroundStyle(manager.canDial ? Color.green : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!manager.canDial)
                        .help("Call")
                        .accessibilityLabel("Call \(contact.name)")
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { manager.dial(contact.number) }
                }
                .listStyle(.plain)
            }
        }
    }

    private var matches: [CallManager.DialerContact] {
        let all = manager.dialerContacts()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Array(all.prefix(300)) }
        let digits = DialerModel.cleaned(q)
        return Array(all.filter {
            $0.name.localizedCaseInsensitiveContains(q) || (!digits.isEmpty && $0.id.contains(digits))
        }.prefix(300))
    }
}

// MARK: Keypad

private struct KeypadPage: View {
    @ObservedObject var manager: CallManager
    @ObservedObject var model: DialerModel
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                TextField("Phone number", text: $model.number)
                    .textFieldStyle(.plain)
                    .font(.system(size: 24, weight: .light).monospacedDigit())
                    .multilineTextAlignment(.center)
                    .focused($fieldFocused)
                    .onSubmit(call)
                    .onChange(of: model.number) { _, value in
                        let cleaned = DialerModel.cleaned(value)
                        if cleaned != value { model.number = cleaned }
                    }
                if !model.number.isEmpty {
                    Button {
                        model.number.removeLast()
                    } label: {
                        Image(systemName: "delete.left").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            Keypad { digit in model.number.append(digit) }

            CircleButton(symbol: "phone.fill", tint: .green, help: "Call", action: call)
                .opacity(canCall ? 1 : 0.4)
                .disabled(!canCall)

            if manager.call != nil {
                Text("Already on a call")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .onAppear { fieldFocused = true }
    }

    private var canCall: Bool { manager.canDial && model.number.contains(where: \.isNumber) }

    private func call() {
        guard canCall else { return }
        manager.dial(model.number)
        model.number = ""
    }
}

// MARK: - Touch Bar

/// Call controls on the Touch Bar, taking over the whole bar while a call needs you, like macOS does for an
/// incoming iPhone call: the caller, then Decline and Accept (or Mute and End once you are on the call).
///
/// A bar that stays up whichever app is in front can only be shown through Apple's private "system modal"
/// Touch Bar calls, which are looked up at run time so that nothing happens (and nothing breaks) on a Mac
/// without a Touch Bar or an OS release that no longer has them.
@MainActor
final class CallTouchBar: NSObject, NSTouchBarDelegate {
    static let shared = CallTouchBar()

    private static let nameId = NSTouchBarItem.Identifier("com.soduto.soduto.call.touchbar.name")
    private static let declineId = NSTouchBarItem.Identifier("com.soduto.soduto.call.touchbar.decline")
    private static let acceptId = NSTouchBarItem.Identifier("com.soduto.soduto.call.touchbar.accept")
    private static let muteId = NSTouchBarItem.Identifier("com.soduto.soduto.call.touchbar.mute")
    private static let endId = NSTouchBarItem.Identifier("com.soduto.soduto.call.touchbar.end")

    private var touchBar: NSTouchBar?
    private var cancellable: AnyCancellable?

    /// Starts following the call; call once at launch
    func start() {
        guard cancellable == nil else { return }
        let manager = CallManager.shared
        // The change is delivered after it is made, so `refresh` reads the new state
        cancellable = manager.$call.combineLatest(manager.$callerName)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
    }

    private func refresh() {
        let manager = CallManager.shared
        // Only a call that needs you: ringing, or one you took on this Mac
        guard let call = manager.call, call.phase == .incoming || call.isHere else {
            dismiss()
            return
        }
        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = call.phase == .incoming
            ? [Self.nameId, .flexibleSpace, Self.declineId, Self.acceptId]
            : [Self.nameId, .flexibleSpace, Self.muteId, Self.endId]
        dismiss()
        touchBar = bar
        Self.presentSystemModal(bar)
    }

    private func dismiss() {
        guard let bar = touchBar else { return }
        touchBar = nil
        Self.dismissSystemModal(bar)
    }

    // MARK: NSTouchBarDelegate

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let manager = CallManager.shared
        let item = NSCustomTouchBarItem(identifier: identifier)
        switch identifier {
        case Self.nameId:
            let label = NSTextField(labelWithString: callTitle(manager))
            label.font = .systemFont(ofSize: 15, weight: .semibold)
            label.lineBreakMode = .byTruncatingTail
            item.view = label
        case Self.declineId:
            item.view = button("Decline", symbol: "phone.down.fill", color: .systemRed, action: #selector(decline))
        case Self.acceptId:
            item.view = button("Accept", symbol: "phone.fill", color: .systemGreen, action: #selector(accept))
        case Self.muteId:
            let muted = manager.call?.isMuted == true
            item.view = button(muted ? "Unmute" : "Mute", symbol: muted ? "mic.slash.fill" : "mic.fill", color: nil, action: #selector(mute))
        case Self.endId:
            item.view = button("End", symbol: "phone.down.fill", color: .systemRed, action: #selector(end))
        default:
            return nil
        }
        return item
    }

    private func button(_ title: String, symbol: String, color: NSColor?, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.bezelColor = color
        return button
    }

    @objc private func accept() { CallManager.shared.accept() }
    @objc private func decline() { CallManager.shared.decline() }
    @objc private func mute() {
        CallManager.shared.toggleMute()
        refresh()
    }
    @objc private func end() { CallManager.shared.end() }

    // MARK: Private system-modal presentation

    private static func presentSystemModal(_ bar: NSTouchBar) {
        typealias Present = @convention(c) (AnyObject, Selector, NSTouchBar, Int, NSString?) -> Void
        for name in ["presentSystemModalTouchBar:placement:systemTrayItemIdentifier:",
                     "presentSystemModalFunctionBar:placement:systemTrayItemIdentifier:"] {
            let selector = NSSelectorFromString(name)
            guard let method = class_getClassMethod(NSTouchBar.self, selector) else { continue }
            let present = unsafeBitCast(method_getImplementation(method), to: Present.self)
            present(NSTouchBar.self, selector, bar, 1, nil)
            return
        }
    }

    private static func dismissSystemModal(_ bar: NSTouchBar) {
        typealias Dismiss = @convention(c) (AnyObject, Selector, NSTouchBar) -> Void
        for name in ["dismissSystemModalTouchBar:", "dismissSystemModalFunctionBar:"] {
            let selector = NSSelectorFromString(name)
            guard let method = class_getClassMethod(NSTouchBar.self, selector) else { continue }
            let dismiss = unsafeBitCast(method_getImplementation(method), to: Dismiss.self)
            dismiss(NSTouchBar.self, selector, bar)
            return
        }
    }
}

// MARK: - Keypad

private struct Keypad: View {
    let onDigit: (String) -> Void

    private let keys: [(digit: String, letters: String)] = [
        ("1", ""), ("2", "ABC"), ("3", "DEF"),
        ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"),
        ("*", ""), ("0", "+"), ("#", ""),
    ]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(56), spacing: 14), count: 3), spacing: 10) {
            ForEach(keys, id: \.digit) { key in
                Button {
                    onDigit(key.digit)
                } label: {
                    VStack(spacing: 0) {
                        Text(key.digit).font(.system(size: 20, weight: .regular))
                        Text(key.letters).font(.system(size: 8, weight: .semibold)).tracking(1.5).opacity(key.letters.isEmpty ? 0 : 0.7)
                    }
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color.primary.opacity(0.1)))
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(key.digit)
            }
        }
    }
}

// MARK: - Pieces

/// A contact photo, or initials on grey like Contacts, or a person for an unknown caller
private struct CallerAvatar: View {
    let name: String?
    let photo: NSImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let photo {
                Image(nsImage: photo).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.66), Color(white: 0.5)], startPoint: .top, endPoint: .bottom)
                    if let initials {
                        Text(initials).font(.system(size: size * 0.4, weight: .medium)).foregroundStyle(.white)
                    } else {
                        Image(systemName: "person.fill").font(.system(size: size * 0.45)).foregroundStyle(.white)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private var initials: String? {
        guard let name, name.contains(where: \.isLetter) else { return nil }
        let words = name.split(separator: " ").filter { $0.first?.isLetter == true }
        let letters = words.prefix(2).compactMap(\.first).map(String.init)
        return letters.isEmpty ? nil : letters.joined().uppercased()
    }
}

/// The round coloured buttons of macOS's call UI (green accept, red decline / end)
private struct CircleButton: View {
    let symbol: String
    let tint: Color
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Circle().fill(tint))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A round control with its label underneath; filled when on
private struct ToggleCircle: View {
    let symbol: String
    let label: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isOn ? Color(nsColor: .windowBackgroundColor) : .primary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(isOn ? Color.primary : Color.primary.opacity(0.12)))
                Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Liquid Glass on macOS 26 and later, the system material before that
private struct CallSurface: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        }
    }
}

@MainActor
private func callTitle(_ manager: CallManager) -> String {
    manager.callerName ?? manager.call?.number ?? "Unknown Caller"
}

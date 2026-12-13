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

    /// The Phone window, laid out like the Phone app on a Mac: a list of recent calls under a row of glass
    /// buttons (Edit, filter, keypad, search). `keypad` opens the keypad too, with `prefill` typed into it.
    func showPhone(keypad: Bool = false, prefill: String? = nil) {
        CallManager.shared.refreshPhoneHistory()
        if let prefill { phoneModel.number = DialerModel.cleaned(prefill) }
        if phoneWindow == nil {
            let controller = NSHostingController(rootView: PhoneView(manager: .shared, model: phoneModel, history: .shared))
            controller.sizingOptions = []
            let window = NSWindow(contentViewController: controller)
            window.title = "Soduto Phone"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            // An (empty) toolbar makes the title bar as tall as the system Phone app's, with the window buttons centred in it
            window.toolbar = NSToolbar(identifier: "SodutoPhoneToolbar")
            window.toolbarStyle = .unified
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            // See-through, so the window's side panel can blur what is behind it like the system's own apps
            window.isOpaque = false
            window.backgroundColor = .clear
            window.contentMinSize = NSSize(width: 640, height: 420)
            window.setContentSize(NSSize(width: 780, height: 560))
            window.setFrameAutosaveName("SodutoPhoneWindow2")
            window.center()
            phoneWindow = window
        }
        if let phoneWindow { DockPresence.shared.enter(phoneWindow) }
        NSApp.activate(ignoringOtherApps: true)
        phoneWindow?.makeKeyAndOrderFront(nil)
        if keypad {
            // Once the window is up, so the popover has something to hang off
            DispatchQueue.main.async { [phoneModel] in
                MainActor.assumeIsolated { phoneModel.showsKeypad = true }
            }
        }
    }

    /// The keypad, opened by "Call a Number…" and tel: links
    func showDialer(prefill: String? = nil) {
        showPhone(keypad: true, prefill: prefill)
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

/// What the Phone window shows, shared so a tel: link can fill a number into a window that is already open
@MainActor
final class DialerModel: ObservableObject {
    @Published var number = ""
    @Published var showsKeypad = false

    /// Digits, + * # and nothing else, so a pasted "(555) 010-9999" becomes "5550109999"
    nonisolated static func cleaned(_ value: String) -> String {
        String(value.filter { $0.isNumber || "+*#".contains($0) })
    }
}

/// The glass look of the buttons over the Phone window's list
private struct GlassPill: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        }
    }
}

/// A blurred, see-through background: what is behind the window shows through, softened
private struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}

private struct PhoneView: View {
    @ObservedObject var manager: CallManager
    @ObservedObject var model: DialerModel
    @ObservedObject var history: CallHistory
    @State private var query = ""
    @State private var missedOnly = false
    @State private var selection: PhoneSelection?

    /// Like the Phone app on a Mac: the list of calls on the left, the selected person on the right
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        list
                        if !manager.isHandlingCalls {
                            Text(manager.statusDescription)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(8)
                        }
                    }
                    // About half the window, like the system's Phone app
                    .frame(width: max(320, geometry.size.width * 0.46))
                    // The details sit on a panel of their own, inset from the window's edges
                    CallDetail(manager: manager, selection: selection, records: manager.phoneHistory ?? history.records)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding(.top, 52)
                        .padding([.leading, .trailing, .bottom], 9)
                }
                topBar
            }
        }
        // A real blur of what is behind the window, like the system's own apps; the content runs up under the
        // title bar, where the buttons sit on the same row as the window buttons
        .background { VisualEffectBackground().ignoresSafeArea() }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 640, minHeight: 420)
        .onAppear { manager.refreshPhoneHistory() }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 8) {
            // Room for the window's buttons
            Color.clear.frame(width: 68, height: 1)

            Menu {
                Button("Remove All Recents", role: .destructive) { history.removeAll() }
                    .disabled(fromPhone || history.records.isEmpty)
            } label: {
                HStack(spacing: 4) {
                    Text("Edit")
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .modifier(GlassPill())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            Menu {
                Picker("Show", selection: $missedOnly) {
                    Label("Calls", systemImage: "phone").tag(false)
                    Label("Missed", systemImage: "phone.arrow.down.left").tag(true)
                }
                .pickerStyle(.inline)
                // The phone's call log has no voicemail messages, and there is nothing to manage yet
                Label("Voicemail", systemImage: "recordingtape").disabled(true)
                Divider()
                Button("Manage Filtering") {}.disabled(true)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease")
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .modifier(GlassPill())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            Spacer(minLength: 0)

            Button {
                model.showsKeypad.toggle()
            } label: {
                Image(systemName: "circle.grid.3x3.fill")
                    .font(.system(size: 13))
                    .frame(width: 30, height: 30)
                    .modifier(GlassPill())
            }
            .buttonStyle(.plain)
            .help("Keypad")
            .accessibilityLabel("Keypad")
            .popover(isPresented: $model.showsKeypad, arrowEdge: .bottom) {
                KeypadPopover(manager: manager, model: model)
            }

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.horizontal, 10)
            .frame(width: 290, height: 30)
            .modifier(GlassPill())
        }
        .padding(.horizontal, 12)
        .padding(.top, 7)
    }

    // MARK: List

    /// The phone's own call log when it can give one, otherwise what this Mac saw itself
    private var fromPhone: Bool { manager.phoneHistory != nil }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var recents: [CallRecord] {
        (manager.phoneHistory ?? history.records).filter { record in
            if missedOnly && record.kind != .missed && record.kind != .declined { return false }
            guard !trimmedQuery.isEmpty else { return true }
            let digits = DialerModel.cleaned(trimmedQuery)
            return (record.name?.localizedCaseInsensitiveContains(trimmedQuery) ?? false)
                || (record.number?.localizedCaseInsensitiveContains(trimmedQuery) ?? false)
                || (!digits.isEmpty && DialerModel.cleaned(record.number ?? "").contains(digits))
        }
    }

    private var contactMatches: [CallManager.DialerContact] {
        guard !trimmedQuery.isEmpty else { return [] }
        let digits = DialerModel.cleaned(trimmedQuery)
        return Array(manager.dialerContacts().filter {
            $0.name.localizedCaseInsensitiveContains(trimmedQuery) || (!digits.isEmpty && $0.id.contains(digits))
        }.prefix(30))
    }

    /// A typed number to offer calling as it is
    private var typedNumber: String? {
        let digits = DialerModel.cleaned(trimmedQuery)
        let looksLikeNumber = trimmedQuery.allSatisfy { $0.isNumber || "+*#-() ".contains($0) }
        return looksLikeNumber && digits.filter(\.isNumber).count >= 3 ? digits : nil
    }

    private var list: some View {
        let labels = manager.numberLabels()
        return List {
            if let typedNumber {
                CallRow(title: typedNumber, subtitle: "Call this number", icon: nil, name: nil, missed: false,
                        date: nil, canCall: manager.canDial, selected: selection?.number == typedNumber,
                        select: { selection = PhoneSelection(name: nil, number: typedNumber) },
                        call: { manager.dial(typedNumber) })
            }
            let contacts = contactMatches
            if !contacts.isEmpty {
                Section {
                    ForEach(contacts) { contact in
                        CallRow(title: contact.name, subtitle: contact.label ?? "phone", icon: nil, name: contact.name, missed: false,
                                date: nil, canCall: manager.canDial, selected: selection == PhoneSelection(name: contact.name, number: contact.number),
                                select: { selection = PhoneSelection(name: contact.name, number: contact.number) },
                                call: { manager.dial(contact.number) })
                    }
                } header: {
                    sectionTitle("Contacts")
                }
            }
            Section {
                let records = recents
                if records.isEmpty {
                    Text(emptyTitle)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 120)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(records) { record in
                        CallRow(title: record.name ?? record.number ?? "Unknown Caller",
                                subtitle: subtitle(for: record, labels: labels),
                                icon: record.kind == .outgoing ? "arrow.up.right" : "arrow.down.left",
                                name: record.name,
                                missed: record.kind == .missed || record.kind == .declined,
                                date: record.date,
                                canCall: manager.canDial && record.number != nil,
                                selected: selection == PhoneSelection(name: record.name, number: record.number),
                                select: { selection = PhoneSelection(name: record.name, number: record.number) },
                                call: { if let number = record.number { manager.dial(number) } })
                        .contextMenu {
                            Button("Call") { if let number = record.number { manager.dial(number) } }
                                .disabled(!manager.canDial || record.number == nil)
                            if !fromPhone { Button("Delete") { history.remove(record) } }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 52, for: .scrollContent)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 15, weight: .bold))
            .foregroundStyle(.primary)
            .textCase(nil)
            .padding(.vertical, 4)
    }

    private var emptyTitle: String {
        if !trimmedQuery.isEmpty || missedOnly { return "No Results" }
        return "No Recents"
    }

    /// The line under the name: the kind of number, as in the Phone app ("mobile", "home", "work")
    private func subtitle(for record: CallRecord, labels: [String: String]) -> String {
        guard let number = record.number else { return "phone" }
        return labels[CallDetail.key(number)] ?? "phone"
    }
}

/// One row of the Phone window: avatar, name, a grey line with the direction arrow, the day or time, and
/// the round call button
private struct CallRow: View {
    let title: String
    let subtitle: String
    let icon: String?
    let name: String?
    let missed: Bool
    let date: Date?
    let canCall: Bool
    let selected: Bool
    let select: () -> Void
    let call: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            RowAvatar(name: name, size: 36)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(missed ? Color.red : Color.primary)
                    .lineLimit(1)
                HStack(spacing: 3) {
                    if let icon { Image(systemName: icon).font(.system(size: 9, weight: .semibold)) }
                    Text(subtitle).lineLimit(1)
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            if let date {
                Text(Self.when(date))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Button(action: call) {
                Image(systemName: "phone.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(canCall ? Color.blue : Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .disabled(!canCall)
            .help("Call")
            .accessibilityLabel("Call \(title)")
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if canCall { call() } }
        .onTapGesture(perform: select)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.primary.opacity(0.09) : Color.clear)
                .padding(.horizontal, 4)
        )
    }

    /// The time for today's calls, the date for older ones
    private static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day(.twoDigits).month(.twoDigits).year(.twoDigits))
    }
}

/// Who is shown on the right of the Phone window
struct PhoneSelection: Equatable {
    var name: String?
    var number: String?
}

/// The right-hand column of the Phone window: the selected person large on a blue-violet backdrop, a Call
/// button, and that person's calls
private struct CallDetail: View {
    @ObservedObject var manager: CallManager
    let selection: PhoneSelection?
    let records: [CallRecord]

    /// How numbers are compared: their last ten digits, like the contacts index
    static func key(_ number: String) -> String {
        String(DialerModel.cleaned(number).filter(\.isNumber).suffix(10))
    }

    var body: some View {
        ZStack {
            if selection == nil {
                Rectangle().fill(Color.primary.opacity(0.1))
            } else {
                LinearGradient(colors: [Color(red: 0.75, green: 0.81, blue: 0.94), Color(red: 0.55, green: 0.61, blue: 0.85)],
                               startPoint: .top, endPoint: .bottom)
            }
            if let selection {
                // Scrolls when the window is too short for everything (the smallest size is 420 high)
                GeometryReader { geometry in
                    ScrollView {
                        details(for: selection)
                            .frame(minHeight: geometry.size.height, alignment: .top)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            } else {
                Text("No Selection")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func calls(for selection: PhoneSelection) -> [CallRecord] {
        guard let number = selection.number else { return [] }
        let wanted = Self.key(number)
        return records.filter { $0.number.map(Self.key) == wanted }
    }

    private func details(for selection: PhoneSelection) -> some View {
        let theirCalls = calls(for: selection)
        let canCall = manager.canDial && selection.number != nil
        return VStack(spacing: 14) {
            Spacer(minLength: 64)
            RowAvatar(name: selection.name, size: 96, translucent: true)
            Text(selection.name ?? selection.number ?? "Unknown Caller")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if selection.name != nil, let number = selection.number {
                Text(number).font(.system(size: 14)).foregroundStyle(.white.opacity(0.85))
            }
            Button {
                if let number = selection.number { manager.dial(number) }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .background(Circle().fill(Color.white.opacity(0.25)))
                    Text("Call").font(.system(size: 11)).foregroundStyle(.white)
                }
                .opacity(canCall ? 1 : 0.5)
            }
            .buttonStyle(.plain)
            .disabled(!canCall)
            .accessibilityLabel("Call")
            Spacer(minLength: 10)
            if !theirCalls.isEmpty { historyCard(theirCalls) }
        }
        .padding(20)
    }

    private func historyCard(_ calls: [CallRecord]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Call History")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            ForEach(Array(calls.prefix(6))) { record in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Self.title(record))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(record.kind == .missed || record.kind == .declined ? Color(red: 1, green: 0.8, blue: 0.8) : .white)
                        if let duration = Self.duration(record.duration) {
                            Text(duration).font(.system(size: 11)).foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    Spacer()
                    Text(record.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private static func title(_ record: CallRecord) -> String {
        switch record.kind {
        case .missed: return "Missed Call"
        case .declined: return "Declined Call"
        case .incoming: return "Incoming Call"
        case .outgoing: return "Outgoing Call"
        }
    }

    private static func duration(_ seconds: TimeInterval?) -> String? {
        guard let seconds, seconds >= 1 else { return nil }
        let whole = Int(seconds)
        if whole >= 3600 { return "\(whole / 3600) hr \((whole % 3600) / 60) min" }
        if whole >= 60 { return whole / 60 == 1 ? "1 minute" : "\(whole / 60) minutes" }
        return whole == 1 ? "1 second" : "\(whole) seconds"
    }
}

/// The blue-violet monogram circle of Contacts in the Phone app (a person for an unnamed caller)
private struct RowAvatar: View {
    let name: String?
    var size: CGFloat = 36
    /// A milky white circle, for use on the blue-violet backdrop
    var translucent = false

    var body: some View {
        ZStack {
            if translucent {
                Color.white.opacity(0.28)
            } else {
                LinearGradient(colors: [Color(red: 0.66, green: 0.71, blue: 0.88), Color(red: 0.47, green: 0.52, blue: 0.79)],
                               startPoint: .top, endPoint: .bottom)
            }
            if let initials {
                Text(initials).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(.white)
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.45)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private var initials: String? {
        guard let name, name.contains(where: \.isLetter) else { return nil }
        let letters = name.split(separator: " ").filter { $0.first?.isLetter == true }.prefix(2).compactMap(\.first).map(String.init)
        return letters.isEmpty ? nil : letters.joined().uppercased()
    }
}

/// The keypad, a popover from the keypad button like in the Phone app
private struct KeypadPopover: View {
    @ObservedObject var manager: CallManager
    @ObservedObject var model: DialerModel
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 6) {
                TextField("Enter a number", text: $model.number)
                    .textFieldStyle(.plain)
                    .font(.system(size: 26, weight: .light).monospacedDigit())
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
            .padding(.horizontal, 4)

            Keypad(size: 72) { digit in model.number.append(digit) }

            CircleButton(symbol: "phone.fill", tint: Color(red: 0.16, green: 0.80, blue: 0.25), help: "Call", size: 72, action: call)
                .opacity(canCall ? 1 : 0.4)
                .disabled(!canCall)

            if !manager.canDial {
                Text(manager.call == nil ? manager.statusDescription : "Already on a call")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 26)
        .frame(width: 340)
        .onAppear { fieldFocused = true }
    }

    private var canCall: Bool { manager.canDial && model.number.contains(where: \.isNumber) }

    private func call() {
        guard canCall else { return }
        manager.dial(model.number)
        model.number = ""
        model.showsKeypad = false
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
    var size: CGFloat = 52
    let onDigit: (String) -> Void

    private let keys: [(digit: String, letters: String)] = [
        ("1", ""), ("2", "ABC"), ("3", "DEF"),
        ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"),
        ("*", ""), ("0", "+"), ("#", ""),
    ]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(size + 4), spacing: size * 0.27), count: 3), spacing: size * 0.19) {
            ForEach(keys, id: \.digit) { key in
                Button {
                    onDigit(key.digit)
                } label: {
                    VStack(spacing: 0) {
                        Text(key.digit).font(.system(size: size * 0.4, weight: .regular))
                        Text(key.letters).font(.system(size: max(8, size * 0.15), weight: .semibold)).tracking(1.5).opacity(key.letters.isEmpty ? 0 : 0.7)
                    }
                    .frame(width: size, height: size)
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
    var size: CGFloat = 36
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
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

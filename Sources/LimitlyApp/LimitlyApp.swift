import AppKit
import Combine
import SwiftUI
import UserNotifications
import LimitlyCore

@main
struct LimitlyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings { SettingsView(settings: appDelegate.monitor.settings, sendTestAlert: appDelegate.monitor.sendTestAlert) }
    }
}

/// Single NSStatusItem with a manually-composed attributed title (icon,
/// percent, icon, percent) and one NSPopover for the dropdown.
///
/// Two prior approaches both broke: one `MenuBarExtra` label containing a
/// compound HStack (icon+text+"·"+icon+text) got silently truncated to its
/// first element, and two separate `MenuBarExtra` scenes each opened their
/// own full-content popover — clicking either could leave two duplicate
/// dropdowns open at once. A single hand-built NSStatusItem sidesteps both:
/// AppKit's NSAttributedString/NSTextAttachment title composition is the
/// same mechanism every other real menu-bar app already uses successfully.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let monitor = UsageMonitor()
    private let notificationDelegate = LimitlyNotificationDelegate()
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var snapshotCancellable: AnyCancellable?
    private var settingsCancellable: AnyCancellable?
    private var caffeineCancellable: AnyCancellable?
    /// What the status item currently shows; see `updateTitle`.
    private var displayedTitleKey: String?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = notificationDelegate
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        pop.delegate = self
        pop.contentViewController = NSHostingController(rootView: MenuContentView(monitor: monitor))
        popover = pop

        updateTitle()
        snapshotCancellable = monitor.$snapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateTitle() }
        caffeineCancellable = monitor.$isCaffeinated
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateTitle() } }
        // The title depends on more settings than the icon colour: display
        // mode and budgets change the number too, and `snapshot` no longer
        // republishes on a timer to pick that up.
        settingsCancellable = monitor.settings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateTitle() }
    }

    private func updateTitle() {
        guard let button = statusItem?.button else { return }
        // Setting the title redraws the status item, and most updates leave
        // the visible text exactly as it was.
        let key = AgentID.allCases.map { monitor.percentageText(for: $0) }.joined(separator: "|") + "|\(monitor.settings.iconColor)|\(monitor.isCaffeinated)"
        guard key != displayedTitleKey else { return }
        displayedTitleKey = key
        let font = NSFont.menuBarFont(ofSize: 0)
        let iconSize: CGFloat = 17

        let title = NSMutableAttributedString()
        for (index, agent) in AgentID.allCases.enumerated() {
            if index > 0 { title.append(NSAttributedString(string: "  ")) }
            let attachment = NSTextAttachment()
            // Fixed `iconSize` box for every agent — same reasoning as
            // `AgentGlyph`'s outer frame: an `NSTextAttachment` is laid out
            // by its `bounds` size, so a per-agent-scaled bounds (the
            // previous code) shifted everything after it in the title.
            attachment.image = AgentGlyphImages.centeredIcon(for: agent, colorMode: monitor.settings.iconColor, boxSize: iconSize)
            // Vertically centers the icon on the title's text baseline.
            let baselineOffset = (font.capHeight - iconSize) / 2
            attachment.bounds = CGRect(x: 0, y: baselineOffset, width: iconSize, height: iconSize)
            title.append(NSAttributedString(attachment: attachment))
            title.append(NSAttributedString(
                string: " \(monitor.percentageText(for: agent))",
                attributes: [.font: font]
            ))
        }
        if monitor.isCaffeinated,
           let cup = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "Keeping Mac awake") {
            cup.isTemplate = true
            let attachment = NSTextAttachment()
            attachment.image = cup
            let size = cup.size
            let height: CGFloat = 13
            let width = size.height > 0 ? size.width * height / size.height : height
            attachment.bounds = CGRect(x: 0, y: (font.capHeight - height) / 2, width: width, height: height)
            title.append(NSAttributedString(string: "  "))
            title.append(NSAttributedString(attachment: attachment))
        }
        button.attributedTitle = title
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button, let pop = popover else { return }
        if pop.isShown {
            closePopover()
        } else {
            monitor.setPopoverVisible(true)
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            startOutsideClickMonitor()
        }
    }

    private func closePopover() {
        popover?.performClose(nil)
        stopOutsideClickMonitor()
    }

    func popoverDidClose(_ notification: Notification) {
        monitor.setPopoverVisible(false)
        stopOutsideClickMonitor()
    }

    /// `NSPopover`'s built-in `.transient` auto-dismiss is driven by
    /// AppKit's own outside-click tracking, which is unreliable for an
    /// accessory (LSUIElement, no Dock icon) app — most visibly, a click in
    /// *another* app's window on a different fullscreen Space (the status
    /// item and its popover are visible there since status items float
    /// above every Space, but the click itself doesn't reliably register as
    /// "outside the popover" and the popover is left hanging open). Manual
    /// event monitors are the standard workaround: a global monitor catches
    /// clicks anywhere in any other app, and a local monitor catches clicks
    /// in this app's own other windows (e.g. Settings) — both just
    /// force-close the popover.
    private func startOutsideClickMonitor() {
        guard globalClickMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.closePopover()
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            // Exclude clicks on the popover's own content and on the status
            // item button — the button already toggles via its own action,
            // so closing it here too would immediately reopen it.
            let popoverWindow = self.popover?.contentViewController?.view.window
            let statusButtonWindow = self.statusItem?.button?.window
            if event.window !== popoverWindow && event.window !== statusButtonWindow {
                self.closePopover()
            }
            return event
        }
    }

    private func stopOutsideClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
    }
}

private final class LimitlyNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let workingDirectory = response.notification.request.content.userInfo[
                IdleNotificationUserInfo.workingDirectory
              ] as? String else { return }
        Task.detached { GhosttyController.focusTerminal(workingDirectory: workingDirectory) }
    }
}

private struct MenuContentView: View {
    @ObservedObject var monitor: UsageMonitor
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 7) {
                Image(systemName: "chart.bar.fill")
                    .foregroundStyle(.secondary)
                Text("Limitly")
                    .font(.title3.weight(.semibold))
            }

            ForEach(AgentID.allCases, id: \.self) { agent in
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        AgentGlyph(agent: agent, colorMode: monitor.settings.iconColor, size: 20)
                        Text(agent.displayName)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(monitor.percentageText(for: agent))
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(progressColor(for: agent))
                    }

                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.secondary.opacity(0.16))
                            Capsule()
                                .fill(progressColor(for: agent))
                                .frame(width: geometry.size.width * progressFraction(for: agent))
                        }
                    }
                    .frame(height: 7)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(monitor.usageText(for: agent))
                        if let reset = monitor.resetText(for: agent) {
                            Text(reset)
                        }
                        // Only appears once a source has gone quiet for longer
                        // than its own refresh cadence, so a number that is
                        // quietly hours old never passes for a live one.
                        if let freshness = monitor.freshnessText(for: agent) {
                            Label(freshness, systemImage: "clock.arrow.circlepath")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(11)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("Weekly usage", systemImage: "calendar")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                VStack(spacing: 0) {
                    ForEach(Array(AgentID.allCases.enumerated()), id: \.element) { index, agent in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                AgentGlyph(agent: agent, colorMode: monitor.settings.iconColor, size: 16)
                                Text(agent.displayName)
                                    .fontWeight(.medium)
                                Spacer()
                                Text(monitor.weeklyText(for: agent))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            if let reset = monitor.weeklyResetText(for: agent) {
                                Text(reset)
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 24)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)

                        if index < AgentID.allCases.count - 1 {
                            Divider()
                                .padding(.leading, 34)
                        }
                    }
                }
                .font(.caption)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            CaffeinateRow(settings: monitor.settings, isHolding: monitor.isCaffeinated)

            if let error = monitor.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    monitor.refresh(force: true)
                } label: {
                    if monitor.isRefreshing {
                        Label {
                            Text("Refresh")
                        } icon: {
                            ProgressView()
                                .controlSize(.small)
                        }
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(monitor.isRefreshing)

                Button {
                    // This is an LSUIElement (accessory) app — it has no Dock
                    // icon and never gets automatically activated, so the
                    // Settings scene opens *behind* whatever app is currently
                    // frontmost instead of on top. Activating first helps,
                    // but `openSettings()` constructs the window
                    // asynchronously (especially the very first call in a
                    // session), so the synchronous `activate()` here can
                    // still lose that race and leave the window created but
                    // buried. A short follow-up that re-activates and
                    // explicitly orders the window front — matched by
                    // `.titled` style mask, which uniquely picks out the
                    // Settings window since every other window this app
                    // creates (the popover, the borderless alert banner) is
                    // deliberately not titled — closes that gap. See
                    // `bringSettingsWindowToFront()` for the fullscreen case.
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                    bringSettingsWindowToFront()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        NSApp.activate(ignoringOtherApps: true)
                        bringSettingsWindowToFront()
                    }
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                }

                Spacer()

                Button("Quit Limitly") {
                    NSApplication.shared.terminate(nil)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 344)
    }

    // Deliberately grounded in the real used fraction, not
    // `monitor.percentageText`'s displayed number — the "Show percentage
    // as: Remaining" setting inverts the printed text, but a progress bar
    // and its severity color must always reflect actual usage, or a user
    // in "Remaining" mode would see a reassuring green, mostly-empty bar
    // while sitting at 95% used.
    private func progressFraction(for agent: AgentID) -> CGFloat {
        CGFloat(min(max(monitor.usedFraction(for: agent) ?? 0, 0), 100) / 100)
    }

    private func progressColor(for agent: AgentID) -> Color {
        guard let percentage = monitor.usedFraction(for: agent) else { return .secondary }
        if percentage >= 90 { return .red }
        if percentage >= 70 { return .orange }
        return .green
    }

    private func bringSettingsWindowToFront() {
        guard let window = NSApp.windows.first(where: { $0.styleMask.contains(.titled) }) else { return }
        // `.canJoinAllSpaces` only extends to ordinary Spaces — a Space
        // occupied by *another app's* fullscreen window is isolated and
        // doesn't honor it, so the window never actually appeared there.
        // `.moveToActiveSpace` is the flag for exactly this: relocate the
        // window to whichever Space the user is currently on (fullscreen
        // or not) each time this app is activated, instead of asking that
        // Space to display a window that already lives elsewhere. Apple's
        // docs call `.canJoinAllSpaces`/`.moveToActiveSpace` mutually
        // exclusive, so this replaces rather than merges into whatever was
        // set before.
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        // This runs twice (an immediate attempt, then a 0.15s follow-up in
        // case the first lost the race with window construction) — only
        // fade in on whichever call actually finds it not yet visible, so
        // a successful first attempt doesn't get a pointless second
        // fade-from-0 flicker from the follow-up.
        let wasVisible = window.isVisible
        if !wasVisible { window.alphaValue = 0 }
        window.makeKeyAndOrderFront(nil)
        guard !wasVisible else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }
}

/// Quick "keep the Mac awake" switch; see `CaffeinateMode`.
private struct CaffeinateRow: View {
    @ObservedObject var settings: SettingsStore
    let isHolding: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isHolding ? "cup.and.saucer.fill" : "cup.and.saucer")
                .foregroundStyle(isHolding ? Color.orange : Color.secondary)
                .frame(width: 18)
            Text("Keep Mac awake")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Picker("Keep Mac awake", selection: $settings.caffeinate) {
                ForEach(CaffeinateMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .onChange(of: settings.caffeinate) { _, _ in settings.save() }
        }
        .help("Stops idle sleep, like `caffeinate -i`. \"While agents work\" holds while Claude Code or Codex logs keep changing, plus 10 minutes. The display can still sleep, and closing the lid still sleeps the Mac.")
    }
}

/// Per-agent glyphs. Ships as generic SF Symbols so the repository stays
/// free of any third-party trademarked artwork; a developer's own local
/// checkout can drop PNGs into `Resources/` (gitignored, never published —
/// see .gitignore) to use nicer icons on their own machine only.
private struct AgentGlyph: View {
    let agent: AgentID
    let colorMode: IconColorMode
    var size: CGFloat = 19

    var body: some View {
        let renderedSize = size * AgentGlyphImages.sizeMultiplier(for: agent)
        Image(nsImage: AgentGlyphImages.image(for: agent, colorMode: colorMode))
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: renderedSize, height: renderedSize)
            // Fixed outer slot, same width for every agent regardless of
            // `renderedSize` — this frame just centers the (possibly
            // bigger/smaller) glyph inside it. Sizing the *outer* frame by
            // renderedSize instead (the previous code) fed a different
            // width into the enclosing HStack per agent, which shifted
            // every element after it — Claude's icon+text visibly sat
            // further right than Codex's in the same card layout.
            .frame(width: size, height: size)
            .accessibilityLabel(agent.displayName)
    }
}

private enum AgentGlyphImages {
    static let claudeBase = localOverride(named: "ClaudeIcon") ?? symbolImage(named: "sparkle", accessibilityDescription: "Claude")
    /// The official Codex mark's local PNG override bakes a lit-3D-sphere
    /// shading gradient into its own alpha channel (verified pixel-by-pixel:
    /// not ordinary antialiasing, and not recoverable as a flat silhouette
    /// by any per-pixel filter — thresholding produces a "moon phase" cutout
    /// because part of the shading genuinely fades to near-zero alpha same
    /// as the true background). Rather than load that file's pixels, its
    /// mere presence is used as an opt-in signal for a small hand-drawn flat
    /// vector mark instead, which sidesteps the problem entirely.
    static let codexBase = hasLocalOverride(named: "CodexIcon") ? codexVectorGlyph() : symbolImage(named: "chevron.left.forwardslash.chevron.right", accessibilityDescription: "Codex")

    /// `.automatic` keeps the image a template (macOS adapts it to light/dark
    /// menu bars); `.black`/`.white` bake in a specific color instead, so it
    /// stays fixed regardless of menu bar appearance.
    static func image(for agent: AgentID, colorMode: IconColorMode) -> NSImage {
        let base = agent == .claude ? claudeBase : codexBase
        switch colorMode {
        case .automatic: return base
        case .black: return tinted(base, color: .black)
        case .white: return tinted(base, color: .white)
        }
    }

    /// The Claude mark (a thin sparkle/asterisk) has much more built-in
    /// transparent padding around its silhouette than the Codex mark (a
    /// disc that nearly fills its canvas), so at matching frame sizes
    /// Claude visibly renders smaller. Scaling its frame up compensates —
    /// the extra padding scales with it, but so does the visible glyph.
    static func sizeMultiplier(for agent: AgentID) -> CGFloat { agent == .claude ? 1.4 : 0.9 }

    /// Composites the glyph, scaled by `sizeMultiplier`, centered onto a
    /// fixed `boxSize` × `boxSize` canvas — used for `NSTextAttachment`
    /// (menu bar title), where the drawn image and the attachment's layout
    /// footprint are the same size, unlike SwiftUI's `AgentGlyph`, which can
    /// nest two independently-sized frames instead.
    static func centeredIcon(for agent: AgentID, colorMode: IconColorMode, boxSize: CGFloat) -> NSImage {
        let source = image(for: agent, colorMode: colorMode)
        let renderedSize = boxSize * sizeMultiplier(for: agent)
        let inset = (boxSize - renderedSize) / 2
        let result = NSImage(size: NSSize(width: boxSize, height: boxSize))
        result.lockFocus()
        source.draw(in: NSRect(x: inset, y: inset, width: renderedSize, height: renderedSize), from: .zero, operation: .sourceOver, fraction: 1.0)
        result.unlockFocus()
        result.isTemplate = source.isTemplate
        return result
    }

    /// `destinationIn` masks the tint color by `image`'s own alpha channel.
    private static func tinted(_ image: NSImage, color: NSColor) -> NSImage {
        let size = image.size
        let result = NSImage(size: size)
        result.lockFocus()
        color.set()
        NSRect(origin: .zero, size: size).fill()
        image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .destinationIn, fraction: 1.0)
        result.unlockFocus()
        result.isTemplate = false
        return result
    }

    private static func symbolImage(named name: String, accessibilityDescription: String) -> NSImage {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription) else {
            return NSImage(size: NSSize(width: 1, height: 1))
        }
        image.isTemplate = true
        return image
    }

    /// `#filePath` resolves to this exact source file's absolute path on the
    /// machine that compiled it, so this only ever finds anything on a
    /// from-source local build — never in a build from a fresh clone, and
    /// never bundled into anything distributed.
    private static func localOverride(named name: String) -> NSImage? {
        let sourceDirectory = (#filePath as NSString).deletingLastPathComponent
        let path = "\(sourceDirectory)/Resources/\(name).png"
        guard FileManager.default.fileExists(atPath: path), let image = NSImage(contentsOfFile: path) else { return nil }
        image.isTemplate = true
        return image
    }

    /// Same from-source-only local check as `localOverride`, but only
    /// tests for the file's presence — the caller draws its own glyph
    /// rather than loading this file's pixels. See `codexBase`.
    private static func hasLocalOverride(named name: String) -> Bool {
        let sourceDirectory = (#filePath as NSString).deletingLastPathComponent
        return FileManager.default.fileExists(atPath: "\(sourceDirectory)/Resources/\(name).png")
    }

    /// A small flat vector nod to the Codex mark — a scalloped "cloud" blob
    /// (the real icon's outline, built from overlapping circles rather than
    /// a plain disc) with a left-of-center chevron and trailing bar punched
    /// out, evoking a terminal prompt (`>_`). Every pixel is either fully
    /// opaque or fully transparent, so it tints and downscales cleanly at
    /// any menu-bar size, unlike the shaded PNG it replaces (see
    /// `codexBase`). Punching the glyph out of the blob (rather than
    /// drawing it in a second color) is the standard technique for a
    /// single-tint template icon, matching how the original reads as a
    /// light glyph on a colored blob.
    private static func codexVectorGlyph() -> NSImage {
        let canvas = NSSize(width: 88, height: 88)
        let image = NSImage(size: canvas)
        image.lockFocus()

        NSColor.black.setFill()
        let center = NSPoint(x: 44, y: 44)
        let mainRadius: CGFloat = 27
        NSBezierPath(ovalIn: NSRect(x: center.x - mainRadius, y: center.y - mainRadius, width: mainRadius * 2, height: mainRadius * 2)).fill()
        let bumpCount = 8
        let bumpRadius: CGFloat = 15
        let bumpDistance: CGFloat = 27
        for i in 0..<bumpCount {
            let angle = (CGFloat(i) / CGFloat(bumpCount)) * 2 * .pi + .pi / 2
            let x = center.x + bumpDistance * cos(angle)
            let y = center.y + bumpDistance * sin(angle)
            NSBezierPath(ovalIn: NSRect(x: x - bumpRadius, y: y - bumpRadius, width: bumpRadius * 2, height: bumpRadius * 2)).fill()
        }

        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSColor.black.setStroke()
        NSColor.black.setFill()

        let chevron = NSBezierPath()
        chevron.move(to: NSPoint(x: 26, y: 58))
        chevron.line(to: NSPoint(x: 43, y: 44))
        chevron.line(to: NSPoint(x: 26, y: 30))
        chevron.lineWidth = 9
        chevron.lineCapStyle = .round
        chevron.lineJoinStyle = .round
        chevron.stroke()

        NSBezierPath(roundedRect: NSRect(x: 48, y: 27, width: 20, height: 8), xRadius: 4, yRadius: 4).fill()

        NSGraphicsContext.current?.compositingOperation = .sourceOver
        image.unlockFocus()
        image.isTemplate = true
        return image
    }
}

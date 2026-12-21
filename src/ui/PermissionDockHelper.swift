import AppKit
import CoreGraphics
import SwiftUI

enum DockPermissionKind {
    case screenRecording
    case accessibility

    @MainActor
    var title: String {
        let l = L10n.shared
        switch self {
        case .screenRecording: return l.s("屏幕录制授权", "Screen Recording Permission")
        case .accessibility:   return l.s("辅助功能授权", "Accessibility Permission")
        }
    }

    @MainActor
    var idleHint: String {
        let l = L10n.shared
        switch self {
        case .screenRecording: return l.s("拖入上方「屏幕录制」列表并开启", "Drag into the Screen Recording list & enable")
        case .accessibility:   return l.s("拖入上方「辅助功能」列表并开启", "Drag into the Accessibility list & enable")
        }
    }

    @MainActor
    var draggingHint: String {
        L10n.shared.s("松手放入上方列表即可", "Drop onto the list above")
    }

    @MainActor
    var successText: String {
        let l = L10n.shared
        switch self {
        case .screenRecording: return l.s("屏幕录制已授权", "Screen Recording Granted")
        case .accessibility:   return l.s("辅助功能已授权", "Accessibility Granted")
        }
    }

    var accentColor: Color {
        switch self {
        case .screenRecording: return Color(red: 0.08, green: 0.45, blue: 0.99)
        case .accessibility:   return Color(red: 0.30, green: 0.34, blue: 0.95)
        }
    }

    var accentNSColor: NSColor {
        switch self {
        case .screenRecording: return NSColor(calibratedRed: 0.08, green: 0.45, blue: 0.99, alpha: 1.0)
        case .accessibility:   return NSColor(calibratedRed: 0.30, green: 0.34, blue: 0.95, alpha: 1.0)
        }
    }

    var isGranted: Bool {
        var snap = SkyProStatusSnapshot()
        sdCorePollSnapshot(&snap)
        switch self {
        case .screenRecording: return snap.screenRecordingGranted != 0
        case .accessibility:   return snap.accessibilityGranted != 0
        }
    }
}

@MainActor
final class DockHelperState: ObservableObject {
    @Published var isHovered = false
    @Published var isDragging = false
    @Published var isGrantedSuccess = false
    @Published var dockedAbove = false
}

// MARK: - Clean, Bold Animated Upward Arrow

private struct BigDirectionArrowView: View {
    let accent: Color
    let flipDown: Bool
    let isSuccess: Bool
    @State private var bounce = false

    var body: some View {
        ZStack {
            Circle()
                .fill((isSuccess ? Color(red: 0.05, green: 0.68, blue: 0.44) : accent).opacity(0.14))
                .frame(width: 44, height: 44)

            if isSuccess {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(Color(red: 0.05, green: 0.68, blue: 0.44))
            } else {
                Image(systemName: flipDown ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(accent)
                    .offset(y: bounce ? (flipDown ? 3.5 : -3.5) : (flipDown ? -2.0 : 2.0))
            }
        }
        .frame(width: 46, height: 46)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.72).repeatForever(autoreverses: true)) {
                bounce = true
            }
        }
    }
}

// MARK: - Solid White Draggable App Chip (writes public.file-url for SkyPro.app)

final class DraggableAppChipNSView: NSView, NSDraggingSource {
    private var mouseDownEvent: NSEvent?
    private weak var state: DockHelperState?
    private let accentNSColor: NSColor
    private var isHoveredLocal = false
    private var isDraggingLocal = false

    init(frame frameRect: NSRect, state: DockHelperState, accent: NSColor) {
        self.state = state
        self.accentNSColor = accent
        super.init(frame: frameRect)
        wantsLayer = true

        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHoveredLocal = true
        needsDisplay = true
        Task { @MainActor [weak state] in state?.isHovered = true }
    }

    override func mouseExited(with event: NSEvent) {
        isHoveredLocal = false
        needsDisplay = true
        Task { @MainActor [weak state] in state?.isHovered = false }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()

        let bgRect = bounds.insetBy(dx: 1.0, dy: 1.0)
        let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: 11, yRadius: 11)
        if isDraggingLocal {
            NSColor(calibratedRed: 0.86, green: 0.93, blue: 1.00, alpha: 1.0).setFill()
        } else if isHoveredLocal {
            NSColor(calibratedRed: 0.92, green: 0.96, blue: 1.00, alpha: 1.0).setFill()
        } else {
            NSColor(calibratedRed: 0.96, green: 0.98, blue: 1.00, alpha: 1.0).setFill()
        }
        bgPath.fill()

        accentNSColor.setStroke()
        bgPath.lineWidth = (isHoveredLocal || isDraggingLocal) ? 2.0 : 1.5
        if !isHoveredLocal && !isDraggingLocal {
            let pattern: [CGFloat] = [5.0, 3.0]
            bgPath.setLineDash(pattern, count: 2, phase: 0)
        }
        bgPath.stroke()

        let iconRect = NSRect(x: 8, y: (bounds.height - 30) * 0.5, width: 30, height: 30)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: iconRect, xRadius: 7, yRadius: 7).addClip()
        (NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName))?.draw(in: iconRect)
        NSGraphicsContext.restoreGraphicsState()

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .bold),
            .foregroundColor: NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .bold),
            .foregroundColor: accentNSColor
        ]
        ("Skypro.app" as NSString).draw(at: NSPoint(x: 44, y: 23), withAttributes: titleAttrs)
        let subText = MainActor.assumeIsolated { L10n.shared.s("按住拖上去 ↑", "Drag up ↑") }
        (subText as NSString).draw(at: NSPoint(x: 44, y: 7), withAttributes: subAttrs)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
        NSCursor.openHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = mouseDownEvent else { return }
        let dx = event.locationInWindow.x - down.locationInWindow.x
        let dy = event.locationInWindow.y - down.locationInWindow.y
        guard hypot(dx, dy) >= 2.5 else { return }
        mouseDownEvent = nil

        let appURL = Bundle.main.bundleURL as NSURL
        let dragItem = NSDraggingItem(pasteboardWriter: appURL)
        let previewSize = NSSize(width: 52, height: 52)
        let previewImg = NSImage(size: previewSize, flipped: false) { r in
            NSBezierPath(roundedRect: r.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12).addClip()
            (NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName))?.draw(in: r.insetBy(dx: 2, dy: 2))
            return true
        }
        let localPt = convert(down.locationInWindow, from: nil)
        dragItem.setDraggingFrame(
            NSRect(x: localPt.x - 26, y: localPt.y - 26, width: 52, height: 52),
            contents: previewImg
        )
        beginDraggingSession(with: [dragItem], event: down, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        isDraggingLocal = true
        needsDisplay = true
        Task { @MainActor [weak state] in state?.isDragging = true }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        NSCursor.arrow.set()
        isDraggingLocal = false
        isHoveredLocal = false
        needsDisplay = true
        Task { @MainActor [weak state] in
            state?.isDragging = false
            state?.isHovered = false
        }
    }
}

private struct DraggableAppChipRepresentable: NSViewRepresentable {
    let state: DockHelperState
    let accent: NSColor
    let lang: ResolvedLanguage

    func makeNSView(context: Context) -> DraggableAppChipNSView {
        DraggableAppChipNSView(frame: NSRect(x: 0, y: 0, width: 132, height: 46), state: state, accent: accent)
    }

    func updateNSView(_ nsView: DraggableAppChipNSView, context: Context) {
        nsView.needsDisplay = true
    }
}

// MARK: - Clean, Solid White Dock Content View (Zero Transparency, Big Upward Arrow)

private struct PermissionDockCardView: View {
    let kind: DockPermissionKind
    @ObservedObject var state: DockHelperState
    @ObservedObject private var l10n = L10n.shared
    let onClose: () -> Void

    private let inkPrimary   = Color(red: 0.06, green: 0.09, blue: 0.16)
    private let inkSecondary = Color(red: 0.30, green: 0.36, blue: 0.45)

    var body: some View {
        HStack(spacing: 12) {
            BigDirectionArrowView(
                accent: kind.accentColor,
                flipDown: state.dockedAbove,
                isSuccess: state.isGrantedSuccess
            )

            VStack(alignment: .leading, spacing: 2.5) {
                Text(state.isGrantedSuccess ? kind.successText : kind.title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(state.isGrantedSuccess ? Color(red: 0.04, green: 0.62, blue: 0.38) : inkPrimary)

                Text(state.isGrantedSuccess
                     ? l10n.s("权限已生效", "Permission active")
                     : (state.isDragging ? kind.draggingHint : kind.idleHint))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if !state.isGrantedSuccess {
                DraggableAppChipRepresentable(state: state, accent: kind.accentNSColor, lang: l10n.lang)
                    .frame(width: 132, height: 46)
            }

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16.5))
                    .foregroundStyle(Color(red: 0.62, green: 0.68, blue: 0.76))
            }
            .buttonStyle(.plain)
            .help(l10n.s("关闭引导", "Dismiss"))
        }
        .padding(.horizontal, 14)
        .frame(width: 472, height: 68)
        .background(Color.white)
        .preferredColorScheme(.light)
    }
}

// MARK: - Solid Opaque AppKit Card Container (guarantees 100% opaque white on all macOS versions)

private final class OpaqueWhiteCardContainer: NSView {
    private let borderColor: NSColor

    init(frame frameRect: NSRect, borderColor: NSColor) {
        self.borderColor = borderColor
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.cornerRadius = 16
        layer?.masksToBounds = true
        layer?.borderWidth = 2.0
        layer?.borderColor = borderColor.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { true }
}

// MARK: - 60fps Spring-Physics System Settings Dock Tracker

@MainActor
final class PermissionDockController {
    static let shared = PermissionDockController()

    private let panelW: CGFloat = 472
    private let panelH: CGFloat = 68

    private var panel: NSPanel?
    private var state = DockHelperState()
    private var trackTimer: Timer?
    private var currentKind: DockPermissionKind?
    private var onGrantedCallback: (() -> Void)?

    private var hasInitialPosition = false
    private var curX: CGFloat = 0
    private var curY: CGFloat = 0
    private var velX: CGFloat = 0
    private var velY: CGFloat = 0
    private var cachedTargetX: CGFloat = 0
    private var cachedTargetY: CGFloat = 0
    private var hasCachedRect = false
    private var frameCounter = 0
    private var launchGraceFrames = 0
    private var celebrating = false
    private var celebrationTask: Task<Void, Never>?
    private var grantPollCounter = 0
    private let grantPollIntervalFrames = 6 // ~10 Hz TCC poll instead of 60 Hz

    func show(for kind: DockPermissionKind, onGranted: @escaping () -> Void) {
        dismiss()
        currentKind = kind
        onGrantedCallback = onGranted
        state = DockHelperState()
        hasInitialPosition = false
        hasCachedRect = false
        frameCounter = 0
        velX = 0
        velY = 0
        launchGraceFrames = 120 // 2s grace while System Settings comes to front
        celebrating = false
        grantPollCounter = grantPollIntervalFrames - 1 // poll on the first tick

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelW, height: panelH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Pure opaque solid white card with native macOS crisp window drop shadow (ZERO transparency!)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .popUpMenu
        p.appearance = NSAppearance(named: .aqua)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = false
        p.alphaValue = 1.0

        let container = OpaqueWhiteCardContainer(
            frame: NSRect(x: 0, y: 0, width: panelW, height: panelH),
            borderColor: kind.accentNSColor
        )
        let host = NSHostingView(rootView: PermissionDockCardView(kind: kind, state: state) { [weak self] in
            self?.dismiss()
        })
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        if #available(macOS 13.3, *) {
            host.safeAreaRegions = []
        }
        container.addSubview(host)
        p.contentView = container
        panel = p

        stepSpringFollow(snapImmediately: true)

        trackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        if let timer = trackTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func dismiss() {
        celebrationTask?.cancel()
        celebrationTask = nil
        trackTimer?.invalidate()
        trackTimer = nil
        panel?.orderOut(nil)
        panel = nil
        currentKind = nil
        onGrantedCallback = nil
        hasInitialPosition = false
        celebrating = false
        grantPollCounter = 0
    }

    private func tick() {
        guard let kind = currentKind else { return }

        // Auto-dismiss once System Settings has been closed/quit so the 60Hz timer never leaks.
        if launchGraceFrames == 0 && !celebrating && (frameCounter % 30 == 0) {
            let settingsRunning = !NSRunningApplication
                .runningApplications(withBundleIdentifier: "com.apple.systempreferences")
                .filter { !$0.isTerminated }
                .isEmpty
            if !settingsRunning {
                dismiss()
                return
            }
        }

        // Poll TCC state at ~10 Hz and skip while the helper is irrelevant/hidden.
        grantPollCounter += 1
        if grantPollCounter >= grantPollIntervalFrames {
            grantPollCounter = 0
            if !celebrating && isHelperRelevantForGrantPoll() && kind.isGranted {
                celebrating = true
                state.isGrantedSuccess = true
                let cb = onGrantedCallback
                onGrantedCallback = nil
                cb?()

                celebrationTask?.cancel()
                celebrationTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    guard !Task.isCancelled, let self = self, self.celebrating else { return }
                    self.dismiss()
                }
            }
        }

        stepSpringFollow(snapImmediately: !hasInitialPosition)
    }

    private func isHelperRelevantForGrantPoll() -> Bool {
        if launchGraceFrames > 0 { return true }
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        return frontBundle == "com.apple.systempreferences" || frontBundle == "com.skypro.app"
    }

    private func stepSpringFollow(snapImmediately: Bool) {
        guard let panel = panel else { return }

        if launchGraceFrames > 0 { launchGraceFrames -= 1 }
        frameCounter += 1

        // Only stay visible while System Settings or Skypro itself is active (never ghost over Terminal/IDE!)
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let relevantAppActive = (frontBundle == "com.apple.systempreferences" || frontBundle == "com.skypro.app")
        if !relevantAppActive && launchGraceFrames == 0 {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            hasCachedRect = false
            return
        }

        // Throttle CGWindowListCopyWindowInfo IPC to 15Hz (every 4th frame) while keeping 60fps spring glide!
        if snapImmediately || !hasCachedRect || (frameCounter % 4 == 0) {
            guard let settingsRect = findSystemSettingsWindowRect() else {
                hasCachedRect = false
                if panel.isVisible {
                    panel.orderOut(nil)
                }
                return
            }

            let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
            let primaryH = primaryScreen?.frame.height ?? 900
            let appKitX = settingsRect.origin.x
            let appKitBottomY = primaryH - (settingsRect.origin.y + settingsRect.height)

            var tx = appKitX + (settingsRect.width - panelW) * 0.5
            var ty = appKitBottomY - panelH - 10
            var isAbove = false

            let anchorPt = NSPoint(x: appKitX + settingsRect.width * 0.5, y: appKitBottomY + settingsRect.height * 0.5)
            let screen = NSScreen.screens.first(where: { $0.frame.contains(anchorPt) }) ?? NSScreen.main
            if let vf = screen?.visibleFrame {
                if ty < vf.minY + 8 {
                    ty = appKitBottomY + settingsRect.height + 10
                    isAbove = true
                }
                tx = max(vf.minX + 12, min(tx, vf.maxX - panelW - 12))
                ty = max(vf.minY + 8, min(ty, vf.maxY - panelH - 8))
            }

            cachedTargetX = tx
            cachedTargetY = ty
            hasCachedRect = true
            if state.dockedAbove != isAbove {
                state.dockedAbove = isAbove
            }
        }

        let targetX = cachedTargetX
        let targetY = cachedTargetY

        if snapImmediately || !hasInitialPosition {
            curX = targetX
            curY = targetY
            velX = 0
            velY = 0
            hasInitialPosition = true
            panel.alphaValue = 1.0
            panel.setFrameOrigin(NSPoint(x: round(curX), y: round(curY)))
            panel.orderFront(nil)
            return
        }

        let dt: CGFloat = 1.0 / 60.0
        let stiffness: CGFloat = 320.0
        let damping: CGFloat   = 28.0

        let ax = (targetX - curX) * stiffness - velX * damping
        let ay = (targetY - curY) * stiffness - velY * damping
        velX += ax * dt
        velY += ay * dt
        curX += velX * dt
        curY += velY * dt

        if abs(targetX - curX) < 0.35 && abs(velX) < 1.0 { curX = targetX; velX = 0 }
        if abs(targetY - curY) < 0.35 && abs(velY) < 1.0 { curY = targetY; velY = 0 }

        let nextPt = NSPoint(x: round(curX), y: round(curY))
        if abs(panel.frame.origin.x - nextPt.x) >= 0.5 || abs(panel.frame.origin.y - nextPt.y) >= 0.5 {
            panel.setFrameOrigin(nextPt)
        }

        panel.alphaValue = 1.0
        if !panel.isVisible {
            panel.orderFront(nil)
        }
    }

    private func findSystemSettingsWindowRect() -> CGRect? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
        guard let app = apps.first, !app.isHidden else { return nil }
        let settingsPid = app.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        var bestRect: CGRect?
        var bestArea: CGFloat = 0
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32, pid == settingsPid else { continue }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else { continue }
            var rect = CGRect.zero
            if CGRectMakeWithDictionaryRepresentation(boundsDict, &rect),
               rect.width >= 360, rect.height >= 260 {
                let area = rect.width * rect.height
                if area > bestArea {
                    bestArea = area
                    bestRect = rect
                }
            }
        }
        return bestRect
    }
}

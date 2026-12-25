import AppKit
import SwiftUI

// MARK: - Bright Minimal Light-Mode Palette

private enum SkyTheme {
    static let canvasTop     = Color(red: 0.988, green: 0.992, blue: 1.000)
    static let canvasBottom  = Color(red: 0.950, green: 0.970, blue: 0.998)
    static let cardFill      = Color.white
    static let cardBorder    = Color(red: 0.87, green: 0.91, blue: 0.96)
    static let panelBorder   = Color(red: 0.80, green: 0.86, blue: 0.94)
    static let inkPrimary    = Color(red: 0.08, green: 0.11, blue: 0.18)
    static let inkSecondary  = Color(red: 0.42, green: 0.47, blue: 0.56)
    static let inkTertiary   = Color(red: 0.56, green: 0.61, blue: 0.69)
    static let skyBlue       = Color(red: 0.10, green: 0.46, blue: 0.99)
    static let emerald       = Color(red: 0.05, green: 0.68, blue: 0.45)
    static let crimson       = Color(red: 0.85, green: 0.20, blue: 0.24)
    static let indigo        = Color(red: 0.36, green: 0.38, blue: 0.96)
}

enum SkyProWindowMetrics {
    static let width: CGFloat        = 372
    static let cornerRadius: CGFloat = 16
}

// MARK: - Reusable Light-Mode Components

private struct StatusPill: View {
    let text: String
    let ready: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(ready ? SkyTheme.emerald : Color(red: 0.94, green: 0.58, blue: 0.14))
                .frame(width: 6.5, height: 6.5)
            Text(text)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(ready ? SkyTheme.emerald : Color(red: 0.76, green: 0.44, blue: 0.06))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4.5)
        .background(
            Capsule(style: .continuous)
                .fill(ready
                      ? SkyTheme.emerald.opacity(0.12)
                      : Color(red: 0.99, green: 0.94, blue: 0.85))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            ready
                                ? SkyTheme.emerald.opacity(0.30)
                                : Color(red: 0.94, green: 0.72, blue: 0.36).opacity(0.45),
                            lineWidth: 0.9
                        )
                )
        )
        .fixedSize(horizontal: true, vertical: true)
    }
}

private struct BrightCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(SkyTheme.cardFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(SkyTheme.cardBorder, lineWidth: 1)
                    )
            )
            .shadow(color: Color(red: 0.12, green: 0.24, blue: 0.48).opacity(0.05), radius: 6, x: 0, y: 2)
    }
}

// MARK: - Root SwiftUI Menu-Bar Anchored Panel (Auto-Sized, Zero Clipping)

struct SkyProRootView: View {
    @ObservedObject var vm: SkyProViewModel
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        VStack(spacing: 11) {
            headerBar

            // STRICT GATE LOGIC:
            // Show disclaimer on first launch (or when opened from menu);
            // otherwise only reveal the 2 switches AFTER all 3 prerequisites pass.
            if vm.isDisclaimerVisible {
                disclaimerCard
            } else if vm.allReady {
                unlockedDashboard
            } else {
                setupGateView
            }

            if !vm.isDisclaimerVisible && vm.updateDownloadState.showsCard {
                updateDownloadCard
            }

            if !vm.isDisclaimerVisible, let toast = vm.toastMessage, !toast.isEmpty {
                toastBanner(message: toast, triggersUpdate: vm.toastTriggersUpdate && vm.availableUpdateVersion != nil && !vm.updateDownloadState.isBusy)
            }

            footerBar
        }
        .padding(.top, 14)
        .padding(.horizontal, 14)
        .padding(.bottom, 13)
        .frame(width: SkyProWindowMetrics.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: SkyProWindowMetrics.cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [SkyTheme.canvasTop, SkyTheme.canvasBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: SkyProWindowMetrics.cornerRadius, style: .continuous)
                        .strokeBorder(SkyTheme.panelBorder, lineWidth: 1)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: SkyProWindowMetrics.cornerRadius, style: .continuous))
        .preferredColorScheme(.light)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            if let appIcon = NSApp.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .shadow(color: Color(red: 0.06, green: 0.16, blue: 0.40).opacity(0.15), radius: 4, x: 0, y: 1.5)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text("Skypro")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(SkyTheme.inkPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text("v\(vm.appVersion)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(SkyTheme.inkTertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if !vm.isDisclaimerVisible, let newVer = vm.availableUpdateVersion {
                        headerUpdatePill(version: newVer)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                Text(headerSubtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SkyTheme.inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if !vm.disclaimerAccepted {
                StatusPill(
                    text: l10n.s("免责声明", "Notice"),
                    ready: false
                )
            } else {
                StatusPill(
                    text: vm.allReady ? l10n.s("已就绪", "Ready") : l10n.s("未就绪", "Setup"),
                    ready: vm.allReady
                )
            }
        }
    }

    private var headerSubtitle: String {
        if !vm.disclaimerAccepted {
            return l10n.s("请阅读并确认使用声明", "Review disclaimer to continue")
        }
        if vm.showingDisclaimer {
            return l10n.s("软件免责声明与中立定位", "Software disclaimer")
        }
        return vm.allReady
            ? l10n.s("底层镜像 · 内核虚拟 HID", "Window Mirror · Kernel HID")
            : l10n.s("完成授权后自动解锁开关", "Complete setup to unlock")
    }

    // MARK: - Disclaimer Card (First-Launch Gate & Anytime Viewer)

    private var disclaimerCard: some View {
        BrightCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(SkyTheme.skyBlue)
                    Text(l10n.s("免责声明", "Disclaimer"))
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(SkyTheme.inkPrimary)
                    Spacer()
                }

                Text(l10n.s(
                    "本软件不针对任何特定软件或平台，仅在 macOS 系统边界提供更底层的通用画面获取与内核虚拟点击输入能力。",
                    "Skypro does not target any specific third-party software or platform. It only provides lower-level general-purpose screen mirroring and kernel HID input at the macOS boundary."
                ))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(SkyTheme.skyBlue)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 9.5)
                .padding(.vertical, 7.5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(SkyTheme.skyBlue.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(SkyTheme.skyBlue.opacity(0.20), lineWidth: 0.8)
                        )
                )

                VStack(alignment: .leading, spacing: 6) {
                    disclaimerBullet(
                        title: l10n.s("中立通用 · 零 Hook", "Neutral & Zero-Hook"),
                        detail: l10n.s(
                            "不针对、不逆向、不注入也不修改任何第三方应用，免关 SIP，100% 本地运行。",
                            "Never hooks, injects into, reverse-engineers, or modifies any third-party app. SIP stays enabled; 100% local."
                        )
                    )
                    disclaimerBullet(
                        title: l10n.s("合法合规 · 责任自负", "Lawful Use & Responsibility"),
                        detail: l10n.s(
                            "仅供自有设备技术研究、无障碍与合规自动化使用；请自行遵守法律法规及第三方软件条款，一切使用后果由使用者自行承担。",
                            "For personal research, accessibility, and lawful automation on devices you own. Users are solely responsible for compliance and any consequences."
                        )
                    )
                    disclaimerBullet(
                        title: l10n.s("开源按「现状」提供", "Provided \"AS IS\" (MIT)"),
                        detail: l10n.s(
                            "基于 MIT 协议开源，不对任何特定第三方软件的兼容性或特定用途作担保。",
                            "Open-sourced under MIT without warranty of any kind or guarantee of compatibility with specific apps."
                        )
                    )
                }

                HStack(spacing: 8) {
                    if !vm.disclaimerAccepted {
                        Button(action: { vm.acceptDisclaimer() }) {
                            Text(l10n.s("同意并继续", "Agree & Continue"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(SkyTheme.skyBlue)
                                        .shadow(color: SkyTheme.skyBlue.opacity(0.24), radius: 3, x: 0, y: 1.5)
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button(action: { vm.quitApp() }) {
                            Text(l10n.s("退出", "Quit"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(SkyTheme.inkSecondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(Color.white)
                                        .overlay(Capsule().strokeBorder(SkyTheme.cardBorder, lineWidth: 1))
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button(action: { vm.closeDisclaimer() }) {
                            Text(l10n.s("我知道了", "Close"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(SkyTheme.skyBlue)
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 12.5)
            .padding(.vertical, 11)
        }
    }

    private func disclaimerBullet(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(SkyTheme.inkTertiary)
                .frame(width: 4, height: 4)
                .padding(.top, 5.5)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(SkyTheme.inkPrimary)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(SkyTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - State A: Setup Gate (NO switches exposed until all 3 pass)

    private var setupGateView: some View {
        BrightCard {
            VStack(spacing: 0) {
                prerequisiteRow(
                    symbol: "rectangle.dashed.badge.record",
                    tint: SkyTheme.skyBlue,
                    title: l10n.s("屏幕录制", "Screen Recording"),
                    subtitle: vm.screenRecordingReady
                        ? l10n.s("已就绪", "Ready")
                        : l10n.s("点右侧授权，可把图标直接拖进列表", "Click Grant, or drag Skypro in"),
                    ready: vm.screenRecordingReady,
                    buttonTitle: l10n.s("去授权", "Grant"),
                    busy: false,
                    action: { vm.authorizeScreenRecording() }
                )

                Divider().padding(.horizontal, 13).opacity(0.55)

                prerequisiteRow(
                    symbol: "hand.raised.fingers.spread.fill",
                    tint: SkyTheme.indigo,
                    title: l10n.s("辅助功能", "Accessibility"),
                    subtitle: vm.accessibilityReady
                        ? l10n.s("已就绪", "Ready")
                        : l10n.s("点右侧授权，可把图标直接拖进列表", "Click Grant, or drag Skypro in"),
                    ready: vm.accessibilityReady,
                    buttonTitle: l10n.s("去授权", "Grant"),
                    busy: false,
                    action: { vm.authorizeAccessibility() }
                )

                Divider().padding(.horizontal, 13).opacity(0.55)

                prerequisiteRow(
                    symbol: "cpu.fill",
                    tint: SkyTheme.emerald,
                    title: l10n.s("内核虚拟 HID 驱动", "Kernel Virtual HID"),
                    subtitle: vm.driverSubStatus,
                    ready: vm.vhidReady,
                    buttonTitle: vm.driverActionTitle,
                    busy: vm.isDriverBusy,
                    action: { vm.installOrAuthorizeVHID() }
                )
            }
        }
    }

    private func prerequisiteRow(
        symbol: String,
        tint: Color,
        title: String,
        subtitle: String,
        ready: Bool,
        buttonTitle: String,
        busy: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill((ready ? SkyTheme.emerald : tint).opacity(0.13))
                    .frame(width: 32, height: 32)
                Image(systemName: symbol)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(ready ? SkyTheme.emerald : tint)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SkyTheme.inkPrimary)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(ready ? SkyTheme.emerald : SkyTheme.inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if ready {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13.5))
                    Text(l10n.s("已就绪", "Ready"))
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundStyle(SkyTheme.emerald)
            } else if busy {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 60)
            } else {
                Button(action: action) {
                    Text(buttonTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(SkyTheme.skyBlue)
                                .shadow(color: SkyTheme.skyBlue.opacity(0.24), radius: 3, x: 0, y: 1.5)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - State B: Unlocked Minimal Control Dashboard (2 Core Independent Switches)

    private var unlockedDashboard: some View {
        BrightCard {
            VStack(spacing: 0) {
                featureSwitchRow(
                    symbol: "rectangle.on.rectangle",
                    tint: SkyTheme.skyBlue,
                    title: l10n.s("防截屏窗口镜像", "Window Mirror"),
                    badge: nil,
                    subtitle: mirrorSubtitle,
                    isOn: Binding(
                        get: { vm.mirrorEnabled },
                        set: { vm.setMirrorEnabled($0) }
                    )
                )

                Divider().padding(.horizontal, 13).opacity(0.55)

                featureSwitchRow(
                    symbol: "cpu.fill",
                    tint: SkyTheme.emerald,
                    title: l10n.s("内核虚拟 HID", "Kernel Virtual HID"),
                    badge: "IOHID",
                    subtitle: vhidSubtitle,
                    isOn: Binding(
                        get: { vm.vhidInputEnabled },
                        set: { vm.setVHIDInputEnabled($0) }
                    )
                )
            }
        }
    }

    private func featureSwitchRow(
        symbol: String,
        tint: Color,
        title: String,
        badge: String?,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        let active = isOn.wrappedValue
        return HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                    .fill(active ? tint.opacity(0.14) : Color(red: 0.94, green: 0.95, blue: 0.97))
                    .frame(width: 34, height: 34)
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(active ? tint : SkyTheme.inkSecondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SkyTheme.inkPrimary)
                    if let badge = badge {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(active ? tint : SkyTheme.inkTertiary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(active ? tint.opacity(0.13) : Color(red: 0.93, green: 0.94, blue: 0.96))
                            )
                    }
                }
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(active ? tint : SkyTheme.inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.regular)
                .tint(tint)
                .labelsHidden()
        }
        .padding(.horizontal, 12.5)
        .padding(.vertical, 10.5)
    }

    private var mirrorSubtitle: String {
        if !vm.mirrorEnabled {
            return l10n.s("已暂停", "Paused")
        }
        if vm.protectedWindows > 0 {
            let n = vm.protectedWindows
            return l10n.s("运行中 · 已镜像 \(n) 个窗口", "Active · \(n) window\(n > 1 ? "s" : "") mirrored")
        }
        return l10n.s("运行中 · 自动识别防截屏窗口", "Active · Watching protected windows")
    }

    private var vhidSubtitle: String {
        if !vm.vhidInputEnabled {
            return l10n.s("已暂停", "Paused")
        }
        return l10n.s("运行中 · 原生内核硬件事件", "Active · Native kernel hardware events")
    }

    // MARK: - Header Update Pill & Built-In Multi-Threaded Download Card

    @ViewBuilder
    private func headerUpdatePill(version: String) -> some View {
        let pillSpec: (symbol: String, label: String, color: Color, helpText: String) = {
            switch vm.updateDownloadState {
            case .downloading(_, let p):
                let pct = Int((p.fraction * 100.0).rounded())
                return ("arrow.down.circle.fill", "\(pct)%", SkyTheme.skyBlue,
                        l10n.s("正在多线程下载 v\(version)", "Downloading v\(version)…"))
            case .verifying:
                return ("checkmark.shield.fill", l10n.s("校验", "Verify"), SkyTheme.indigo,
                        l10n.s("正在校验 SHA-256", "Verifying SHA-256…"))
            case .downloaded:
                return ("checkmark.circle.fill", l10n.s("安装", "Install"), SkyTheme.emerald,
                        l10n.s("点击安装 v\(version) 并重启", "Click to install v\(version) and restart"))
            case .installing:
                return ("arrow.triangle.2.circlepath", l10n.s("安装中", "Install…"), SkyTheme.emerald,
                        l10n.s("正在安装更新…", "Installing update…"))
            case .failed:
                return ("arrow.clockwise.circle.fill", l10n.s("重试", "Retry"), SkyTheme.crimson,
                        l10n.s("下载失败，点击重试", "Download failed — click to retry"))
            case .idle:
                return ("arrow.down.circle.fill", "v\(version)", SkyTheme.skyBlue,
                        l10n.s("发现新版本 v\(version)，点击内置多线程直接下载", "Update v\(version) — click to download directly"))
            }
        }()

        Button(action: { vm.startUpdateDownload() }) {
            HStack(spacing: 2.5) {
                Image(systemName: pillSpec.symbol)
                    .font(.system(size: 9.5))
                Text(pillSpec.label)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(Capsule(style: .continuous).fill(pillSpec.color))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(vm.updateDownloadState.isBusy)
        .help(pillSpec.helpText)
    }

    private var updateDownloadCard: some View {
        BrightCard {
            VStack(alignment: .leading, spacing: 7) {
                switch vm.updateDownloadState {
                case .downloading(let ver, let p):
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(SkyTheme.skyBlue)
                        Text(l10n.s("正在下载 v\(ver) · \(p.activeThreads) 线程", "Downloading v\(ver) · \(p.activeThreads) threads"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(SkyTheme.inkPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(Int((p.fraction * 100.0).rounded()))%")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(SkyTheme.skyBlue)
                        Button(action: { vm.cancelUpdateDownload() }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(SkyTheme.inkTertiary)
                        }
                        .buttonStyle(.plain)
                        .help(l10n.s("取消下载", "Cancel download"))
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(SkyTheme.skyBlue.opacity(0.14))
                            Capsule(style: .continuous)
                                .fill(SkyTheme.skyBlue)
                                .frame(width: max(6, geo.size.width * CGFloat(p.fraction)))
                        }
                    }
                    .frame(height: 5.5)

                    HStack {
                        Text("\(formatByteSize(p.bytesReceived)) / \(formatByteSize(p.totalBytes))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(SkyTheme.inkSecondary)
                        Spacer()
                        if p.bytesPerSecond > 1 {
                            Text(formatSpeed(p.bytesPerSecond))
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(SkyTheme.skyBlue)
                        }
                    }

                case .verifying(let ver):
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(l10n.s("正在校验 v\(ver) SHA-256 完整性…", "Verifying v\(ver) SHA-256…"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SkyTheme.inkPrimary)
                            .lineLimit(1)
                        Spacer()
                    }

                case .downloaded(let ver, _, let verified):
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13.5))
                            .foregroundStyle(SkyTheme.emerald)
                        Text(verified
                             ? l10n.s("v\(ver) 已下载 · SHA-256 校验通过", "v\(ver) ready · SHA-256 verified")
                             : l10n.s("v\(ver) 已下载完成", "v\(ver) downloaded"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(SkyTheme.inkPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button(action: { vm.dismissUpdateCard() }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(SkyTheme.inkTertiary)
                                .padding(3)
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 7) {
                        Button(action: { vm.installDownloadedUpdate() }) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(l10n.s("立即安装并重启", "Install & Restart"))
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4.5)
                            .background(Capsule(style: .continuous).fill(SkyTheme.emerald))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button(action: { vm.revealDownloadedUpdate() }) {
                            HStack(spacing: 3.5) {
                                Image(systemName: "folder")
                                    .font(.system(size: 10.5))
                                Text(l10n.s("访达中显示", "Show in Finder"))
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(SkyTheme.inkSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.white)
                                    .overlay(Capsule().strokeBorder(SkyTheme.cardBorder, lineWidth: 1))
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer()
                    }

                case .installing(let ver):
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(l10n.s("正在安装 v\(ver) 并重启…", "Installing v\(ver) and restarting…"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SkyTheme.inkPrimary)
                            .lineLimit(1)
                        Spacer()
                    }

                case .failed(let ver, let msg):
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(SkyTheme.crimson)
                        Text(l10n.s("下载 v\(ver) 失败：\(msg)", "v\(ver) download failed: \(msg)"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(SkyTheme.crimson)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button(action: { vm.dismissUpdateCard() }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(SkyTheme.inkTertiary)
                                .padding(3)
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 7) {
                        Button(action: { vm.startUpdateDownload() }) {
                            Text(l10n.s("重试下载", "Retry"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Capsule(style: .continuous).fill(SkyTheme.skyBlue))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button(action: { vm.openUpdateDownloadPage() }) {
                            Text(l10n.s("网页下载", "Open Releases"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(SkyTheme.inkSecondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(Color.white)
                                        .overlay(Capsule().strokeBorder(SkyTheme.cardBorder, lineWidth: 1))
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer()
                    }

                case .idle:
                    EmptyView()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9.5)
        }
    }

    private func formatByteSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1.0 {
            return String(format: "%.2f MB", mb)
        }
        return String(format: "%.0f KB", Double(bytes) / 1024.0)
    }

    private func formatSpeed(_ bps: Double) -> String {
        let mbps = bps / (1024.0 * 1024.0)
        if mbps >= 1.0 {
            return String(format: "%.1f MB/s", mbps)
        }
        return String(format: "%.0f KB/s", bps / 1024.0)
    }

    // MARK: - Full-Width Non-Truncating Toast Banner

    @ViewBuilder
    private func toastBanner(message: String, triggersUpdate: Bool) -> some View {
        let bannerContent = HStack(spacing: 7) {
            Image(systemName: triggersUpdate ? "arrow.down.circle.fill" : "info.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(triggersUpdate ? SkyTheme.skyBlue : SkyTheme.inkSecondary)
            Text(message)
                .font(.system(size: 11.5, weight: triggersUpdate ? .semibold : .medium))
                .foregroundStyle(triggersUpdate ? SkyTheme.skyBlue : SkyTheme.inkPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7.5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(triggersUpdate
                      ? SkyTheme.skyBlue.opacity(0.10)
                      : Color(red: 0.93, green: 0.95, blue: 0.99))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            triggersUpdate
                                ? SkyTheme.skyBlue.opacity(0.24)
                                : SkyTheme.cardBorder,
                            lineWidth: 0.9
                        )
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

        if triggersUpdate {
            Button(action: { vm.startUpdateDownload() }) {
                bannerContent
            }
            .buttonStyle(.plain)
        } else {
            bannerContent
        }
    }

    // MARK: - Minimal Footer (Compact Non-Truncating Status + Test + Copy Logs + Menu)

    private var footerBar: some View {
        HStack(spacing: 7) {
            footerLeadingStatus

            Spacer(minLength: 4)

            if !vm.isDisclaimerVisible && !vm.allReady && !vm.screenRecordingReady {
                Button(action: { vm.restartApp() }) {
                    Text(l10n.s("重启生效", "Restart"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SkyTheme.skyBlue)
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 4)
                        .background(
                            Capsule(style: .continuous)
                                .fill(SkyTheme.skyBlue.opacity(0.10))
                        )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }

            if !vm.isDisclaimerVisible {
                Button(action: { vm.toggleTestLab() }) {
                    HStack(spacing: 3.5) {
                        Image(systemName: vm.isTestLabRunning ? "xmark.circle.fill" : "scope")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(vm.isTestLabRunning
                             ? l10n.s("关闭测试", "Close Test")
                             : l10n.s("测试", "Test"))
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(vm.isTestLabRunning ? SkyTheme.crimson : SkyTheme.skyBlue)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(vm.isTestLabRunning ? SkyTheme.crimson.opacity(0.11) : SkyTheme.skyBlue.opacity(0.10))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(
                                        vm.isTestLabRunning ? SkyTheme.crimson.opacity(0.28) : Color.clear,
                                        lineWidth: 0.8
                                    )
                            )
                    )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(vm.isTestLabRunning
                      ? l10n.s("关闭内置测试窗口", "Close built-in test window")
                      : l10n.s("打开内置测试窗口（防截屏与 HID 来源对比）", "Open built-in test window (anti-screenshot & HID source detector)"))

                Button(action: { vm.copyRecentLogs() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(l10n.s("复制日志", "Copy Logs"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(SkyTheme.inkSecondary)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white)
                            .overlay(Capsule().strokeBorder(SkyTheme.cardBorder, lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }

            Menu {
                if let newVer = vm.availableUpdateVersion {
                    Button(l10n.s("多线程直接下载 v\(newVer)", "Download v\(newVer) Directly")) {
                        vm.startUpdateDownload()
                    }
                    .disabled(vm.updateDownloadState.isBusy)
                    Divider()
                }

                if !vm.allReady {
                    Button(l10n.s("刷新状态", "Refresh Status")) { vm.manualRefresh() }
                    Divider()
                }

                Menu(l10n.s("语言 / Language", "Language / 语言")) {
                    Button(action: { l10n.setLanguage(.auto) }) {
                        if l10n.setting == .auto {
                            Label(l10n.systemAutoLabel, systemImage: "checkmark")
                        } else {
                            Text(l10n.systemAutoLabel)
                        }
                    }
                    Button(action: { l10n.setLanguage(.zh) }) {
                        if l10n.setting == .zh {
                            Label("简体中文", systemImage: "checkmark")
                        } else {
                            Text("简体中文")
                        }
                    }
                    Button(action: { l10n.setLanguage(.en) }) {
                        if l10n.setting == .en {
                            Label("English", systemImage: "checkmark")
                        } else {
                            Text("English")
                        }
                    }
                }

                Button(l10n.s("免责声明", "Disclaimer")) {
                    vm.openDisclaimer()
                }
                .disabled(vm.isDisclaimerVisible)

                Button(l10n.s("检查更新…", "Check for Updates…")) {
                    vm.checkForUpdates(userInitiated: true)
                }
                .disabled(vm.isCheckingUpdates)

                Button(action: { vm.setAutoCheckUpdates(!vm.autoCheckUpdates) }) {
                    if vm.autoCheckUpdates {
                        Label(l10n.s("自动检查更新", "Auto Check for Updates"), systemImage: "checkmark")
                    } else {
                        Text(l10n.s("自动检查更新", "Auto Check for Updates"))
                    }
                }

                Divider()
                Button(vm.isTestLabRunning
                       ? l10n.s("关闭测试面板", "Close Test Lab")
                       : l10n.s("打开测试面板 (SkyproTester)", "Open Test Lab (SkyproTester)")) {
                    vm.toggleTestLab()
                }
                Button(l10n.s("复制运行日志", "Copy Logs")) { vm.copyRecentLogs() }
                Button(l10n.s("打开日志文件", "Open Log File")) { vm.openPrivateLog() }
                Divider()
                Button(l10n.s("一键卸载内核驱动…", "Uninstall Kernel Driver…")) { vm.requestUninstallVHID() }
                    .disabled(vm.isDriverBusy)
                Divider()
                Button(l10n.s("重启 Skypro", "Restart Skypro")) { vm.restartApp() }
                Button(l10n.s("退出 Skypro", "Quit Skypro")) { vm.quitApp() }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(SkyTheme.inkSecondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var footerLeadingStatus: some View {
        if !vm.disclaimerAccepted {
            Text(l10n.s("MIT 开源 · 100% 本地运行", "MIT Open Source · 100% Local"))
                .font(.system(size: 11))
                .foregroundStyle(SkyTheme.inkSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        } else if vm.showingDisclaimer {
            Text(l10n.s("MIT 开源 · 100% 本地运行", "MIT Open Source · 100% Local"))
                .font(.system(size: 11))
                .foregroundStyle(SkyTheme.inkSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            let compactFooter = (!vm.allReady && !vm.screenRecordingReady)
            if let newVer = vm.availableUpdateVersion {
                switch vm.updateDownloadState {
                case .idle:
                    Button(action: { vm.startUpdateDownload() }) {
                        HStack(spacing: 3.5) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 10.5))
                            Text(compactFooter
                                 ? l10n.s("更新", "Update")
                                 : l10n.s("下载 v\(newVer)", "Update v\(newVer)"))
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(SkyTheme.skyBlue)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(SkyTheme.skyBlue.opacity(0.10))
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(l10n.s("点击内置多线程直接下载 Skypro v\(newVer)", "Click to download Skypro v\(newVer) directly"))
                case .downloading(_, let p):
                    Text(compactFooter
                         ? "\(Int((p.fraction * 100.0).rounded()))%"
                         : l10n.s("下载中 \(Int((p.fraction * 100.0).rounded()))%", "Downloading \(Int((p.fraction * 100.0).rounded()))%"))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(SkyTheme.skyBlue)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                case .verifying:
                    Text(l10n.s("校验中", "Verifying"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SkyTheme.indigo)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                case .downloaded:
                    Button(action: { vm.installDownloadedUpdate() }) {
                        HStack(spacing: 3.5) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11))
                            Text(compactFooter
                                 ? l10n.s("安装", "Install")
                                 : l10n.s("安装 v\(newVer)", "Install v\(newVer)"))
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(SkyTheme.emerald)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                case .installing:
                    Text(l10n.s("安装中", "Installing"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SkyTheme.emerald)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                case .failed:
                    Button(action: { vm.startUpdateDownload() }) {
                        Text(compactFooter ? l10n.s("重试", "Retry") : l10n.s("下载失败 · 重试", "Failed · Retry"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(SkyTheme.crimson)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                Text(footerStatusText)
                    .font(.system(size: 11))
                    .foregroundStyle(SkyTheme.inkSecondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var footerStatusText: String {
        if !vm.allReady {
            return l10n.s("等待授权", "Setup")
        }
        if vm.mirrorEnabled && vm.vhidInputEnabled {
            return l10n.s("运行正常", "Running")
        }
        if vm.mirrorEnabled {
            return l10n.s("仅镜像", "Mirror Only")
        }
        if vm.vhidInputEnabled {
            return l10n.s("仅虚拟 HID", "HID Only")
        }
        return l10n.s("已暂停", "Paused")
    }
}

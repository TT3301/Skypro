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
    static let width: CGFloat        = 356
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
            // Only reveal the 2 switches AFTER all 3 prerequisites pass.
            if vm.allReady {
                unlockedDashboard
            } else {
                setupGateView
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
                HStack(spacing: 5.5) {
                    Text("Skypro")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(SkyTheme.inkPrimary)
                    Text("v\(vm.appVersion)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(SkyTheme.inkTertiary)

                    if let newVer = vm.availableUpdateVersion {
                        Button(action: { vm.openUpdateDownloadPage() }) {
                            HStack(spacing: 2.5) {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.system(size: 9.5))
                                Text("v\(newVer)")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Capsule(style: .continuous).fill(SkyTheme.skyBlue))
                        }
                        .buttonStyle(.plain)
                        .help(l10n.s("发现新版本 v\(newVer)，点击前往下载", "Update v\(newVer) available — click to download"))
                    }
                }
                Text(vm.allReady
                     ? l10n.s("底层镜像 · 内核虚拟 HID", "Window Mirror · Kernel HID")
                     : l10n.s("完成授权后自动解锁开关", "Complete setup to unlock"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(SkyTheme.inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            StatusPill(
                text: vm.allReady ? l10n.s("已就绪", "Ready") : l10n.s("未就绪", "Setup"),
                ready: vm.allReady
            )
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
                        : l10n.s("点右侧授权，可把图标直接拖进列表", "Click Grant, or drag Skypro into the list"),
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
                        : l10n.s("点右侧授权，可把图标直接拖进列表", "Click Grant, or drag Skypro into the list"),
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

    // MARK: - Minimal Footer (Copy Logs + Compact Menu with Language & Update)

    private var footerBar: some View {
        HStack(spacing: 7) {
            Text(footerStatusText)
                .font(.system(size: 11))
                .foregroundStyle(SkyTheme.inkSecondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if !vm.allReady && !vm.screenRecordingReady {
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

            Menu {
                if let newVer = vm.availableUpdateVersion {
                    Button(l10n.s("下载新版本 v\(newVer)…", "Download v\(newVer)…")) {
                        vm.openUpdateDownloadPage()
                    }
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
                Menu(l10n.s("实验性功能", "Experimental")) {
                    Button(action: { vm.setHumanizeMouseEnabled(!vm.humanizeMouseEnabled) }) {
                        if vm.humanizeMouseEnabled {
                            Label(
                                l10n.s("[实验性] 拟人鼠标轨迹（抖动 · 过冲）", "[Experimental] Humanized Cursor (Jitter · Overshoot)"),
                                systemImage: "checkmark"
                            )
                        } else {
                            Text(l10n.s("[实验性] 拟人鼠标轨迹（抖动 · 过冲）", "[Experimental] Humanized Cursor (Jitter · Overshoot)"))
                        }
                    }
                    .disabled(!vm.allReady)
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

    private var footerStatusText: String {
        if let toast = vm.toastMessage, !toast.isEmpty {
            return toast
        }
        if !vm.allReady {
            return l10n.s("3 项就绪后自动解锁", "3 items required to unlock")
        }
        if vm.mirrorEnabled && vm.vhidInputEnabled {
            return vm.humanizeMouseEnabled
                ? l10n.s("运行正常 · 实验性拟人", "Running · Exp. Humanize")
                : l10n.s("运行正常", "Running")
        }
        if vm.mirrorEnabled {
            return vm.humanizeMouseEnabled
                ? l10n.s("镜像 + 实验性拟人", "Mirror + Exp. Humanize")
                : l10n.s("仅镜像运行中", "Mirror Only")
        }
        if vm.vhidInputEnabled {
            return vm.humanizeMouseEnabled
                ? l10n.s("虚拟 HID + 实验性拟人", "HID + Exp. Humanize")
                : l10n.s("仅虚拟 HID 运行中", "HID Only")
        }
        if vm.humanizeMouseEnabled {
            return l10n.s("仅实验性拟人运行中", "Exp. Humanize Only")
        }
        return l10n.s("已暂停", "Paused")
    }
}

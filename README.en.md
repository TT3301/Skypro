<div align="center">

<img src="docs/assets/logo.png" width="92" height="92" alt="Skypro Logo" />

# Skypro

**Prevent target apps from detecting AI Computer Use clicks & input on macOS — 100% zero hooks.**<br/>
*Zero Hooks · Zero Process Injection · SIP Enabled · Pure Kernel Virtual HID · Apple Silicon (`arm64`)*

[![macOS](https://img.shields.io/badge/macOS-13%20Ventura%20%7C%2014%20Sonoma%20%7C%2015%20Sequoia%2B-000000?logo=apple&logoColor=white)](#supported-macos--requirements)
[![Arch](https://img.shields.io/badge/Arch-Apple%20Silicon%20(arm64)-2563EB)](#supported-macos--requirements)
[![Input](https://img.shields.io/badge/Input-Kernel%20DriverKit%20Virtual%20HID-0D9488)](#architecture)
[![License](https://img.shields.io/badge/License-MIT-4F46E5)](LICENSE)
[![Disclaimer](https://img.shields.io/badge/Notice-Disclaimer-64748B)](#disclaimer)

[简体中文](README.md) | **English**

</div>

---

## Architecture

![Skypro Architecture — Behind-Window Mirroring & Kernel Virtual HID](docs/assets/architecture-exploded.webp)

- **Window Mirroring (Left)** — Scans `sharingType = none` windows on an E-Core thread, captures pixels via `SkyLight`, and renders a click-through `readOnly` mirror directly underneath (`NSWindowBelow`). Hides instantly during drags; throttles in the background.
- **Kernel Virtual HID (Right)** — Drops synthetic `CGEvent` input (including `MouseMoved`) in a 3-layer P-Core RT EventTap and re-emits genuine USB HID reports from `IOHID / DriverKit` (`Karabiner-DriverKit-VirtualHIDDevice v9.0.0`). Physical hardware events pass through in `<100 ns`.

---

## Key Features

- **Undetectable AI Computer Use (Zero Hooks)** — Prevents apps clicked by AI Computer Use from detecting synthetic automation, with **zero hooks, zero dylib injection, and zero target-app modification** (SIP stays enabled).
- **Pure Kernel Virtual HID** — Synthetic input is re-emitted natively inside macOS `IOHID / DriverKit` with zero user-space event spoofing.
- **Strict 3-Gate Lock** — Actively requests **Screen Recording**, **Accessibility**, and **Kernel Virtual HID** on launch; stays locked until all three pass.
- **Full UUID Path Isolation** — Every path outside `/Applications/Skypro.app` is UUID-randomized:
  - Control socket: `$TMPDIR/<uuid>.sock` (`0600`, UUID generated once on first launch)
  - Bridge socket: `/Library/Application Support/<uuid>/b.sock` (`0600`, root-owned UUID directory + mutual `getpeereid` UID auth)
  - App logs: `~/Library/Logs/<uuid>/<uuid>.log` (`0700` / `0600`)
  - System support, LaunchDaemons & daemon logs: randomized UUIDs at install time
- **Architecture**: **Swift (SwiftUI) + Objective-C/C Hybrid** — Native macOS SwiftUI frontend with System Settings docked drag-to-grant permission helper, paired with a zero-overhead `-O3` Objective-C/C real-time engine.
- **Independent Switches and 3-State Icon** — Independently toggle **Window Mirror** and **Kernel Virtual HID** in the popover (status bar plane shows hollow `0/2`, half-filled `1/2`, or solid `2/2`), with a single **Enable All / Pause All** menu toggle. Strictly obeys **"never false-kill"** (never blocks macOS volume/brightness keys or third-party IME modifier events).
- **Built-In Lifecycle-Bound Test Panel** — Click **Test** in the popover to open the embedded independent test window (single download, zero extra permissions); the button flips to **Close Test** while active and exits automatically with Skypro.
- **Hardened IPC & Supply Chain** — Owner-only `0600` + `getpeereid` peer-UID authentication on both control and bridge sockets; pinned **SHA-256 + Apple notarized Team ID** verification for the bundled driver `.pkg`; manifest-aware uninstall preserves pre-existing standalone Karabiner installations.
- **Centralized macOS Compatibility Layer** — OS-version-specific policies (such as `0x4` on macOS 13–14 vs `0x5` on macOS 15+ / 26+ window capture and media-key handling) are centrally managed in [`docs/COMPATIBILITY.md`](docs/COMPATIBILITY.md).
- **Triple Anti-Stick Safety** — Physical click or `Esc` resets virtual HID immediately; idle watchdog auto-releases stuck buttons (1.5s) & keys (3.0s); clean reset on exit.

---

## Supported macOS & Requirements

| Item | Requirement |
|---|---|
| **macOS** | **macOS 13 Ventura, macOS 14 Sonoma, macOS 15 Sequoia+** |
| **Architecture** | **Apple Silicon (`arm64`)** — M1 / M2 / M3 / M4 |
| **SIP** | **Stays Enabled** (no SIP disable required) |
| **Permissions** | Screen Recording + Accessibility |
| **Kernel Driver** | [Karabiner-DriverKit-VirtualHIDDevice](https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice) v9.0.0 (built-in one-click install & uninstall) |

---

## Disclaimer

> **Skypro does not target any specific third-party application or platform. It only provides lower-level general-purpose screen capture mirroring and kernel HID input capabilities.**

1. **Neutral, General-Purpose Scope** — Skypro is a general-purpose macOS system utility. It **does not target, tailor to, reverse-engineer, hook, inject into, or modify any specific third-party software or service**. Solely with the user's explicit macOS permissions (Screen Recording, Accessibility, and an Apple-notarized Kernel Virtual HID driver), it provides lower-level window frame mirroring and kernel virtual HID pointer/keyboard event relay at the OS boundary—with SIP enabled and 100% local execution.
2. **Lawful Use & User Responsibility** — This project is intended strictly for personal technical research, accessibility assistance, and lawful desktop automation testing on devices you own or are authorized to use. Users are solely responsible for complying with applicable laws and the terms of service of any software or platform they interact with. The authors and contributors assume no liability for any direct or indirect consequences (including account restrictions, service suspension, data loss, or third-party disputes) arising from use or misuse of this software.
3. **Provided "AS IS"** — Skypro is open-sourced under the MIT License on an "AS IS" basis, without warranty of any kind, express or implied, including compatibility with any specific third-party application.

---

## Quick Start

1. Download **`Skypro-v0.0.7-macOS-arm64.zip`** from [Releases](https://github.com/tu95/Skypro/releases), unzip, and drag to `/Applications`.
2. Launch `Skypro.app`, grant **Screen Recording** & **Accessibility**, and click **Install** for the Kernel Virtual HID driver.
3. Approve the driver in **System Settings → General → Login Items & Extensions → Driver Extensions**, then click **Test** in the panel to verify anti-screenshot and kernel HID before/after yourself.

If Gatekeeper warns on an ad-hoc build:

```bash
xattr -cr /Applications/Skypro.app
```

### Complete Uninstall

Open the Skypro panel and choose **`⋯` → Uninstall Kernel Driver…**, or run:

```bash
sudo /Applications/Skypro.app/Contents/Resources/uninstall_vhid.sh
```

---

## Build & Test

```bash
./build.sh        # Build all-in-one Skypro.app (with built-in test panel) & SkyproHIDBridge
make test         # Keymap, Karabiner v9 loopback, randomized socket & classifier unit tests
make test-ui      # Offscreen log window checks in a macOS GUI session, no input events
make pointer-check # Compare pointer event delivery with virtual HID on and off
make pointer-check POINTER_MODE=vhid # Measure with virtual HID already enabled, no switching
make e2e          # 32-case live E2E suite (click "Test" in Skypro first)
```

`make test-ui` checks log order, colors, scrolling and file integrity with 1,200 records, then verifies selection, the 3,000-record paused history limit and clearing. The timing covers log processing in the test window only. Pointer latency and display frame rate require separate measurements.

`make pointer-check` requires an existing Input Monitoring grant. With Skypro running, leave the mirror setting unchanged. Move the pointer on the desktop in both virtual HID modes, switching manually. The probe reads timestamps and application status without recording coordinates or changing settings. It stops at 300 samples per mode or 90 seconds. The results measure event age at the system listener and exclude display latency.

---

## Roadmap

- [x] **SwiftUI + ObjC/C Hybrid Architecture** — Native SwiftUI frontend + zero-overhead C/Objective-C real-time engine.
- [x] **Offline Bundled Notarized Driver** — Pre-bundled `Karabiner-DriverKit-VirtualHIDDevice-9.0.0.pkg` for zero-network one-click install & uninstall.
- [ ] **First-Party DriverKit `.dext`** — Independent self-signed Skypro DriverKit virtual HID extension once Apple `com.apple.developer.driverkit.family.hid.virtual.device` entitlement is approved.

---

## Developers & Contributors

Thank you to everyone who has contributed to Skypro:

- [@tu95](https://github.com/tu95) — Creator & Maintainer
- [@sangcodex](https://github.com/sangcodex) — Driver verification & atomic cache, PR CI workflow, install/uninstall script & pipe deadlock fixes (PR #1, #2, #6, #7)
- [@Astro0701](https://github.com/Astro0701) — macOS 15+ window-capture mirroring fix, IPC/socket hardening & core state-machine stability (PR #4)
- [@hnzqcxy](https://github.com/hnzqcxy) (Zoss) — Restored macOS system volume & brightness key response (PR #8)
- [@yishu-ziyu](https://github.com/yishu-ziyu) (yishu) — Pass through standard macOS Input Method synthetic events to prevent stuck virtual modifiers (PR #9)
- [@wmc837911722-del](https://github.com/wmc837911722-del) — Menu bar panel version comparison, locale caching & placement optimization ideas (Issue #13, PR #14)

---

## Acknowledgments

Skypro's Kernel Virtual HID pipeline bundles and builds upon **[Karabiner-DriverKit-VirtualHIDDevice](https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice)** (`v9.0.0`), an Apple-notarized open-source macOS DriverKit virtual HID extension created by **Fumihiko Takayama ([pqrs-org](https://github.com/pqrs-org))** and generously released into the public domain. Deep gratitude to the Karabiner-Elements project for making SIP-safe kernel-level virtual HID possible on modern macOS.

---

## Docs & License

- [macOS Compatibility Matrix](docs/COMPATIBILITY.md) · [Contributing & Design Rules](CONTRIBUTING.md) · [Kernel Virtual HID Guide](docs/KERNEL_VHID.md) · [Control Socket RPC](docs/CONTROL_API.md)
- 100% local execution, zero telemetry. Licensed under [MIT](LICENSE).

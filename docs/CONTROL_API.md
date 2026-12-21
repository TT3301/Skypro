# Skypro Local Control API (UUID-Isolated Socket)

To avoid leaving any static, fingerprintable socket paths in `/tmp`, **Skypro generates a cryptographically random UUID Unix domain socket path on first launch** inside the current user's private macOS temporary directory (`$TMPDIR/<uuid>.sock`, mode `0600`), verifies every incoming client via `getpeereid()` (same user UID or root only), and cleans it up on exit.

---

## Discovering the Active Socket

Skypro records its live control socket path in user-scoped `NSUserDefaults` (`com.skypro.app`):

```bash
SOCK="$(defaults read com.skypro.app SDControlSocketPath)"
```

You can also override the path explicitly at launch via `SKYPRO_CONTROL_SOCK=/path/to/sock`.

All requests and responses are single-line JSON objects delimited by `\n`.

---

## Commands

| `cmd` | Parameters | Description |
|---|---|---|
| `status` | — | Return PID, active randomized socket path, `prerequisitesReady`, mirror status, active input mode (`off` \| `vhid`), tap state, Kernel VHID bridge/driver health, and event counters. |
| `mode` | `mode`: `"off"` \| `"vhid"` | Enable or disable Kernel Virtual HID input protection (refused if `prerequisitesReady != 1`). |
| `humanize` | `enabled`: `true` \| `false` *(optional)* | Enable or disable experimental humanized cursor motion (off by default; Bézier arc, AR(1) micro-jitter, natural overshoot & click dwell; refused if `prerequisitesReady != 1`). |
| `mirror` | `enabled`: `true` \| `false` *(optional)* | Enable or disable behind-window mirroring (refused if `prerequisitesReady != 1`). |
| `vhid_status` | — | Actively probe `SkyproHIDBridge` and return the updated `status` payload. |
| `inspect_windows` | — | List up to 30 visible standard/panel windows with `CGWindow` and `SkyLight` sharing states and protection status. |
| `screenshot` | `path` *(optional, defaults to random file in `$TMPDIR`)*, `wid`: uint32 *(optional)*, `rect`: `"x,y,w,h"` *(optional)* | Capture full screen, a specific window ID, or a screen rectangle via `screencapture -x`. |
| `synth_click` | `x`: number, `y`: number | Post a synthetic `CGEventPost(kCGHIDEventTap)` left click at `(x, y)` for built-in test panel before/after comparison. |

---

## Examples

```bash
SOCK="$(defaults read com.skypro.app SDControlSocketPath)"

# Query status & Kernel VHID health
echo '{"cmd":"status"}' | nc -U "$SOCK"

# Toggle Kernel Virtual HID protection
echo '{"cmd":"mode","mode":"vhid"}' | nc -U "$SOCK"
echo '{"cmd":"mode","mode":"off"}'  | nc -U "$SOCK"

# Toggle behind-window mirroring
echo '{"cmd":"mirror","enabled":true}' | nc -U "$SOCK"

# Inspect on-screen windows & sharing states
echo '{"cmd":"inspect_windows"}' | nc -U "$SOCK"
```

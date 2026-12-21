#!/usr/bin/env python3
"""
Skypro v3.4 End-to-End Automated Test Suite (Pure Kernel Virtual HID)
- Automatically discovers Skypro's randomized per-launch control socket via
  `defaults read com.skypro.app SDControlSocketPath` (or SKYPRO_SOCK env override).
- Verifies all 4 CGEvent injection paths (HID, Session, AnnotatedSession, PostToPid),
  all 4 EventSourceStateIDs, locked/unlocked f42 tags, clicks/double/right/middle/drag/scroll,
  ASCII, Shift-upper, nav keys, Esc, modifiers, Cmd+A, Unicode/Chinese/Emoji, NX_SYSDEFINED,
  anti-stick watchdogs, and Session-layer f42 tunneling.
"""
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time

DEFAULT_TARGET_LOG = os.path.expanduser("~/Library/Logs/SkyproTester/tester_events.log")


def _legacy_testdemo_log_path():
    tmp = tempfile.gettempdir()
    try:
        st = os.stat(tmp)
        if st.st_uid == os.getuid() and (st.st_mode & 0o077) == 0:
            return os.path.join(tmp, "skydriver_testdemo_events.log")
    except OSError:
        pass
    return os.path.expanduser("~/Library/Logs/SkyproTester/skydriver_testdemo_events.log")


LEGACY_TESTDEMO_LOG = _legacy_testdemo_log_path()
TARGET_LOG_ENV = os.environ.get("SKYPRO_E2E_TARGET_LOG") or os.environ.get("SKYDRIVER_E2E_TARGET_LOG")
TARGET_APP_ENV = os.environ.get("SKYPRO_E2E_TARGET_APP") or os.environ.get("SKYDRIVER_E2E_TARGET_APP")
TARGET_LOG = TARGET_LOG_ENV or DEFAULT_TARGET_LOG
TARGET_APP = TARGET_APP_ENV or "SkyproTester"
SKYPRO_APP = os.environ.get(
    "SKYPRO_APP",
    "/Applications/Skypro.app" if os.path.exists("/Applications/Skypro.app") else os.path.abspath("Skypro.app"),
)


def discover_control_socket():
    env_sock = os.environ.get("SKYPRO_SOCK") or os.environ.get("SKYDRIVER_SOCK")
    if env_sock:
        return env_sock
    try:
        out = subprocess.check_output(
            ["defaults", "read", "com.skypro.app", "SDControlSocketPath"],
            stderr=subprocess.DEVNULL,
        ).decode().strip()
        if out and os.path.exists(out):
            return out
    except subprocess.CalledProcessError:
        pass
    raise RuntimeError(
        "Could not discover Skypro's randomized control socket. "
        "Ensure Skypro.app is running or pass SKYPRO_SOCK=/path/to/ipc-*.sock"
    )


def rpc(sock_path, obj):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(5.0)
    s.connect(sock_path)
    s.sendall((json.dumps(obj) + "\n").encode())
    chunks = []
    while True:
        b = s.recv(16384)
        if not b:
            break
        chunks.append(b)
        if b.endswith(b"\n"):
            break
    s.close()
    return json.loads(b"".join(chunks).decode())


def find_target_pid():
    global TARGET_APP, TARGET_LOG
    candidates = [TARGET_APP] if TARGET_APP_ENV else ["SkyproTester", "SkyDriverTestDemo"]
    for name in candidates:
        try:
            out = subprocess.check_output(["pgrep", "-x", name]).decode().strip().splitlines()
        except subprocess.CalledProcessError:
            out = []
        if out:
            TARGET_APP = name
            if not TARGET_LOG_ENV:
                TARGET_LOG = DEFAULT_TARGET_LOG if name == "SkyproTester" else LEGACY_TESTDEMO_LOG
            return int(out[0])
    raise RuntimeError(f"Neither SkyproTester nor SkyDriverTestDemo is running")


def analyze_log(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        lines = [ln.rstrip("\n") for ln in f if ln.strip()]

    stats = {
        "total_lines": len(lines),
        "pass_hw": 0,
        "alert_synth": 0,
        "warn_f42": 0,
        "warn_nof87": 0,
        "ax_noevent": 0,
        "mock_buttons": 0,
        "sent_msgs": [],
        "bad_lines": [],
        "esc_pass": 0,
        "scroll_pass": 0,
        "right_click_pass": 0,
        "other_click_pass": 0,
        "drag_pass": 0,
        "dbl_click_pass": 0,
        "unicode_pass": 0,
        "sysdef_pass": 0,
        "vhid_dev_ids": set(),
    }

    for ln in lines:
        if "[✅硬件/放行]" in ln:
            stats["pass_hw"] += 1
            m_f41 = re.search(r"f41=(\d+)", ln)
            m_f42 = re.search(r"f42=(\S+)", ln)
            m_f87 = re.search(r"f87=(0x[0-9a-fA-F]+)", ln)
            if m_f87:
                stats["vhid_dev_ids"].add(m_f87.group(1))
            if (m_f41 and m_f41.group(1) != "0") or (m_f42 and m_f42.group(1) != "0"):
                stats["bad_lines"].append("PASS_WITH_BAD_FIELD: " + ln)
            if "key=Esc(kc=53)" in ln:
                stats["esc_pass"] += 1
            if "Scroll(" in ln:
                stats["scroll_pass"] += 1
            if "RightDown" in ln:
                stats["right_click_pass"] += 1
            if "OtherDown" in ln:
                stats["other_click_pass"] += 1
            if "LeftDrag" in ln:
                stats["drag_pass"] += 1
            if "(2x)" in ln:
                stats["dbl_click_pass"] += 1
            if "SystemDefined" in ln:
                stats["sysdef_pass"] += 1
            if any(f'key="{ch}"' in ln for ch in ("测", "试", "通", "过", "汉", "🚀", "OK")):
                stats["unicode_pass"] += 1
        elif "[🚨合成/告警]" in ln:
            stats["alert_synth"] += 1
            stats["bad_lines"].append(ln)
        elif "[⚠️带f42标记]" in ln:
            stats["warn_f42"] += 1
            stats["bad_lines"].append(ln)
        elif "[⚠️无f87" in ln or "无硬件设备ID" in ln:
            stats["warn_nof87"] += 1
            stats["bad_lines"].append(ln)
        elif "AX/无事件" in ln:
            stats["ax_noevent"] += 1
        if "[🎯控件触发]" in ln:
            stats["mock_buttons"] += 1
        if "[💬模拟发送]" in ln:
            stats["sent_msgs"].append(ln)

    stats["vhid_dev_ids"] = sorted(stats["vhid_dev_ids"])
    return stats, lines


def run_vhid_pass(sock_path, target_pid):
    print("\n==================== PASS: vhid (Kernel Virtual HID) ====================")
    st_before = rpc(sock_path, {"cmd": "status"})
    res = rpc(sock_path, {"cmd": "mode", "mode": "vhid"})
    if not res.get("ok"):
        raise RuntimeError(f"Failed to enable vhid mode: {res}")
    time.sleep(0.25)

    out_dir = tempfile.mkdtemp(prefix="skypro_e2e_vhid_")
    out_file = os.path.join(out_dir, "sp_e2e_vhid.txt")
    try:
        t0 = time.time()
        proc = subprocess.run(
            ["open", "-n", "-W", "--env", f"SKYPRO_E2E_TARGET_LOG={TARGET_LOG}",
             SKYPRO_APP, "--args", "--e2e-test", str(target_pid), out_file],
            capture_output=True, text=True, timeout=45
        )
        elapsed = time.time() - t0
        runner_out = ""
        if os.path.exists(out_file):
            with open(out_file, "r", encoding="utf-8", errors="replace") as f:
                runner_out = f.read().strip()
                print(runner_out)
        if proc.stderr.strip():
            print("STDERR:", proc.stderr.strip())
        if proc.returncode != 0:
            raise RuntimeError(f"e2e runner failed rc={proc.returncode}")
    finally:
        shutil.rmtree(out_dir, ignore_errors=True)

    time.sleep(0.35)
    st_after = rpc(sock_path, {"cmd": "status"})
    stats, _ = analyze_log(TARGET_LOG)
    stats["split_stuck"] = ("splitMouseStuck=1" in runner_out)
    stats["orphan_stuck"] = ("orphanWatchdogStuck=1" in runner_out)
    m_tun = re.search(r"E2E_SESSION_TUNNEL tagged=(\d+) untagged=(\d+)", runner_out)
    stats["session_tagged"] = int(m_tun.group(1)) if m_tun else 0
    stats["session_untagged"] = int(m_tun.group(2)) if m_tun else -1

    delta_vhid = st_after["counts"]["vhidRelay"] - st_before["counts"]["vhidRelay"]
    delta_uni  = st_after["counts"]["unicodePassthrough"] - st_before["counts"]["unicodePassthrough"]

    print(f"[vhid] Elapsed={elapsed:.2f}s | Skypro delta: vhidRelay=+{delta_vhid} unicodePassthrough=+{delta_uni}")
    print(f"[vhid] target log: total={stats['total_lines']} pass_hw={stats['pass_hw']} "
          f"alert_synth={stats['alert_synth']} warn_f42={stats['warn_f42']} warn_nof87={stats['warn_nof87']} "
          f"buttons={stats['mock_buttons']} esc={stats['esc_pass']} scroll={stats['scroll_pass']} "
          f"right={stats['right_click_pass']} other={stats['other_click_pass']} drag={stats['drag_pass']} "
          f"dbl={stats['dbl_click_pass']} unicode={stats['unicode_pass']} sysdef={stats['sysdef_pass']}")
    print(f"[vhid] Observed HID dev IDs: {stats['vhid_dev_ids']}")
    for sm in stats["sent_msgs"]:
        print(f"[vhid] Sent: {sm}")
    if stats["bad_lines"]:
        print(f"[vhid] BAD LINES ({len(stats['bad_lines'])}):")
        for bl in stats["bad_lines"][:20]:
            print("  !!", bl)
    return stats


def main():
    sock_path = discover_control_socket()
    target_pid = find_target_pid()
    st0 = rpc(sock_path, {"cmd": "status"})
    orig_mode = st0["mode"]
    print("Skypro control socket:", sock_path)
    print("Skypro initial status:", json.dumps({
        k: st0[k] for k in ("pid", "prerequisitesReady", "mode", "tapLevel", "tapReady", "mirror", "vhid")
    }, ensure_ascii=False))

    if not st0.get("prerequisitesReady"):
        raise RuntimeError("Skypro prerequisites are not ready (requires Screen Recording, Accessibility, and Kernel Virtual HID)")

    ok = True
    try:
        st = run_vhid_pass(sock_path, target_pid)
        if st["alert_synth"] != 0 or st["warn_f42"] != 0 or st["warn_nof87"] != 0 or st["bad_lines"]:
            ok = False
            print("FAIL [vhid]: found alerts/warnings!")
        if (st["pass_hw"] < 60 or st["mock_buttons"] < 3 or st["esc_pass"] < 4 or
            st["right_click_pass"] < 1 or st["other_click_pass"] < 1 or
            st["dbl_click_pass"] < 1 or st["scroll_pass"] < 3 or
            st["unicode_pass"] < 6 or st["sysdef_pass"] < 4 or not st["sent_msgs"]):
            ok = False
            print("FAIL [vhid]: missing expected functional coverage!")
        if st["split_stuck"] or st["orphan_stuck"]:
            ok = False
            print(f"FAIL [vhid]: stuck-button safety regression! split={st['split_stuck']} orphan={st['orphan_stuck']}")
        if st["session_tagged"] < 4 or st["session_untagged"] != 0:
            ok = False
            print(f"FAIL [vhid]: Session f42 tunnel leak! tagged={st['session_tagged']} untagged={st['session_untagged']}")
    finally:
        rpc(sock_path, {"cmd": "mode", "mode": orig_mode})
        print(f"\nRestored Skypro mode -> {orig_mode}")

    print("\nFINAL_E2E_VERDICT=" + ("ALL_PASS" if ok else "FAILED"))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()

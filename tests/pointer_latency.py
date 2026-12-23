"""Compare passive listener event age, including scheduling, not display latency."""
from array import array
from pathlib import Path
import statistics
import struct
import subprocess
import sys
import time

from run_e2e_suite import discover_control_socket, rpc


HEADER = struct.Struct("=QQQ")  # batch end, sample count, invalid timestamps
SAMPLE = struct.Struct("=QQ")  # event timestamp, age at listener
MS = 1_000_000
MAX_SAMPLES = 300 * 8192  # per mode, enough for 300 seconds at 8 kHz


def read_batch(stream):
    header = stream.read(HEADER.size)
    if len(header) != HEADER.size:
        raise RuntimeError("Pointer listener stopped early.")
    end, count, invalid = HEADER.unpack(header)
    if count > 16384:
        raise RuntimeError("Invalid pointer timing batch.")
    data = stream.read(count * SAMPLE.size)
    if len(data) != count * SAMPLE.size:
        raise RuntimeError("Incomplete pointer timing batch.")
    return end, invalid, data


def mode_for(state):
    if not state.get("prerequisitesReady"):
        return None
    mode = state.get("mode")
    if mode == "off" or (mode == "vhid" and state.get("tapReady")):
        return mode
    return None


def summary(samples):
    ns = sorted(samples)
    if not ns:
        return "no movement sampled"
    return (f"n={len(ns)} median={statistics.median(ns)/1e6:.3f}ms "
            f"p95={ns[(len(ns)*95-1)//100]/1e6:.3f}ms "
            f"over 8.33ms={sum(n > 1_000_000_000//120 for n in ns)/len(ns):.2%} "
            f">=100ms={sum(n >= 100 * MS for n in ns)} max={ns[-1]/1e6:.3f}ms")


def main(seconds, requested="both"):
    sock = discover_control_socket()
    probe = Path(__file__).resolve().parents[1] / ".build" / "pointer_latency"
    modes = ("off", "vhid") if requested == "both" else (requested,)
    samples = {mode: array("Q") for mode in modes}
    state = rpc(sock, {"cmd": "status"})
    pid, mirror = state["pid"], state.get("mirror")
    previous = mode_for(state)
    # macOS monotonic_ns and CLOCK_UPTIME_RAW both use mach_absolute_time.
    start = last = time.monotonic_ns()
    stable_since = None
    invalid = excluded = 0
    if requested == "both":
        print("保持镜像配置不变，手动切换虚拟 HID。开、关时各移动鼠标数秒，无需点击。", flush=True)
    else:
        if previous != requested:
            raise RuntimeError(f"Expected mode={requested} to be ready. Settings unchanged.")
        print(f"仅测 {requested} 模式。保持当前设置，连续移动鼠标数秒，无需点击。", flush=True)
    with subprocess.Popen([probe], stdout=subprocess.PIPE) as proc:
        try:
            while last - start < seconds * 10**9 and min(map(len, samples.values())) < 300:
                end, bad, data = read_batch(proc.stdout)
                invalid += bad
                count = len(data) // SAMPLE.size
                before = time.monotonic_ns()
                # Reject stale transport or slow status checks, never large event ages.
                current = None
                if 0 <= before - end <= 50 * MS:
                    state = rpc(sock, {"cmd": "status"})
                    if state.get("pid") != pid or state.get("mirror") != mirror:
                        raise RuntimeError("Skypro restarted or mirror changed. Run the comparison again.")
                    if time.monotonic_ns() - before <= 50 * MS:
                        current = mode_for(state)
                now = time.monotonic_ns()
                if current not in samples or current != previous or not 200 * MS <= now - last <= 350 * MS:
                    stable_since = None
                elif stable_since is None:
                    stable_since = now  # wait one complete interval after setup or a switch
                else:
                    # Polling cannot detect a switch and back between two reads.
                    # Exclude events predating the observed stable period.
                    group = samples[current]
                    old = len(group)
                    group.extend(age for stamp, age in SAMPLE.iter_unpack(data)
                                 if stable_since <= stamp and stamp + age <= end)
                    if len(group) > MAX_SAMPLES:
                        raise RuntimeError("Timing sample limit exceeded. Use a shorter interval.")
                    count -= len(group) - old
                excluded += count
                if previous != current or (now-start) // 5_000_000_000 != (last-start) // 5_000_000_000:
                    counts = " ".join(f"{mode}={len(data)}" for mode, data in samples.items())
                    print(f"mode={current or 'paused'} {counts}", flush=True)
                previous, last = current, now
        finally:
            if proc.poll() is None:
                proc.terminate()
    print(f"Listener event age (excluding display latency). Invalid={invalid} excluded={excluded}")
    for mode, data in samples.items():
        print(f"{mode}: {summary(data)}")
    if min(map(len, samples.values())) < 100:
        print("样本不足，每种被测模式至少需要 100 个有效样本。")
        return 2
    if requested != "both":
        return 0
    delta = statistics.median(samples["vhid"]) - statistics.median(samples["off"])
    print(f"Median delivery difference (vhid - off): {delta/1e6:+.3f}ms")
    return 0


if __name__ == "__main__":
    try:
        seconds = int(sys.argv[1]) if len(sys.argv) > 1 else 90
        if not 1 <= seconds <= 300:
            raise ValueError("Sampling time must be between 1 and 300 seconds.")
        requested = sys.argv[2] if len(sys.argv) > 2 else "both"
        if requested not in ("both", "off", "vhid"):
            raise ValueError("Choose both, vhid or off.")
        sys.exit(main(seconds, requested))
    except (KeyError, ValueError, OSError, RuntimeError) as error:
        sys.exit(str(error))

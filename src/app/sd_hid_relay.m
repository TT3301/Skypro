// sd_hid_relay.m — Asynchronous HID relay queue, closed-loop drag convergence, and watchdog

#import "sd_hid_relay.h"
#import "sd_event_tap.h"
#import "sd_hid_keymap.h"
#import "sd_human_mouse.h"
#import "sd_state.h"
#import "sd_vhid_client.h"
#import "sd_vhid_proto.h"

#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>

#define SD_RELAY_QUEUE_CAP 256

static pthread_mutex_t gRelayLock  = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  gRelayCond  = PTHREAD_COND_INITIALIZER;
static SDRelayItem     gRelayQueue[SD_RELAY_QUEUE_CAP];
static int             gRelayHead  = 0;
static int             gRelayTail  = 0;
static int             gRelayCount = 0;

// ResetAll/overflow epoch: incremented under gRelayLock whenever a ResetAll barrier is enqueued.
static _Atomic uint64_t gRelayEpoch = 1;

// Synchronous queued modifier/key prediction (protected by gRelayLock)
// Eliminates cross-thread race where a rapid FlagsChanged release could be misclassified as a no-op.
static uint8_t gQueuedExplicitModMask = 0;
static uint8_t gQueuedModMask         = 0;
static uint8_t gQueuedKeys6[6]        = {0};

// Worker-local HID state (accessed exclusively by hidRelayThread)
static uint32_t gRelayButtonsMask     = 0;
static uint8_t  gRelayExplicitModMask = 0;
static uint8_t  gRelayModMask         = 0;
static uint8_t  gRelayKeys6[6]        = {0};
static double   gLastRelayClickX      = -1e9;
static double   gLastRelayClickY      = -1e9;
static uint64_t gLastRelayMouseUsec     = 0;
static uint64_t gLastRelayMoveUsec      = 0;
static uint64_t gLastRelayMouseDownUsec = 0;
static uint64_t gLastRelayMouseUpUsec   = 0;
static uint64_t gLastRelayScrollUsec    = 0;
static uint64_t gLastRelayKbdUsec       = 0;
static uint64_t gLastRelayClickUsec     = 0;
static BOOL     gRelayNeedsRecoveryReset = NO;

_Atomic uint32_t gActiveVHIDButtons    = 0;
_Atomic int      gActiveVHIDKbdHeld    = 0;
_Atomic uint64_t gLastVHIDPointingUsec = 0;
_Atomic uint64_t gLastVHIDKbdUsec      = 0;
_Atomic int      gAbortConverge        = 0;

_Atomic int64_t  gCarryF42             = 0;
_Atomic uint64_t gCarryF42ExpireUsec   = 0;

// Lock-free genuine (f41==0 && f87!=0) cursor tracker + synthetic warp epoch.
// macOS WindowServer updates the global cursor position BEFORE kCGHIDEventTap runs on
// CGEventPost, so humanized trajectory uses this uncorrupted position as its true start
// and restores mid-flight if another synthetic event (e.g. LeftMouseUp) arrives early.
static _Atomic uint64_t gTrackedRealCursorPacked = 0;
static _Atomic int      gTrackedRealCursorValid  = 0;
static _Atomic uint64_t gSynthWarpEpoch          = 0;

static inline double clampCoordD(double v) {
    if (v >  1000000.0) return  1000000.0;
    if (v < -1000000.0) return -1000000.0;
    return v;
}

static inline uint64_t packCursorPoint(CGPoint pt) {
    int32_t ix = (int32_t)llround(clampCoordD(pt.x) * 16.0);
    int32_t iy = (int32_t)llround(clampCoordD(pt.y) * 16.0);
    return (((uint64_t)(uint32_t)ix) << 32) | (uint64_t)(uint32_t)iy;
}

static inline CGPoint unpackCursorPoint(uint64_t packed) {
    int32_t ix = (int32_t)(uint32_t)(packed >> 32);
    int32_t iy = (int32_t)(uint32_t)(packed & 0xFFFFFFFFULL);
    return CGPointMake((double)ix / 16.0, (double)iy / 16.0);
}

void sdRelayRecordRealCursor(CGPoint pt) {
    if (!isfinite(pt.x) || !isfinite(pt.y)) return;
    atomic_store_explicit(&gTrackedRealCursorPacked, packCursorPoint(pt), memory_order_release);
    atomic_store_explicit(&gTrackedRealCursorValid, 1, memory_order_release);
}

static CGPoint sdReadCursorPos(void);

void sdRelaySeedRealCursorFromOS(void) {
    sdRelayRecordRealCursor(sdReadCursorPos());
}

void sdRelayNotifySyntheticMouseWarp(void) {
    atomic_fetch_add_explicit(&gSynthWarpEpoch, 1, memory_order_acq_rel);
}

static BOOL sdReadTrackedRealCursor(CGPoint *outPt) {
    if (!atomic_load_explicit(&gTrackedRealCursorValid, memory_order_acquire)) return NO;
    *outPt = unpackCursorPoint(atomic_load_explicit(&gTrackedRealCursorPacked, memory_order_acquire));
    return YES;
}

int8_t sdClampInt8(double v, int maxAbs) {
    if (v > (double)maxAbs) return (int8_t)maxAbs;
    if (v < -(double)maxAbs) return (int8_t)(-maxAbs);
    return (int8_t)lround(v);
}

static int keys6HasAny(const uint8_t keys6[6]) {
    for (int i = 0; i < 6; i++) {
        if (keys6[i] != 0) return 1;
    }
    return 0;
}

static void keys6Insert(uint8_t keys6[6], uint8_t usage) {
    if (usage == 0) return;
    for (int i = 0; i < 6; i++) {
        if (keys6[i] == usage) return;
    }
    for (int i = 0; i < 6; i++) {
        if (keys6[i] == 0) {
            keys6[i] = usage;
            return;
        }
    }
    memmove(&keys6[0], &keys6[1], 5);
    keys6[5] = usage;
}

static void keys6Erase(uint8_t keys6[6], uint8_t usage) {
    if (usage == 0) return;
    for (int i = 0; i < 6; i++) {
        if (keys6[i] == usage) keys6[i] = 0;
    }
}

static void applyKbdEventToState(const SDRelayItem *it,
                                 uint8_t *explicitMods,
                                 uint8_t *effectiveMods,
                                 uint8_t keys6[6]) {
    uint8_t modBit = sdCGKeyCodeToModifierBit(it->keyCode);
    uint8_t usage  = sdCGKeyCodeToHIDUsage(it->keyCode);
    if (it->kind == SDRelayFlags) {
        *explicitMods  = sdModifierMaskFromCGFlags((CGEventFlags)it->cgFlags);
        *effectiveMods = *explicitMods;
    } else if (it->kind == SDRelayKeyDown) {
        uint8_t evMods = sdModifierMaskFromCGFlags((CGEventFlags)it->cgFlags);
        if (modBit) {
            *explicitMods |= modBit;
            *effectiveMods = *explicitMods | evMods;
        } else {
            *effectiveMods = *explicitMods | evMods;
            if (usage) keys6Insert(keys6, usage);
        }
    } else if (it->kind == SDRelayKeyUp) {
        if (modBit) {
            *explicitMods &= (uint8_t)(~modBit);
            *effectiveMods = *explicitMods;
        } else {
            if (usage) keys6Erase(keys6, usage);
            if (!keys6HasAny(keys6)) {
                *effectiveMods = *explicitMods;
            } else {
                *effectiveMods = *explicitMods | sdModifierMaskFromCGFlags((CGEventFlags)it->cgFlags);
            }
        }
    }
}

int sdRelayIsNoopFlagsChanged(uint8_t newMod) {
    pthread_mutex_lock(&gRelayLock);
    int noop = (newMod == gQueuedModMask && gQueuedExplicitModMask == newMod);
    pthread_mutex_unlock(&gRelayLock);
    return noop;
}

static BOOL relayEpochIsCurrent(uint64_t generation) {
    return atomic_load_explicit(&gRelayEpoch, memory_order_acquire) == generation;
}

static void relayRemoveAtLocked(int logicalIdx) {
    if (logicalIdx <= 0) {
        gRelayHead = (gRelayHead + 1) % SD_RELAY_QUEUE_CAP;
        gRelayCount--;
        return;
    }
    for (int i = logicalIdx; i < gRelayCount - 1; i++) {
        int dst = (gRelayHead + i) % SD_RELAY_QUEUE_CAP;
        int src = (gRelayHead + i + 1) % SD_RELAY_QUEUE_CAP;
        gRelayQueue[dst] = gRelayQueue[src];
    }
    gRelayTail = (gRelayTail + SD_RELAY_QUEUE_CAP - 1) % SD_RELAY_QUEUE_CAP;
    gRelayCount--;
}

static BOOL relayEvictOldestMouseMoveLocked(void) {
    for (int i = 0; i < gRelayCount; i++) {
        int idx = (gRelayHead + i) % SD_RELAY_QUEUE_CAP;
        if (gRelayQueue[idx].kind == SDRelayMouseMove) {
            relayRemoveAtLocked(i);
            return YES;
        }
    }
    return NO;
}

static uint64_t relayEnqueueResetLocked(void) {
    atomic_store_explicit(&gAbortConverge, 1, memory_order_release);
    uint64_t epoch = atomic_fetch_add_explicit(&gRelayEpoch, 1, memory_order_acq_rel) + 1;

    gQueuedExplicitModMask = 0;
    gQueuedModMask         = 0;
    memset(gQueuedKeys6, 0, sizeof(gQueuedKeys6));

    SDRelayItem it;
    memset(&it, 0, sizeof(it));
    it.kind       = SDRelayResetAll;
    it.generation = epoch;
    gRelayHead    = 0;
    gRelayTail    = 1;
    gRelayCount   = 1;
    gRelayQueue[0] = it;
    return epoch;
}

int sdRelayEnqueue(const SDRelayItem *it) {
    pthread_mutex_lock(&gRelayLock);

    if (it->kind == SDRelayResetAll) {
        (void)relayEnqueueResetLocked();
        pthread_cond_signal(&gRelayCond);
        pthread_mutex_unlock(&gRelayLock);
        return 0;
    }

    // Coalesce consecutive MouseMove items to avoid cursor lag
    if (it->kind == SDRelayMouseMove && gRelayCount > 0) {
        int lastIdx = (gRelayTail + SD_RELAY_QUEUE_CAP - 1) % SD_RELAY_QUEUE_CAP;
        if (gRelayQueue[lastIdx].kind == SDRelayMouseMove) {
            SDRelayItem queued = *it;
            queued.generation = atomic_load_explicit(&gRelayEpoch, memory_order_relaxed);
            gRelayQueue[lastIdx] = queued;
            pthread_mutex_unlock(&gRelayLock);
            return 0;
        }
    }

    BOOL logOverflow = NO;
    int overflowKind = it->kind;
    if (gRelayCount >= SD_RELAY_QUEUE_CAP) {
        if (!relayEvictOldestMouseMoveLocked()) {
            if (it->kind == SDRelayMouseMove) {
                pthread_mutex_unlock(&gRelayLock);
                return 0;
            }
            logOverflow = YES;
            (void)relayEnqueueResetLocked();
        }
    }

    if (it->kind == SDRelayKeyDown || it->kind == SDRelayKeyUp || it->kind == SDRelayFlags) {
        applyKbdEventToState(it, &gQueuedExplicitModMask, &gQueuedModMask, gQueuedKeys6);
    }

    SDRelayItem queued = *it;
    queued.generation = atomic_load_explicit(&gRelayEpoch, memory_order_relaxed);
    gRelayQueue[gRelayTail] = queued;
    gRelayTail = (gRelayTail + 1) % SD_RELAY_QUEUE_CAP;
    gRelayCount++;
    pthread_cond_signal(&gRelayCond);
    pthread_mutex_unlock(&gRelayLock);
    if (logOverflow) {
        sdLog("relay queue overflow (cap=%d): replacing backlog with ResetAll barrier before kind=%d",
              SD_RELAY_QUEUE_CAP, overflowKind);
    }
    return 0;
}

void sdRelayEnqueueResetAll(void) {
    atomic_store_explicit(&gAbortConverge, 1, memory_order_release);
    pthread_mutex_lock(&gRelayLock);
    (void)relayEnqueueResetLocked();
    pthread_cond_signal(&gRelayCond);
    pthread_mutex_unlock(&gRelayLock);
}

static CGPoint sdReadCursorPos(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint pt = e ? CGEventGetLocation(e) : CGPointZero;
    if (e) CFRelease(e);
    return pt;
}

static int vhidPostPointing(uint32_t buttons, int8_t dx, int8_t dy, int8_t vy, int8_t hx) {
    SDBridgeRequest req;
    memset(&req, 0, sizeof(req));
    req.magic = SD_BRIDGE_MAGIC;
    req.op    = SD_BRIDGE_OP_POINTING;
    req.payload.pointing.buttons          = buttons;
    req.payload.pointing.x                = dx;
    req.payload.pointing.y                = dy;
    req.payload.pointing.vertical_wheel   = vy;
    req.payload.pointing.horizontal_wheel = hx;
    atomic_store(&gLastVHIDPointingUsec, sdNowUsec());
    return sdVHIDRelayRequest(&req);
}

static int vhidPostKeyboard(uint8_t modifiers, const uint8_t keys6[6]) {
    SDBridgeRequest req;
    memset(&req, 0, sizeof(req));
    req.magic = SD_BRIDGE_MAGIC;
    req.op    = SD_BRIDGE_OP_KEYBOARD;
    req.payload.keyboard.report_id = 1;
    req.payload.keyboard.modifiers = modifiers;
    req.payload.keyboard.reserved  = 0;
    for (int i = 0; i < 6; i++) {
        req.payload.keyboard.keys[i] = keys6[i];
    }
    atomic_store(&gLastVHIDKbdUsec, sdNowUsec());
    return sdVHIDRelayRequest(&req);
}

static BOOL relayItemAborted(const SDRelayItem *it) {
    return atomic_load_explicit(&gAbortConverge, memory_order_acquire) != 0 ||
           !relayEpochIsCurrent(it->generation);
}

// Closed-loop adaptive virtual HID cursor convergence (used during drags and humanized tail)
static int vhidConvergeCursorEx(double tx, double ty, uint32_t buttons,
                                uint64_t maxBudgetUsec, uint64_t epoch,
                                uint64_t *seenWarpEpoch) {
    uint64_t startUsec = sdNowUsec();
    int stallCount = 0;
    for (int step = 0; step < 18; step++) {
        if (atomic_load_explicit(&gAbortConverge, memory_order_acquire) ||
            !relayEpochIsCurrent(epoch)) return 0;
        if (sdNowUsec() - startUsec >= maxBudgetUsec) break;

        if (seenWarpEpoch != NULL) {
            uint64_t curWarp = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
            if (curWarp != *seenWarpEpoch) {
                *seenWarpEpoch = curWarp;
                CGPoint hold;
                if (sdReadTrackedRealCursor(&hold)) {
                    CGWarpMouseCursorPosition(hold);
                    CGAssociateMouseAndMouseCursorPosition(true);
                    usleep(300);
                }
            }
        }

        CGPoint cur = sdReadCursorPos();
        if (seenWarpEpoch != NULL) {
            uint64_t postWarp = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
            if (postWarp != *seenWarpEpoch) {
                *seenWarpEpoch = postWarp;
                CGPoint hold;
                if (sdReadTrackedRealCursor(&hold)) {
                    CGWarpMouseCursorPosition(hold);
                    CGAssociateMouseAndMouseCursorPosition(true);
                    cur = hold;
                }
            }
        }
        double ex = tx - cur.x;
        double ey = ty - cur.y;
        if (fabs(ex) <= 1.5 && fabs(ey) <= 1.5) return 0;

        double dist = hypot(ex, ey);
        double gain;
        int maxStep;
        if (dist > 250.0) {
            gain = 0.22; maxStep = 28;
        } else if (dist > 80.0) {
            gain = 0.26; maxStep = 16;
        } else if (dist > 25.0) {
            gain = 0.34; maxStep = 8;
        } else if (dist > 8.0) {
            gain = 0.48; maxStep = 4;
        } else {
            gain = 0.72; maxStep = 2;
        }

        int8_t dx = sdClampInt8(ex * gain, maxStep);
        int8_t dy = sdClampInt8(ey * gain, maxStep);
        if (dx == 0 && fabs(ex) > 1.2) dx = (ex > 0) ? 1 : -1;
        if (dy == 0 && fabs(ey) > 1.2) dy = (ey > 0) ? 1 : -1;

        if (atomic_load_explicit(&gAbortConverge, memory_order_acquire) ||
            !relayEpochIsCurrent(epoch)) return 0;
        if (vhidPostPointing(buttons, dx, dy, 0, 0) != 0) return -1;

        uint64_t t0 = sdNowUsec();
        BOOL moved = NO;
        while (sdNowUsec() - t0 < 8000ULL) {
            if (atomic_load_explicit(&gAbortConverge, memory_order_acquire) ||
                !relayEpochIsCurrent(epoch)) return 0;
            if (seenWarpEpoch != NULL) {
                uint64_t w = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
                if (w != *seenWarpEpoch) {
                    *seenWarpEpoch = w;
                    CGPoint hold;
                    if (sdReadTrackedRealCursor(&hold)) {
                        CGWarpMouseCursorPosition(hold);
                        CGAssociateMouseAndMouseCursorPosition(true);
                    }
                    break;
                }
            }
            usleep(250);
            CGPoint np = sdReadCursorPos();
            if (fabs(np.x - cur.x) > 0.25 || fabs(np.y - cur.y) > 0.25) {
                moved = YES;
                break;
            }
        }
        if (!moved) {
            if (++stallCount >= 2) break;
        } else {
            stallCount = 0;
        }
    }
    return 0;
}

static int vhidConvergeCursor(double tx, double ty, uint32_t buttons,
                              uint64_t maxBudgetUsec, uint64_t epoch) {
    return vhidConvergeCursorEx(tx, ty, buttons, maxBudgetUsec, epoch, NULL);
}

static void sdClearLocalEventSuppression(void) {
    CGSetLocalEventsSuppressionInterval(0.0);
    CGSetLocalEventsFilterDuringSuppressionState(
        kCGEventFilterMaskPermitAllEvents,
        kCGEventSuppressionStateSuppressionInterval);
    CGSetLocalEventsFilterDuringSuppressionState(
        kCGEventFilterMaskPermitAllEvents,
        kCGEventSuppressionStateRemoteMouseDrag);
}

static void sdWarpCursorInstant(double tx, double ty, BOOL resetClickChain) {
    if (resetClickChain) {
        uint64_t expire = atomic_load_explicit(&gCarryF42ExpireUsec, memory_order_acquire);
        int64_t  carry  = atomic_load_explicit(&gCarryF42, memory_order_acquire);
        BOOL needMoveTunnel = (carry != 0 && sdNowUsec() < expire);
        if (needMoveTunnel) {
            needMoveTunnel = sdEventTapSetMoveTunnelEnabled(YES);
        }
        CGPoint before = sdReadCursorPos();
        int8_t nudgeX = (before.x > 100.0) ? -8 : 8;
        if (vhidPostPointing(0, nudgeX, 0, 0, 0) == 0) {
            uint64_t t0 = sdNowUsec();
            while (sdNowUsec() - t0 < 8000ULL) {
                usleep(250);
                CGPoint np = sdReadCursorPos();
                if (fabs(np.x - before.x) > 0.25 || fabs(np.y - before.y) > 0.25) break;
            }
            if (needMoveTunnel) usleep(1200);
        }
        if (needMoveTunnel) {
            (void)sdEventTapSetMoveTunnelEnabled(NO);
        }
    }
    CGWarpMouseCursorPosition(CGPointMake(tx, ty));
    CGAssociateMouseAndMouseCursorPosition(true);
    sdRelayRecordRealCursor(CGPointMake(tx, ty));
}

static void refreshCarryF42IfActive(void) {
    int64_t carry = atomic_load_explicit(&gCarryF42, memory_order_acquire);
    if (carry != 0) {
        uint64_t now = sdNowUsec();
        uint64_t exp = atomic_load_explicit(&gCarryF42ExpireUsec, memory_order_acquire);
        if (now < exp) {
            atomic_store_explicit(&gCarryF42ExpireUsec, now + 450000ULL, memory_order_release);
        }
    }
}

static BOOL interruptibleSleepUsec(uint32_t totalUsec, uint64_t epoch) {
    uint64_t t0 = sdNowUsec();
    while (1) {
        if (atomic_load_explicit(&gAbortConverge, memory_order_acquire) ||
            !relayEpochIsCurrent(epoch)) {
            return NO;
        }
        uint64_t elapsed = sdNowUsec() - t0;
        if (elapsed >= (uint64_t)totalUsec) return YES;
        uint64_t rem = (uint64_t)totalUsec - elapsed;
        usleep((useconds_t)(rem > 2000ULL ? 2000ULL : rem));
    }
}

// Sleep while defending the in-flight cursor against WindowServer pre-warps caused by
// subsequent synthetic mouse events (e.g. LeftMouseUp arriving 30-40ms after LeftMouseDown).
static BOOL interruptibleSleepHoldCursorUsec(uint32_t totalUsec,
                                             uint64_t epoch,
                                             uint64_t *seenWarpEpoch,
                                             CGPoint fallbackPos) {
    uint64_t t0 = sdNowUsec();
    while (1) {
        if (atomic_load_explicit(&gAbortConverge, memory_order_acquire) ||
            !relayEpochIsCurrent(epoch)) {
            return NO;
        }
        uint64_t curWarp = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
        if (curWarp != *seenWarpEpoch) {
            *seenWarpEpoch = curWarp;
            CGPoint hold = fallbackPos;
            (void)sdReadTrackedRealCursor(&hold);
            CGWarpMouseCursorPosition(hold);
            CGAssociateMouseAndMouseCursorPosition(true);
        }
        uint64_t elapsed = sdNowUsec() - t0;
        if (elapsed >= (uint64_t)totalUsec) return YES;
        uint64_t rem = (uint64_t)totalUsec - elapsed;
        usleep((useconds_t)(rem > 1000ULL ? 1000ULL : rem));
    }
}

// Closed-loop humanized cursor motion emitted strictly via real Kernel Virtual HID reports
// (cubic Bézier wrist arc + Flash-Hogan S-curve + correlated micro-jitter + natural overshoot).
static void vhidMoveHumanized(double tx, double ty, uint64_t epoch) {
    CGPoint start;
    if (!sdReadTrackedRealCursor(&start)) {
        start = sdReadCursorPos();
    }
    double totalDist = hypot(tx - start.x, ty - start.y);
    if (!isfinite(totalDist)) return;

    // Double-clicks / tiny <= 4px adjustments: preserve native speed & clickCount without delay,
    // while still undoing WindowServer's pre-warp if a non-zero micro-move (> 1.5px) is requested.
    if (totalDist <= 4.0) {
        uint64_t smallEpoch = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
        if (totalDist > 1.5) {
            CGPoint curNow = sdReadCursorPos();
            if (hypot(curNow.x - start.x, curNow.y - start.y) > 1.0) {
                CGWarpMouseCursorPosition(start);
                CGAssociateMouseAndMouseCursorPosition(true);
                usleep(300);
            }
            (void)vhidConvergeCursorEx(tx, ty, 0, 18000ULL, epoch, &smallEpoch);
        }
        CGPoint fin = sdReadCursorPos();
        if (atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire) == smallEpoch &&
            hypot(tx - fin.x, ty - fin.y) <= 4.0) {
            sdRelayRecordRealCursor(fin);
        }
        return;
    }

    // Undo WindowServer's pre-tap synthetic cursor jump back to true pre-synthetic `start`
    // (CGWarpMouseCursorPosition emits zero CGEvent, so apps only see genuine VHID motion).
    uint64_t seenWarpEpoch = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
    sdRelayRecordRealCursor(start);
    CGPoint curNow = sdReadCursorPos();
    if (hypot(curNow.x - start.x, curNow.y - start.y) > 2.0) {
        CGWarpMouseCursorPosition(start);
        CGAssociateMouseAndMouseCursorPosition(true);
        usleep(500);
    }

    SDHumanPath path;
    sdHumanMouseBuildPath(start.x, start.y, tx, ty, &path);

    CGPoint lastGood = start;
    for (int i = 0; i < path.count; i++) {
        if (atomic_load_explicit(&gAbortConverge, memory_order_acquire) ||
            !relayEpochIsCurrent(epoch)) {
            return;
        }
        refreshCarryF42IfActive();

        uint64_t preEpoch = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
        if (preEpoch != seenWarpEpoch) {
            seenWarpEpoch = preEpoch;
            CGPoint hold = lastGood;
            (void)sdReadTrackedRealCursor(&hold);
            CGWarpMouseCursorPosition(hold);
            CGAssociateMouseAndMouseCursorPosition(true);
            usleep(300);
        }

        CGPoint cur = sdReadCursorPos();
        uint64_t postEpoch = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
        if (postEpoch != seenWarpEpoch) {
            seenWarpEpoch = postEpoch;
            CGPoint hold = lastGood;
            (void)sdReadTrackedRealCursor(&hold);
            CGWarpMouseCursorPosition(hold);
            CGAssociateMouseAndMouseCursorPosition(true);
            cur = hold;
        } else {
            lastGood = cur;
        }

        double ex = path.pts[i].x - cur.x;
        double ey = path.pts[i].y - cur.y;
        double err = hypot(ex, ey);

        if (err > 0.85) {
            // Critically damped gain curve tuned for macOS nonlinear pointer acceleration:
            // stays in the linear low-count region near the target so closed-loop never ping-pongs.
            double gain;
            int maxStep;
            if (err > 120.0) {
                gain = 0.24; maxStep = 28;
            } else if (err > 45.0) {
                gain = 0.30; maxStep = 15;
            } else if (err > 15.0) {
                gain = 0.38; maxStep = 7;
            } else if (err > 5.0) {
                gain = 0.52; maxStep = 4;
            } else {
                gain = 0.75; maxStep = 2;
            }
            int8_t dx = sdClampInt8(ex * gain, maxStep);
            int8_t dy = sdClampInt8(ey * gain, maxStep);
            if (dx == 0 && fabs(ex) > 0.9) dx = (ex > 0) ? 1 : -1;
            if (dy == 0 && fabs(ey) > 0.9) dy = (ey > 0) ? 1 : -1;

            if (vhidPostPointing(0, dx, dy, 0, 0) != 0) {
                break;
            }
        }

        if (path.pts[i].delayUsec > 0) {
            if (!interruptibleSleepHoldCursorUsec(path.pts[i].delayUsec, epoch, &seenWarpEpoch, lastGood)) {
                return;
            }
        }
    }

    if (atomic_load_explicit(&gAbortConverge, memory_order_acquire) ||
        !relayEpochIsCurrent(epoch)) {
        return;
    }

    // Restore if a synthetic warp occurred right at the tail before smooth final convergence
    uint64_t tailEpoch = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
    if (tailEpoch != seenWarpEpoch) {
        seenWarpEpoch = tailEpoch;
        CGPoint hold = lastGood;
        (void)sdReadTrackedRealCursor(&hold);
        CGWarpMouseCursorPosition(hold);
        CGAssociateMouseAndMouseCursorPosition(true);
        usleep(300);
    }

    // Final closed-loop HID convergence onto exact requested target (<= 1.5 px precision)
    refreshCarryF42IfActive();
    (void)vhidConvergeCursorEx(tx, ty, 0, 60000ULL, epoch, &seenWarpEpoch);

    // Edge/multi-monitor stall safety net: never miss a target near screen corner
    if (!atomic_load_explicit(&gAbortConverge, memory_order_acquire) &&
        relayEpochIsCurrent(epoch)) {
        CGPoint fin = sdReadCursorPos();
        uint64_t finEpoch = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
        if (finEpoch != seenWarpEpoch) {
            if (!sdReadTrackedRealCursor(&fin)) {
                fin = lastGood;
            }
        }
        if (hypot(tx - fin.x, ty - fin.y) > 4.0) {
            // Drain any in-flight DriverKit delta (~8ms) before fallback warp so LeftDown never drags
            (void)interruptibleSleepUsec(8000U, epoch);
            if (!atomic_load_explicit(&gAbortConverge, memory_order_acquire) &&
                relayEpochIsCurrent(epoch)) {
                sdWarpCursorInstant(tx, ty, NO);
            }
        } else if (finEpoch == seenWarpEpoch) {
            sdRelayRecordRealCursor(fin);
        }
    }
}

static void processRelayItem(const SDRelayItem *it) {
    if (it->kind == SDRelayResetAll) {
        if (!relayEpochIsCurrent(it->generation)) return;
        gRelayButtonsMask       = 0;
        gLastRelayMouseDownUsec = 0;
        gLastRelayMouseUpUsec   = 0;
        gLastRelayScrollUsec    = 0;
        gLastRelayMoveUsec      = 0;
        atomic_store(&gActiveVHIDButtons, 0);
        gRelayExplicitModMask = 0;
        gRelayModMask         = 0;
        atomic_store(&gActiveVHIDKbdHeld, 0);
        atomic_store_explicit(&gCarryF42ExpireUsec, 0, memory_order_release);
        atomic_store_explicit(&gCarryF42,           0, memory_order_release);
        memset(gRelayKeys6, 0, sizeof(gRelayKeys6));

        SDBridgeRequest req;
        memset(&req, 0, sizeof(req));
        req.magic = SD_BRIDGE_MAGIC;
        req.op    = SD_BRIDGE_OP_RESET;
        if (sdVHIDRelayRequest(&req) == 0) {
            gRelayNeedsRecoveryReset = NO;
        } else {
            gRelayNeedsRecoveryReset = YES;
        }

        if (relayEpochIsCurrent(it->generation)) {
            atomic_store_explicit(&gAbortConverge, 0, memory_order_release);
        }
        return;
    }

    if (relayItemAborted(it)) return;

    int isKbd = (it->kind == SDRelayKeyDown || it->kind == SDRelayKeyUp || it->kind == SDRelayFlags);
    if (isKbd) {
        BOOL hadHeld = (gRelayModMask != 0 || keys6HasAny(gRelayKeys6));
        applyKbdEventToState(it, &gRelayExplicitModMask, &gRelayModMask, gRelayKeys6);
        BOOL nowHeld = (gRelayModMask != 0 || keys6HasAny(gRelayKeys6));
        atomic_store(&gActiveVHIDKbdHeld, nowHeld ? 1 : 0);
        gLastRelayKbdUsec = sdNowUsec();
        if (!relayItemAborted(it)) {
            if (vhidPostKeyboard(gRelayModMask, gRelayKeys6) == 0) {
                atomic_fetch_add(&gMode2ARelayCount, 1);
            } else if (hadHeld && !nowHeld) {
                gRelayNeedsRecoveryReset = YES;
            }
        }
        return;
    }

    gLastRelayMouseUsec = sdNowUsec();
    BOOL humanize = (atomic_load_explicit(&gHumanizeMouse, memory_order_relaxed) != 0);

    if (it->kind == SDRelayMouseMove) {
        if (gRelayButtonsMask != 0) {
            if (vhidConvergeCursor(it->x, it->y, gRelayButtonsMask, 45000ULL, it->generation) == 0 &&
                !relayItemAborted(it)) {
                atomic_fetch_add(&gMode2ARelayCount, 1);
            }
            if (relayItemAborted(it)) return;
        } else if (humanize) {
            uint64_t nowMove = sdNowUsec();
            CGPoint cur;
            if (!sdReadTrackedRealCursor(&cur)) cur = sdReadCursorPos();
            double moveDist = hypot(it->x - cur.x, it->y - cur.y);
            BOOL rapidSmallStream = (gLastRelayMoveUsec != 0 &&
                                     nowMove >= gLastRelayMoveUsec &&
                                     (nowMove - gLastRelayMoveUsec) < 32000ULL &&
                                     moveDist < 35.0);
            if (rapidSmallStream) {
                uint64_t streamEpoch = atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire);
                CGPoint curNow = sdReadCursorPos();
                if (moveDist > 1.0 && hypot(curNow.x - cur.x, curNow.y - cur.y) > 1.0) {
                    CGWarpMouseCursorPosition(cur);
                    CGAssociateMouseAndMouseCursorPosition(true);
                    usleep(300);
                }
                (void)vhidConvergeCursorEx(it->x, it->y, 0, 18000ULL, it->generation, &streamEpoch);
                CGPoint fin = sdReadCursorPos();
                if (atomic_load_explicit(&gSynthWarpEpoch, memory_order_acquire) == streamEpoch &&
                    hypot(it->x - fin.x, it->y - fin.y) <= 4.0) {
                    sdRelayRecordRealCursor(fin);
                }
            } else {
                vhidMoveHumanized(it->x, it->y, it->generation);
            }
            gLastRelayMoveUsec = sdNowUsec();
            if (relayItemAborted(it)) return;
            atomic_fetch_add(&gMode2ARelayCount, 1);
        } else {
            sdWarpCursorInstant(it->x, it->y, NO);
            gLastRelayMoveUsec = sdNowUsec();
            if (relayItemAborted(it)) return;
            atomic_fetch_add(&gMode2ARelayCount, 1);
        }
    } else if (it->kind == SDRelayMouseDown) {
        uint64_t nowClick = sdNowUsec();
        if (gRelayButtonsMask == 0) {
            if (humanize) {
                // Ensure a clean USB HID release gap before rapid follow-up clicks (e.g. double-click)
                if (gLastRelayMouseUpUsec != 0 && nowClick >= gLastRelayMouseUpUsec &&
                    (nowClick - gLastRelayMouseUpUsec) < 22000ULL) {
                    uint32_t gap = 22000U - (uint32_t)(nowClick - gLastRelayMouseUpUsec);
                    (void)interruptibleSleepUsec(gap, it->generation);
                }
                if (relayItemAborted(it)) return;
                vhidMoveHumanized(it->x, it->y, it->generation);
            } else {
                BOOL movedTarget = (gLastRelayClickX > -1e8) &&
                                   (hypot(it->x - gLastRelayClickX, it->y - gLastRelayClickY) > 4.0) &&
                                   (gLastRelayClickUsec != 0 && nowClick >= gLastRelayClickUsec &&
                                    (nowClick - gLastRelayClickUsec) < 600000ULL);
                sdWarpCursorInstant(it->x, it->y, movedTarget);
            }
        } else {
            (void)vhidConvergeCursor(it->x, it->y, gRelayButtonsMask, 25000ULL, it->generation);
        }
        if (relayItemAborted(it)) return;
        refreshCarryF42IfActive();
        gLastRelayClickX        = it->x;
        gLastRelayClickY        = it->y;
        gLastRelayClickUsec     = sdNowUsec();
        gLastRelayMouseDownUsec = gLastRelayClickUsec;
        gLastRelayMouseUsec     = gLastRelayClickUsec;
        gRelayButtonsMask      |= (uint32_t)it->buttonBit;
        atomic_store(&gActiveVHIDButtons, gRelayButtonsMask);
        if (vhidPostPointing(gRelayButtonsMask, 0, 0, 0, 0) == 0) {
            atomic_fetch_add(&gMode2ARelayCount, 1);
        }
    } else if (it->kind == SDRelayMouseUp) {
        if (gRelayButtonsMask != 0 && !relayItemAborted(it)) {
            CGPoint cur = sdReadCursorPos();
            double d = hypot(it->x - cur.x, it->y - cur.y);
            if (d > 2.0 && d <= 300.0) {
                (void)vhidConvergeCursor(it->x, it->y, gRelayButtonsMask, 20000ULL, it->generation);
            }
        }
        if (humanize && gLastRelayMouseDownUsec != 0 && !relayItemAborted(it)) {
            uint64_t nowUp = sdNowUsec();
            uint32_t minDwell = sdHumanMouseClickDwellUsec();
            if (nowUp >= gLastRelayMouseDownUsec && (nowUp - gLastRelayMouseDownUsec) < (uint64_t)minDwell) {
                uint32_t rem = minDwell - (uint32_t)(nowUp - gLastRelayMouseDownUsec);
                (void)interruptibleSleepUsec(rem, it->generation);
            }
        }
        if (relayItemAborted(it)) return;
        refreshCarryF42IfActive();
        gLastRelayMouseDownUsec = 0;
        uint32_t prevBtns = gRelayButtonsMask;
        gRelayButtonsMask &= ~(uint32_t)it->buttonBit;
        atomic_store(&gActiveVHIDButtons, gRelayButtonsMask);
        if (vhidPostPointing(gRelayButtonsMask, 0, 0, 0, 0) == 0) {
            atomic_fetch_add(&gMode2ARelayCount, 1);
        } else if (prevBtns != 0 && gRelayButtonsMask == 0) {
            gRelayNeedsRecoveryReset = YES;
        }
        gLastRelayMouseUpUsec = sdNowUsec();
    } else if (it->kind == SDRelayScroll) {
        if (gRelayButtonsMask == 0) {
            if (humanize) {
                CGPoint cur;
                if (!sdReadTrackedRealCursor(&cur)) cur = sdReadCursorPos();
                if (hypot(it->x - cur.x, it->y - cur.y) > 20.0) {
                    vhidMoveHumanized(it->x, it->y, it->generation);
                }
            } else {
                sdWarpCursorInstant(it->x, it->y, NO);
            }
        }
        if (relayItemAborted(it)) return;
        // Space back-to-back queued wheel reports by >= 14ms so macOS IOHID never coalesces
        // or cancels opposite wheel ticks (e.g. -3 followed immediately by +3) into zero.
        uint64_t nowScroll = sdNowUsec();
        if (gLastRelayScrollUsec != 0 && nowScroll >= gLastRelayScrollUsec &&
            (nowScroll - gLastRelayScrollUsec) < 14000ULL) {
            uint32_t gap = 14000U - (uint32_t)(nowScroll - gLastRelayScrollUsec);
            if (!interruptibleSleepUsec(gap, it->generation)) return;
        }
        refreshCarryF42IfActive();
        if (vhidPostPointing(gRelayButtonsMask, 0, 0, it->wheelY, it->wheelX) == 0) {
            atomic_fetch_add(&gMode2ARelayCount, 1);
            gLastRelayScrollUsec = sdNowUsec();
        }
    }
}

static void *hidRelayThread(void *arg) {
    (void)arg;
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    sdClearLocalEventSuppression();
    sdRelaySeedRealCursorFromOS();

    while (1) {
        SDRelayItem it;
        BOOL hasItem = NO;
        pthread_mutex_lock(&gRelayLock);
        while (gRelayCount == 0) {
            BOOL anyHeld = (gRelayButtonsMask != 0 || gRelayModMask != 0 ||
                            keys6HasAny(gRelayKeys6) || gRelayNeedsRecoveryReset);
            if (!anyHeld) {
                pthread_cond_wait(&gRelayCond, &gRelayLock);
            } else {
                struct timeval tv;
                gettimeofday(&tv, NULL);
                struct timespec ts;
                ts.tv_sec  = tv.tv_sec;
                ts.tv_nsec = (tv.tv_usec + 300000L) * 1000L;
                if (ts.tv_nsec >= 1000000000L) {
                    ts.tv_sec += 1;
                    ts.tv_nsec -= 1000000000L;
                }
                int rc = pthread_cond_timedwait(&gRelayCond, &gRelayLock, &ts);
                if (rc == ETIMEDOUT && gRelayCount == 0) {
                    break;
                }
            }
        }
        if (gRelayCount > 0) {
            it = gRelayQueue[gRelayHead];
            gRelayHead = (gRelayHead + 1) % SD_RELAY_QUEUE_CAP;
            gRelayCount--;
            while (it.kind == SDRelayMouseMove && gRelayCount > 0 &&
                   gRelayQueue[gRelayHead].kind == SDRelayMouseMove &&
                   gRelayQueue[gRelayHead].generation == it.generation) {
                it = gRelayQueue[gRelayHead];
                gRelayHead = (gRelayHead + 1) % SD_RELAY_QUEUE_CAP;
                gRelayCount--;
            }
            hasItem = YES;
        }
        pthread_mutex_unlock(&gRelayLock);

        if (hasItem) {
            if (!relayEpochIsCurrent(it.generation)) {
                continue;
            }
            processRelayItem(&it);
        } else {
            uint64_t now = sdNowUsec();
            if (gRelayNeedsRecoveryReset) {
                SDBridgeRequest req;
                memset(&req, 0, sizeof(req));
                req.magic = SD_BRIDGE_MAGIC;
                req.op    = SD_BRIDGE_OP_RESET;
                if (sdVHIDRelayRequest(&req) == 0) {
                    sdLog("watchdog: sent deferred VHID recovery reset after failed release IPC");
                    gRelayNeedsRecoveryReset = NO;
                }
            }
            if (gRelayButtonsMask != 0 && now >= gLastRelayMouseUsec &&
                (now - gLastRelayMouseUsec) > 1500000ULL) {
                sdLog("watchdog: auto-releasing stuck virtual mouse buttons=0x%x after 1.5s idle",
                      gRelayButtonsMask);
                gRelayButtonsMask = 0;
                atomic_store(&gActiveVHIDButtons, 0);
                if (vhidPostPointing(0, 0, 0, 0, 0) != 0) {
                    gRelayNeedsRecoveryReset = YES;
                }
            }
            if ((gRelayModMask != 0 || keys6HasAny(gRelayKeys6)) &&
                now >= gLastRelayKbdUsec && (now - gLastRelayKbdUsec) > 3000000ULL) {
                sdLog("watchdog: auto-releasing stuck virtual keyboard mod=0x%x after 3.0s idle",
                      gRelayModMask);
                gRelayExplicitModMask = 0;
                gRelayModMask         = 0;
                atomic_store(&gActiveVHIDKbdHeld, 0);
                memset(gRelayKeys6, 0, sizeof(gRelayKeys6));
                pthread_mutex_lock(&gRelayLock);
                BOOL anyQueuedKbd = NO;
                for (int qi = 0; qi < gRelayCount; qi++) {
                    int idx = (gRelayHead + qi) % SD_RELAY_QUEUE_CAP;
                    int k = gRelayQueue[idx].kind;
                    if (k == SDRelayKeyDown || k == SDRelayKeyUp || k == SDRelayFlags) {
                        anyQueuedKbd = YES;
                        break;
                    }
                }
                if (!anyQueuedKbd) {
                    gQueuedExplicitModMask = 0;
                    gQueuedModMask         = 0;
                    memset(gQueuedKeys6, 0, sizeof(gQueuedKeys6));
                }
                pthread_mutex_unlock(&gRelayLock);
                if (vhidPostKeyboard(0, gRelayKeys6) != 0) {
                    gRelayNeedsRecoveryReset = YES;
                }
            }
        }
    }
    return NULL;
}

void sdRelayStartThread(void) {
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    (void)pthread_create(&th, &attr, hidRelayThread, NULL);
    pthread_attr_destroy(&attr);
}

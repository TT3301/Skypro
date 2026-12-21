// SkyProCoreBridge.m — Thin C bridge wrapping SkyPro's real-time C/Objective-C core engine for SwiftUI

#import "SkyProCoreBridge.h"
#import "sd_control_socket.h"
#import "sd_event_tap.h"
#import "sd_hid_relay.h"
#import "sd_macos_compat.h"
#import "sd_mirror.h"
#import "sd_skylight.h"
#import "sd_state.h"
#import "sd_vhid_client.h"

#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

static pthread_mutex_t gForceLockProbeLock = PTHREAD_MUTEX_INITIALIZER;

void sdCoreBootstrap(void) {
    signal(SIGPIPE, SIG_IGN);
    sdLoadPrefs();
    sdMirrorInitMain();
    gAsyncActionQueue = dispatch_queue_create("com.skypro.actions", DISPATCH_QUEUE_SERIAL);

    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (front) {
        atomic_store(&gFrontmostPid, front.processIdentifier);
    }

    int sr = CGPreflightScreenCaptureAccess() ? 1 : 0;
    int ax = AXIsProcessTrusted() ? 1 : 0;
    atomic_store(&gAXTrusted, ax);

    sdVHIDProbeStatus();
    sdVHIDRefreshRegistryIDs();
    int vhidReady = sdVHIDIsReady();
    int forceLocked = sdForceLockObserveVHIDReadyEx(vhidReady, 0);
    BOOL allReady = (!forceLocked && sr && ax && vhidReady);
    sdSyncPrerequisitesState(allReady);

    sdLog("Skypro v0.0.4 launched (pid=%d, %s, screenRec=%d, AX=%d, vhidReady=%d)",
          (int)getpid(), sdMacOSCompatSummary(), sr, ax, vhidReady);

    sdInitSkyLight();
    sdMirrorStartCaptureThread();
    sdRelayStartThread();
    sdVHIDStartStatusThread();
    sdEventTapStartThread();
    sdStartControlSocketThread();
}

void sdCoreShutdown(void) {
    sdLog("Skypro v0.0.4 terminating");
    sdMirrorClearAllOnMain();
    sdVHIDSendReset();
    sdCleanupControlSocket();
}

void sdCorePollSnapshot(SkyProStatusSnapshot *outSnap) {
    if (!outSnap) return;
    memset(outSnap, 0, sizeof(*outSnap));

    int sr = CGPreflightScreenCaptureAccess() ? 1 : 0;
    int ax = AXIsProcessTrusted() ? 1 : 0;
    atomic_store(&gAXTrusted, ax);

    SDBridgeReply v;
    int vOn = 0;
    sdVHIDGetStatusSnapshot(&v, &vOn);
    int vhidReady = (vOn && v.connected && !v.version_mismatch && v.kbd_ready && v.pointing_ready) ? 1 : 0;
    int forceLocked = sdForceLockObserveVHIDReadyEx(vhidReady, 0);
    BOOL allReady = (!forceLocked && sr && ax && vhidReady);

    int prevReady = atomic_load(&gPrerequisitesReady);
    sdSyncPrerequisitesState(allReady);
    if (!allReady && prevReady) {
        sdMirrorClearAllOnMain();
    } else if (allReady && !prevReady) {
        sdMirrorWakeCaptureThread();
    }

    outSnap->screenRecordingGranted = sr;
    outSnap->accessibilityGranted   = ax;
    outSnap->vhidBridgeOnline       = vOn;
    outSnap->vhidKarabinerConnected = v.connected;
    outSnap->vhidDriverActivated    = v.driver_activated;
    outSnap->vhidDriverConnected    = v.driver_connected;
    outSnap->vhidVersionMismatch    = v.version_mismatch;
    outSnap->vhidKbdReady           = v.kbd_ready;
    outSnap->vhidPointingReady      = v.pointing_ready;
    outSnap->vhidReady              = forceLocked ? 0 : vhidReady;
    outSnap->allPrerequisitesReady  = allReady ? 1 : 0;

    outSnap->mirrorEnabled          = atomic_load(&gMirrorEnabled);
    outSnap->vhidInputEnabled       = (atomic_load(&gInputMode) == SDInputModeKarabinerVHID) ? 1 : 0;
    outSnap->humanizeMouseEnabled   = atomic_load(&gHumanizeMouse);
    outSnap->tapReady               = atomic_load(&gTapReady);
    outSnap->mirrorWindows          = atomic_load(&gMirrorWindows);
    outSnap->protectedWindows       = sdMirrorTrackedProtectedCount();
    outSnap->capturedFrames         = (uint64_t)atomic_load(&gCapturedFrames);
    outSnap->vhidRelayCount         = (uint64_t)atomic_load(&gMode2ARelayCount);
}

void sdCoreSetFrontmostPid(pid_t pid) {
    atomic_store_explicit(&gFrontmostPid, pid, memory_order_relaxed);
    if (atomic_load_explicit(&gMirrorWindows, memory_order_relaxed) > 0) {
        sdMirrorWakeCaptureThread();
    }
}

void sdCoreSetMirrorEnabled(bool enabled) {
    if (sdForceLockIsActive() || !atomic_load(&gPrerequisitesReady)) return;
    int on = enabled ? 1 : 0;
    atomic_store(&gMirrorEnabled, on);
    sdSavePrefs();
    sdLog("ui: mirror=%d", on);
    if (!on) {
        sdMirrorClearAllOnMain();
    } else {
        sdMirrorWakeCaptureThread();
    }
}

void sdCoreSetVHIDInputEnabled(bool enabled) {
    if (sdForceLockIsActive() || !atomic_load(&gPrerequisitesReady)) return;
    sdSetInputMode(enabled ? SDInputModeKarabinerVHID : SDInputModeOff);
}

void sdCoreSetHumanizeMouseEnabled(bool enabled) {
    if (sdForceLockIsActive() || !atomic_load(&gPrerequisitesReady)) return;
    int on = enabled ? 1 : 0;
    if (on) {
        sdRelaySeedRealCursorFromOS();
    }
    int prev = atomic_exchange(&gHumanizeMouse, on);
    if (prev != on && !on && atomic_load(&gInputMode) == SDInputModeOff) {
        sdRelayEnqueueResetAll();
    }
    sdSyncTapEnableForMode(atomic_load(&gInputMode));
    sdSavePrefs();
    sdLog("ui: humanizeMouse=%d", on);
}

void sdCoreForceLockAndClearMirrors(void) {
    sdForceLockEngage();
    sdSyncPrerequisitesState(NO);
    sdMirrorClearAllOnMain();
}

void sdCoreReleaseForceLock(void) {
    sdForceLockRelease();
}

void sdCoreProbeVHIDNow(void) {
    pthread_mutex_lock(&gForceLockProbeLock);
    sdVHIDProbeStatus();
    sdVHIDRefreshRegistryIDs();
    int vhidReady = sdVHIDIsReady();
    int forceLocked = sdForceLockObserveVHIDReadyEx(vhidReady, 1);
    pthread_mutex_unlock(&gForceLockProbeLock);
    if (forceLocked) {
        sdSyncPrerequisitesState(NO);
    }
}

void sdCoreRequestScreenRecordingPermission(void) {
    if (!CGPreflightScreenCaptureAccess()) {
        (void)CGRequestScreenCaptureAccess();
    }
}

void sdCoreRequestAccessibilityPermission(void) {
    NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    (void)AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
}

const char *sdCoreLogFilePath(void) {
    return sdLogFilePath();
}

const char *sdCoreControlSocketPath(void) {
    return sdControlSocketPath();
}

void sdCoreLogMessage(const char *msg) {
    if (!msg) return;
    sdLog("%s", msg);
}

// sd_state.h — Global atomic state, logging, preferences, and RT scheduling helpers

#ifndef SD_STATE_H
#define SD_STATE_H

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdatomic.h>
#include <stdint.h>
#include <sys/types.h>

#ifndef kCGEventSystemDefined
#define kCGEventSystemDefined ((CGEventType)14)
#endif

#define SD_HID_BTN_LEFT   0x01u
#define SD_HID_BTN_RIGHT  0x02u
#define SD_HID_BTN_MIDDLE 0x04u

typedef enum {
    SDInputModeOff           = 0,
    SDInputModeKarabinerVHID = 2, // Kernel Virtual HID (Karabiner DriverKit v9.0.0)
} SDInputMode;

const char *sdInputModeKey(int mode);
const char *sdInputModeLabel(int mode);

// Time (monotonic Apple Silicon counter) & UUID-isolated private log (~/Library/Logs/<uuid>/<uuid>.log)
uint64_t    sdNowUsec(void);
const char *sdLogFilePath(void);
void        sdLog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

// Apple Silicon P-Core Mach real-time thread elevation
void sdElevateRealtimeThread(double periodMs, double compMs, double constraintMs);

// Thread-safe preferences persistence (NSUserDefaults)
void sdLoadPrefs(void);
void sdSavePrefs(void);

// Shared atomic runtime flags
extern _Atomic int   gPrerequisitesReady; // 1 only when Screen Recording + AX + Kernel VHID are ALL active
extern _Atomic int   gMirrorEnabled;
extern _Atomic int   gInputMode;
extern _Atomic pid_t gFrontmostPid;
extern _Atomic int   gSLSOk;
extern _Atomic int   gTapReady;
extern _Atomic int   gTapLevel; // 0=none, 1=session, 3=annotated-single, 4=adaptive-rt
extern _Atomic int   gAXTrusted;
extern _Atomic int   gMirrorWindows;

// Force-lock state machine, engaged when the user uninstalls the Kernel Virtual HID driver.
//   NONE -> ARMED      sdForceLockEngage() at uninstall click (stale cached ready is ignored)
//   ARMED -> OFFLINE   VHID unavailable observed (fresh probe or snapshot poll; only when !ready)
//   OFFLINE -> NONE    ONLY a fresh on-demand probe (sdCoreProbeVHIDNow -> fresh=1) sees VHID ready again
//   any -> NONE        sdForceLockRelease() explicit rollback for canceled/failed uninstall.
#define SD_FORCE_LOCK_NONE    0
#define SD_FORCE_LOCK_ARMED   1
#define SD_FORCE_LOCK_OFFLINE 2
extern _Atomic int gForceLockState;

void sdForceLockEngage(void);
void sdForceLockRelease(void);
int  sdForceLockObserveVHIDReadyEx(int vhidReady, int fresh);
int  sdForceLockObserveVHIDReady(int vhidReady);
int  sdForceLockIsActive(void);

// Telemetry counters
extern _Atomic unsigned long long gCapturedFrames;
extern _Atomic unsigned long long gCaptureFails;
extern _Atomic unsigned long long gCaptureCalls;
extern _Atomic unsigned long long gMode2ARelayCount;
extern _Atomic unsigned long long gVHIDMouseMoveCount;
extern _Atomic unsigned long long gWarpFallbackCount;
extern _Atomic unsigned long long gDroppedUnicode;
extern _Atomic unsigned long long gPassthroughNormCount;
extern _Atomic unsigned long long gExitFixCount;

// Learned local physical hardware device IDs (used only for non-HID Unicode/SystemDefined passthrough)
extern _Atomic int64_t gLearnedMouseDevID;
extern _Atomic int64_t gLearnedKeyboardDevID;
extern _Atomic int     gLearnedMouseOk;
extern _Atomic int     gLearnedKeyboardOk;
extern _Atomic int     gLearnedBothOk;

// Chrome-drag suppression & input activity signals (shared between EventTap and Capture thread)
extern _Atomic int      gMouseDownInProtectedChrome;
extern _Atomic int      gActiveChromeDrag;
extern _Atomic uint64_t gLastChromeDragUsec;
extern _Atomic uint64_t gLastInputActivityUsec;

// Serial background queue for UI-triggered async tasks (install/uninstall/screenshot)
extern dispatch_queue_t gAsyncActionQueue;

#endif // SD_STATE_H

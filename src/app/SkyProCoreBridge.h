// SkyProCoreBridge.h — Clean C bridging interface between SwiftUI UI layer and C/ObjC real-time engine

#ifndef SKYPRO_CORE_BRIDGE_H
#define SKYPRO_CORE_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int32_t  screenRecordingGranted;
    int32_t  accessibilityGranted;
    int32_t  vhidBridgeOnline;
    int32_t  vhidKarabinerConnected;
    int32_t  vhidDriverActivated;
    int32_t  vhidDriverConnected;
    int32_t  vhidVersionMismatch;
    int32_t  vhidKbdReady;
    int32_t  vhidPointingReady;
    int32_t  vhidReady;
    int32_t  allPrerequisitesReady;

    int32_t  mirrorEnabled;
    int32_t  vhidInputEnabled;
    int32_t  humanizeMouseEnabled;
    int32_t  tapReady;
    int32_t  mirrorWindows;
    int32_t  protectedWindows;
    uint64_t capturedFrames;
    uint64_t vhidRelayCount;
} SkyProStatusSnapshot;

void sdCoreBootstrap(void);
void sdCoreShutdown(void);
void sdCorePollSnapshot(SkyProStatusSnapshot *outSnap);
void sdCoreSetFrontmostPid(pid_t pid);
void sdCoreSetMirrorEnabled(bool enabled);
void sdCoreSetVHIDInputEnabled(bool enabled);
void sdCoreSetHumanizeMouseEnabled(bool enabled);
void sdCoreForceLockAndClearMirrors(void);
void sdCoreReleaseForceLock(void);
void sdCoreProbeVHIDNow(void);
void sdCoreRequestScreenRecordingPermission(void);
void sdCoreRequestAccessibilityPermission(void);
const char *sdCoreLogFilePath(void);
const char *sdCoreControlSocketPath(void);
void sdCoreLogMessage(const char *msg);
int  sdRunE2ETestSuite(pid_t targetPid, const char *logOutPath);

#ifdef __cplusplus
}
#endif

#endif // SKYPRO_CORE_BRIDGE_H

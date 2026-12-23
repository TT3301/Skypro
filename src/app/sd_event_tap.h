// sd_event_tap.h — P-Core Mach RT CGEventTap engine (Kernel Virtual HID only)

#ifndef SD_EVENT_TAP_H
#define SD_EVENT_TAP_H

#import <Foundation/Foundation.h>

void sdEventTapStartThread(void);
void sdSetInputMode(int newMode);
void sdSyncPrerequisitesState(BOOL allReady);
BOOL sdEventTapSetMoveTunnelEnabled(BOOL enabled);
void sdEventTapHealthCheck(void);
void sdEventTapEnsureOrderBeforeRelay(BOOL urgent);

#endif // SD_EVENT_TAP_H

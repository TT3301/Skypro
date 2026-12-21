// sd_hid_relay.h — Asynchronous HID relay queue, worker thread, and anti-stick watchdog

#ifndef SD_HID_RELAY_H
#define SD_HID_RELAY_H

#import <CoreGraphics/CoreGraphics.h>
#include <stdatomic.h>
#include <stdint.h>

typedef enum {
    SDRelayMouseMove = 1,
    SDRelayMouseDown = 2,
    SDRelayMouseUp   = 3,
    SDRelayScroll    = 4,
    SDRelayKeyDown   = 5,
    SDRelayKeyUp     = 6,
    SDRelayFlags     = 7,
    SDRelayResetAll  = 8,
} SDRelayKind;

typedef struct {
    int      kind;
    double   x;
    double   y;
    uint8_t  buttonBit; // bit0=L, bit1=R, bit2=M
    int8_t   wheelY;
    int8_t   wheelX;
    uint16_t keyCode;
    uint64_t cgFlags;
    // Set under relay lock; worker discards items older than current ResetAll epoch.
    uint64_t generation;
} SDRelayItem;

// Lock-free readable status for EventTap hot path
extern _Atomic uint32_t gActiveVHIDButtons;
extern _Atomic int      gActiveVHIDKbdHeld;
extern _Atomic uint64_t gLastVHIDPointingUsec;
extern _Atomic uint64_t gLastVHIDKbdUsec;
extern _Atomic int      gAbortConverge;

// f42 tag tunnel (allows upstream Session monitors to see f42 before AnnotatedSession strips it)
extern _Atomic int64_t  gCarryF42;
extern _Atomic uint64_t gCarryF42ExpireUsec;

int8_t sdClampInt8(double v, int maxAbs);

int  sdRelayEnqueue(const SDRelayItem *it);
void sdRelayEnqueueResetAll(void);

// Thread-safe predicted modifier check (avoids race with hidRelayThread's lagging state)
int  sdRelayIsNoopFlagsChanged(uint8_t newMod);

// Lock-free real cursor tracker & synthetic pre-warp counter (for experimental humanized cursor)
void sdRelayRecordRealCursor(CGPoint pt);
void sdRelaySeedRealCursorFromOS(void);
void sdRelayNotifySyntheticMouseWarp(void);

void sdRelayStartThread(void);

#endif // SD_HID_RELAY_H

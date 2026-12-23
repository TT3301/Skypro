// sd_tap_order.h — Pure tap-ordering audit helper for CGGetEventTapList()
//
// macOS CGGetEventTapList() returns taps newest-first (index 0 is most recently created).
// - At kCGAnnotatedSessionEventTap, Skypro registers with kCGTailAppendEventTap so upstream
//   monitors observe the tunneled f42 tag BEFORE Skypro strips f42 -> 0 at the true tail.
//   If another process later registers an enabled tap at kCGAnnotatedSessionEventTap with an
//   overlapping event mask, it appears before ours in CGGetEventTapList() and (if appended to
//   the tail) would run AFTER Skypro's strip unless Skypro re-seats to the true tail.
// - At kCGHIDEventTap, Skypro registers with kCGHeadInsertEventTap so f42 is stamped onto
//   VHID kernel events BEFORE any other HID tap inspects them. If another process later
//   registers an enabled tap at kCGHIDEventTap with an overlapping mask, Skypro re-seats to
//   the true head.

#ifndef SD_TAP_ORDER_H
#define SD_TAP_ORDER_H

#include <CoreGraphics/CoreGraphics.h>
#include <stdint.h>
#include <sys/types.h>

// Returns 1 if an enabled foreign tap with overlapping mask was created more recently than
// `myPid`'s own tap at `tapPoint` whose mask equals `myMask` (i.e. appears at a lower index
// in the newest-first `list`). Matching `t->eventsOfInterest == myMask` lets Skypro cleanly
// distinguish multiple own taps at the same tapPoint (e.g. full-mask Session/Annotated taps
// vs. move-split SessionTail/AnnotatedHead taps).
static inline int sdTapListHasNewerForeignTap(const CGEventTapInformation *list,
                                              uint32_t count,
                                              pid_t myPid,
                                              CGEventTapLocation tapPoint,
                                              CGEventMask myMask) {
    if (!list || count == 0 || myMask == 0) return 0;
    int sawForeignNewer = 0;
    for (uint32_t i = 0; i < count; i++) {
        const CGEventTapInformation *t = &list[i];
        if (t->tapPoint != tapPoint) continue;
        if (t->tappingProcess == myPid) {
            if (!t->enabled) continue;
            if (t->processBeingTapped != 0) continue;
            if (t->eventsOfInterest != myMask) continue;
            return sawForeignNewer;
        }
        if (t->enabled && t->processBeingTapped == 0 && (t->eventsOfInterest & myMask) != 0) {
            sawForeignNewer = 1;
        }
    }
    return 0;
}

// Sliding-window burst limiter for tap re-seating:
// - Allows rapid consecutive AI actions (e.g. an agent creating a fresh tap per move/click
//   every 200-500ms) with a 100ms minimum spacing.
// - Protects against hostile ping-pong loops: if >= SD_TAP_RESEAT_BURST_MAX reseats occur
//   within SD_TAP_RESEAT_WINDOW_USEC, enters a 2.0s backoff.
#define SD_TAP_RESEAT_MIN_GAP_USEC   100000ULL
#define SD_TAP_RESEAT_WINDOW_USEC   2000000ULL
#define SD_TAP_RESEAT_BACKOFF_USEC  2000000ULL
#define SD_TAP_RESEAT_BURST_MAX     8

typedef struct {
    uint64_t recentUsec[SD_TAP_RESEAT_BURST_MAX];
    int      count;
    uint64_t lastAllowedUsec;
    uint64_t backoffUntilUsec;
} SDTapReseatLimiter;

static inline int sdTapReseatLimiterAllow(SDTapReseatLimiter *lim, uint64_t nowUsec) {
    if (!lim) return 0;
    if (lim->backoffUntilUsec != 0 && nowUsec < lim->backoffUntilUsec) {
        return 0;
    }
    if (lim->lastAllowedUsec != 0 && nowUsec >= lim->lastAllowedUsec &&
        (nowUsec - lim->lastAllowedUsec) < SD_TAP_RESEAT_MIN_GAP_USEC) {
        return 0;
    }

    int kept = 0;
    for (int i = 0; i < lim->count && i < SD_TAP_RESEAT_BURST_MAX; i++) {
        uint64_t t = lim->recentUsec[i];
        if (nowUsec >= t && (nowUsec - t) < SD_TAP_RESEAT_WINDOW_USEC) {
            lim->recentUsec[kept++] = t;
        }
    }
    lim->count = kept;

    if (lim->count >= SD_TAP_RESEAT_BURST_MAX) {
        lim->backoffUntilUsec = nowUsec + SD_TAP_RESEAT_BACKOFF_USEC;
        return 0;
    }

    lim->recentUsec[lim->count++] = nowUsec;
    lim->lastAllowedUsec = nowUsec;
    lim->backoffUntilUsec = 0;
    return 1;
}

#endif // SD_TAP_ORDER_H

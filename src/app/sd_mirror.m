// sd_mirror.m — Behind-window mirror manager and global capture-protected window discovery

#import "sd_mirror.h"
#import "sd_skylight.h"
#import "sd_state.h"

#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <pthread.h>
#include <unistd.h>

#define SD_MAX_TRACKED_WINDOWS 32
#define SD_MAX_MIRROR_WINDOWS  64

@interface SDMirrorWindow : NSWindow
@end

@implementation SDMirrorWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface SDMirrorEntry : NSObject
@property (nonatomic, assign) CGWindowID targetWid;
@property (nonatomic, retain) SDMirrorWindow *window;
@property (nonatomic, assign) CGRect lastCocoaFrame;
@property (nonatomic, assign) int lastLayer;
@property (nonatomic, assign) BOOL orderedIn;
@end

static void orderOutMirrorWindow(SDMirrorWindow *mw, BOOL destroyWin) {
    if (!mw) return;
    NSInteger wn = mw.windowNumber;
    [mw orderOut:nil];
    if (wn > 0) {
        sdSLSOrderWindow((uint32_t)wn, 0 /* kCGSOrderOut */, 0);
    }
    if (destroyWin) {
        [mw close];
    }
}

@implementation SDMirrorEntry
- (void)dealloc {
    orderOutMirrorWindow(_window, YES);
    [_window release];
    [super dealloc];
}
@end

typedef struct {
    CGWindowID targetWid;
    CGWindowID mirrorWid;
} SDWidPair;

typedef struct {
    CGWindowID wid;
    pid_t      ownerPid;
    char       ownerName[64];
    CGRect     frame;
    int        layer;
    int        zIndex;
} SDWinInfo;

typedef struct {
    CGWindowID wid;
    CGRect     lastFrame;
    uint64_t   lastMoveUsec;
    int        reorderRetries;
} SDMotionTrack;

typedef struct {
    CGWindowID wid;
    CGRect     frame;
    int        layer;
    uint8_t    moving;
    uint8_t    needsReorder;
    CGImageRef img;
} SDMirrorSnapItem;

static NSMutableDictionary *gMirrorsByWid = nil; // Main thread only
static CGFloat         gCachedMainScreenH = 0.0; // Main thread only

static pthread_mutex_t gMirrorWidMapLock = PTHREAD_MUTEX_INITIALIZER;
static SDWidPair       gMirrorWidPairs[SD_MAX_MIRROR_WINDOWS];
static int             gMirrorWidPairCount = 0;

static pthread_mutex_t gTrackRectLock = PTHREAD_MUTEX_INITIALIZER;
static CGRect          gTrackedProtectedRects[SD_MAX_TRACKED_WINDOWS];
static int             gTrackedProtectedCount = 0;

static _Atomic int     gApplyInFlight = 0;
static SDMirrorSnapItem gPendingItems[SD_MAX_TRACKED_WINDOWS];
static int             gPendingItemCount = 0;

static pthread_mutex_t gCaptureWakeLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  gCaptureWakeCond = PTHREAD_COND_INITIALIZER;
static int             gCaptureWakeFlag = 0;

static SDMotionTrack   gMotionTracks[SD_MAX_MIRROR_WINDOWS];
static int             gMotionTrackCount = 0;

static void refreshCachedScreenHeightOnMain(void) {
    NSArray *screens = [NSScreen screens];
    gCachedMainScreenH = (screens.count > 0) ? ((NSScreen *)screens.firstObject).frame.size.height : 967.0;
}

void sdMirrorInitMain(void) {
    if (!gMirrorsByWid) {
        gMirrorsByWid = [[NSMutableDictionary alloc] init];
        refreshCachedScreenHeightOnMain();
        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationDidChangeScreenParametersNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
                        refreshCachedScreenHeightOnMain();
                    }];
    }
}

void sdMirrorWakeCaptureThread(void) {
    // Non-blocking try-lock so real-time P-Core EventTap threads never stall
    if (pthread_mutex_trylock(&gCaptureWakeLock) == 0) {
        gCaptureWakeFlag = 1;
        pthread_cond_signal(&gCaptureWakeCond);
        pthread_mutex_unlock(&gCaptureWakeLock);
    }
}

static void sdMirrorSleepUsec(useconds_t usec) {
    struct timespec rel;
    rel.tv_sec  = (time_t)(usec / 1000000u);
    rel.tv_nsec = (long)(usec % 1000000u) * 1000L;
    pthread_mutex_lock(&gCaptureWakeLock);
    if (!gCaptureWakeFlag) {
        (void)pthread_cond_timedwait_relative_np(&gCaptureWakeCond, &gCaptureWakeLock, &rel);
    }
    gCaptureWakeFlag = 0;
    pthread_mutex_unlock(&gCaptureWakeLock);
}

static void syncMirrorWidPairsOnMain(void) {
    pthread_mutex_lock(&gMirrorWidMapLock);
    gMirrorWidPairCount = 0;
    for (NSNumber *key in gMirrorsByWid) {
        if (gMirrorWidPairCount >= SD_MAX_MIRROR_WINDOWS) break;
        SDMirrorEntry *e = [gMirrorsByWid objectForKey:key];
        if (e && e.window && e.window.windowNumber > 0) {
            gMirrorWidPairs[gMirrorWidPairCount].targetWid = e.targetWid;
            gMirrorWidPairs[gMirrorWidPairCount].mirrorWid = (CGWindowID)e.window.windowNumber;
            gMirrorWidPairCount++;
        }
    }
    pthread_mutex_unlock(&gMirrorWidMapLock);
}

static CGWindowID lookupMirrorWid(CGWindowID targetWid) {
    CGWindowID res = 0;
    pthread_mutex_lock(&gMirrorWidMapLock);
    for (int i = 0; i < gMirrorWidPairCount; i++) {
        if (gMirrorWidPairs[i].targetWid == targetWid) {
            res = gMirrorWidPairs[i].mirrorWid;
            break;
        }
    }
    pthread_mutex_unlock(&gMirrorWidMapLock);
    return res;
}

static NSScreen *bestScreenForCocoaRect(NSRect cocoaRect) {
    NSScreen *best = nil;
    CGFloat bestArea = 0;
    for (NSScreen *scr in [NSScreen screens]) {
        NSRect inter = NSIntersectionRect(cocoaRect, scr.frame);
        if (NSIsEmptyRect(inter)) continue;
        CGFloat area = inter.size.width * inter.size.height;
        if (area > bestArea) {
            bestArea = area;
            best = scr;
        }
    }
    return best ? best : [NSScreen mainScreen];
}

static SDMirrorEntry *createMirrorEntry(CGWindowID targetWid, NSRect cocoaRect, int targetLayer) {
    SDMirrorWindow *w = [[SDMirrorWindow alloc] initWithContentRect:cocoaRect
                                                          styleMask:NSWindowStyleMaskBorderless
                                                            backing:NSBackingStoreBuffered
                                                              defer:NO];
    w.opaque = NO;
    w.backgroundColor = [NSColor clearColor];
    w.hasShadow = NO;
    w.level = targetLayer;
    w.ignoresMouseEvents = YES;
    w.hidesOnDeactivate = NO;
    w.canHide = NO;
    w.releasedWhenClosed = NO;
    w.acceptsMouseMovedEvents = NO;
    w.collectionBehavior = NSWindowCollectionBehaviorStationary |
                           NSWindowCollectionBehaviorIgnoresCycle |
                           NSWindowCollectionBehaviorFullScreenAuxiliary;
    w.sharingType = NSWindowSharingReadOnly;

    NSView *v = w.contentView;
    v.wantsLayer = YES;
    v.layer.opaque = YES;
    v.layer.backgroundColor = [[NSColor clearColor] CGColor];
    v.layer.contentsGravity = kCAGravityResize;
    v.layer.masksToBounds = YES;
    NSScreen *scr = bestScreenForCocoaRect(cocoaRect);
    v.layer.contentsScale = scr ? scr.backingScaleFactor : 2.0;

    SDMirrorEntry *e = [[SDMirrorEntry alloc] init];
    e.targetWid = targetWid;
    e.window = w;
    e.lastCocoaFrame = cocoaRect;
    e.lastLayer = targetLayer;
    e.orderedIn = NO;
    [w release];
    return e;
}

void sdMirrorHideAllImmediatelyOnMain(void) {
    if (!gMirrorsByWid) return;
    for (NSNumber *key in gMirrorsByWid) {
        SDMirrorEntry *e = [gMirrorsByWid objectForKey:key];
        if (e.orderedIn) {
            orderOutMirrorWindow(e.window, NO);
            e.orderedIn = NO;
        }
    }
    atomic_store(&gMirrorWindows, 0);
}

void sdMirrorClearAllOnMain(void) {
    if (!gMirrorsByWid) return;
    for (NSNumber *key in [gMirrorsByWid allKeys]) {
        SDMirrorEntry *e = [gMirrorsByWid objectForKey:key];
        orderOutMirrorWindow(e.window, YES);
        sdLog("mirror remove wid=%u", key.unsignedIntValue);
    }
    [gMirrorsByWid removeAllObjects];
    syncMirrorWidPairsOnMain();
    atomic_store(&gMirrorWindows, 0);
}

static void applyPendingSnapshotOnMain(void) {
    sdMirrorInitMain();
    int count = gPendingItemCount;

    if (!atomic_load(&gMirrorEnabled) || !atomic_load(&gPrerequisitesReady)) {
        for (int i = 0; i < count; i++) {
            if (gPendingItems[i].img) {
                CGImageRelease(gPendingItems[i].img);
                gPendingItems[i].img = NULL;
            }
        }
        gPendingItemCount = 0;
        if (gMirrorsByWid.count > 0) {
            sdMirrorClearAllOnMain();
        }
        return;
    }

    if (count == 0 && gMirrorsByWid.count == 0) {
        return;
    }

    CGFloat mainH = (gCachedMainScreenH > 0.0) ? gCachedMainScreenH : 967.0;
    CGWindowID seenWids[SD_MAX_TRACKED_WINDOWS];
    int seenCount = 0;
    int activeVisible = 0;
    BOOL mapChanged = NO;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    for (int i = 0; i < count; i++) {
        SDMirrorSnapItem *it = &gPendingItems[i];
        CGWindowID wid = it->wid;
        CGRect cg = it->frame;
        int targetLayer = it->layer;
        BOOL moving = (it->moving != 0);
        BOOL needsReorder = (it->needsReorder != 0);
        CGImageRef img = it->img;
        it->img = NULL;

        if (seenCount < SD_MAX_TRACKED_WINDOWS) {
            seenWids[seenCount++] = wid;
        }

        NSNumber *key = @(wid);
        NSRect cocoa = NSMakeRect(cg.origin.x, mainH - (cg.origin.y + cg.size.height),
                                  cg.size.width, cg.size.height);

        SDMirrorEntry *e = [gMirrorsByWid objectForKey:key];
        if (moving) {
            if (img) CGImageRelease(img);
            if (e && e.orderedIn) {
                orderOutMirrorWindow(e.window, NO);
                e.orderedIn = NO;
            }
            continue;
        }

        if (!e) {
            e = createMirrorEntry(wid, cocoa, targetLayer);
            [gMirrorsByWid setObject:e forKey:key];
            [e release];
            mapChanged = YES;
            needsReorder = YES;
            sdLog("mirror add wid=%u mirrorWid=%ld layer=%d cg=(%.0f,%.0f %.0fx%.0f) img=%zux%zu",
                  (unsigned)wid, (long)e.window.windowNumber, targetLayer,
                  cg.origin.x, cg.origin.y, cg.size.width, cg.size.height,
                  img ? CGImageGetWidth(img) : 0, img ? CGImageGetHeight(img) : 0);
        }

        SDMirrorWindow *mw = e.window;
        if (e.lastLayer != targetLayer) {
            mw.level = targetLayer;
            e.lastLayer = targetLayer;
            needsReorder = YES;
        }
        if (!NSEqualRects(e.lastCocoaFrame, cocoa)) {
            [mw setFrame:cocoa display:NO];
            e.lastCocoaFrame = cocoa;
            NSScreen *scr = bestScreenForCocoaRect(cocoa);
            if (scr) mw.contentView.layer.contentsScale = scr.backingScaleFactor;
            needsReorder = YES;
        }
        if (img) {
            mw.contentView.layer.contents = (__bridge id)img;
            CGImageRelease(img);
        }

        if (!e.orderedIn || needsReorder) {
            [mw orderWindow:NSWindowBelow relativeTo:(NSInteger)wid];
            if (mw.windowNumber > 0) {
                sdSLSOrderWindow((uint32_t)mw.windowNumber, -1 /* kCGSOrderBelow */, wid);
            }
            e.orderedIn = YES;
        }
        activeVisible++;
    }
    gPendingItemCount = 0;

    if ((int)gMirrorsByWid.count > seenCount || seenCount == 0) {
        for (NSNumber *key in [gMirrorsByWid allKeys]) {
            CGWindowID kwid = key.unsignedIntValue;
            BOOL found = NO;
            for (int j = 0; j < seenCount; j++) {
                if (seenWids[j] == kwid) { found = YES; break; }
            }
            if (!found) {
                SDMirrorEntry *e = [gMirrorsByWid objectForKey:key];
                orderOutMirrorWindow(e.window, YES);
                [gMirrorsByWid removeObjectForKey:key];
                mapChanged = YES;
                sdLog("mirror remove wid=%u", (unsigned)kwid);
            }
        }
    }

    [CATransaction commit];
    if (mapChanged) syncMirrorWidPairsOnMain();
    atomic_store(&gMirrorWindows, activeVisible);
}

BOOL sdMirrorIsExcludedOwner(NSString *owner) {
    if (!owner || owner.length == 0) return YES;
    static NSSet *excluded = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        excluded = [[NSSet alloc] initWithObjects:
            @"Skypro", @"SkyPro", @"SkyDriver", @"Window Server",
            @"Dock", @"程序坞",
            @"ControlCenter", @"控制中心",
            @"NotificationCenter", @"通知中心",
            @"SystemUIServer", @"loginwindow",
            @"Spotlight", @"聚焦",
            @"Screen Sharing", @"屏幕共享",
            @"Wallpaper", @"UniversalControl", @"AirPlayUIAgent",
            nil];
    });
    return [excluded containsObject:owner];
}

int sdMirrorIsWindowCaptureProtected(CGWindowID wid, int cgSharingState) {
    if (!CGPreflightScreenCaptureAccess()) return 0;
    if (cgSharingState != 0) return 0;
    int32_t slsState = -1;
    if (sdSLSGetWindowSharingState((uint32_t)wid, &slsState) == 0 && slsState > 0) {
        return 0;
    }
    return 1;
}

int sdMirrorPointInProtectedChrome(CGPoint pt) {
    int hit = 0;
    pthread_mutex_lock(&gTrackRectLock);
    for (int i = 0; i < gTrackedProtectedCount; i++) {
        CGRect r = gTrackedProtectedRects[i];
        CGRect outer = CGRectInset(r, -6, -6);
        if (!CGRectContainsPoint(outer, pt)) continue;
        BOOL inTitleBar = (pt.y <= r.origin.y + 44.0);
        BOOL nearEdge = (fabs(pt.x - r.origin.x) <= 8.0 ||
                         fabs(pt.x - (r.origin.x + r.size.width)) <= 8.0 ||
                         fabs(pt.y - (r.origin.y + r.size.height)) <= 8.0);
        if (inTitleBar || nearEdge) {
            hit = 1;
            break;
        }
    }
    pthread_mutex_unlock(&gTrackRectLock);
    return hit;
}

int sdMirrorTrackedProtectedCount(void) {
    pthread_mutex_lock(&gTrackRectLock);
    int c = gTrackedProtectedCount;
    pthread_mutex_unlock(&gTrackRectLock);
    return c;
}

static SDMotionTrack *findOrAddMotionTrack(CGWindowID wid, CGRect curFrame, BOOL *isNew) {
    for (int i = 0; i < gMotionTrackCount; i++) {
        if (gMotionTracks[i].wid == wid) {
            *isNew = NO;
            return &gMotionTracks[i];
        }
    }
    if (gMotionTrackCount < SD_MAX_MIRROR_WINDOWS) {
        SDMotionTrack *t = &gMotionTracks[gMotionTrackCount++];
        t->wid = wid;
        t->lastFrame = curFrame;
        t->lastMoveUsec = 0;
        t->reorderRetries = 0;
        *isNew = YES;
        return t;
    }
    *isNew = YES;
    return NULL;
}

static void pruneMotionTracks(const SDWinInfo *wins, int nw) {
    int out = 0;
    for (int i = 0; i < gMotionTrackCount; i++) {
        BOOL alive = NO;
        for (int j = 0; j < nw; j++) {
            if (wins[j].wid == gMotionTracks[i].wid) { alive = YES; break; }
        }
        if (alive) {
            if (out != i) gMotionTracks[out] = gMotionTracks[i];
            out++;
        }
    }
    gMotionTrackCount = out;
}

static uint64_t sdMirrorInputIdleUsec(uint64_t now) {
    uint64_t lastAct = atomic_load_explicit(&gLastInputActivityUsec, memory_order_relaxed);
    uint64_t tapIdle = (lastAct != 0 && now >= lastAct) ? (now - lastAct) : 10000000ULL;
    // Also query CoreGraphics's lock-free session input idle clock so Mirror-Only mode
    // (when CGEventTaps are disabled) and pointer hover still ramp smoothly to 30 FPS.
    CFTimeInterval cgSecs = CGEventSourceSecondsSinceLastEventType(
        kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
    if (isfinite(cgSecs) && cgSecs >= 0.0 && cgSecs < 10.0) {
        uint64_t cgIdle = (uint64_t)(cgSecs * 1000000.0);
        if (cgIdle < tapIdle) return cgIdle;
    }
    return tapIdle;
}

static BOOL rectRoughlyEqual(CGRect a, CGRect b) {
    return fabs(a.origin.x - b.origin.x) < 0.5 &&
           fabs(a.origin.y - b.origin.y) < 0.5 &&
           fabs(a.size.width - b.size.width) < 0.5 &&
           fabs(a.size.height - b.size.height) < 0.5;
}

static void *captureThread(void *arg) {
    (void)arg;
    // Pin to Apple Silicon E-Core (UTILITY) so high-rate input threads on P-Cores are never preempted.
    (void)pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    int slsNullLogged = 0;
    int lastLoggedWins = -1;
    BOOL hadTrackedMirrors = NO;
    const pid_t myPid = getpid();
    const CGWindowListOption listOpts = kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements;

    while (1) {
        @autoreleasepool {
            BOOL wantMirror = (atomic_load_explicit(&gMirrorEnabled, memory_order_relaxed) != 0 &&
                               atomic_load_explicit(&gPrerequisitesReady, memory_order_relaxed) != 0);
            if (!wantMirror) {
                if (hadTrackedMirrors) {
                    hadTrackedMirrors = NO;
                    dispatch_async(dispatch_get_main_queue(), ^{ sdMirrorClearAllOnMain(); });
                }
                sdMirrorSleepUsec(500000);
                continue;
            }

            int expected = 0;
            if (!atomic_compare_exchange_strong(&gApplyInFlight, &expected, 1)) {
                usleep(8000);
                continue;
            }

            CFArrayRef list = CGWindowListCopyWindowInfo(listOpts, kCGNullWindowID);
            if (!list) {
                atomic_store(&gApplyInFlight, 0);
                sdMirrorSleepUsec(200000);
                continue;
            }

            uint64_t now = sdNowUsec();
            SDWinInfo wins[SD_MAX_TRACKED_WINDOWS];
            int nw = 0;
            CGWindowID selfWids[SD_MAX_MIRROR_WINDOWS];
            int selfZ[SD_MAX_MIRROR_WINDOWS];
            int nSelf = 0;

            CFIndex n = CFArrayGetCount(list);
            for (CFIndex i = 0; i < n; i++) {
                CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(list, i);
                CFNumberRef pidRef = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowOwnerPID);
                if (!pidRef) continue;
                int ownerPid = 0;
                CFNumberGetValue(pidRef, kCFNumberIntType, &ownerPid);

                if (ownerPid == myPid) {
                    CFNumberRef numRef = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowNumber);
                    int widInt = 0;
                    if (numRef && CFNumberGetValue(numRef, kCFNumberIntType, &widInt) && widInt != 0) {
                        if (nSelf < SD_MAX_MIRROR_WINDOWS) {
                            selfWids[nSelf] = (CGWindowID)widInt;
                            selfZ[nSelf] = (int)i;
                            nSelf++;
                        }
                    }
                    continue;
                }
                if (nw >= SD_MAX_TRACKED_WINDOWS) continue;

                // Fast-reject ~99% of normal windows BEFORE bounds/alpha/owner/SLS checks!
                int sharingState = 1;
                CFNumberRef shRef = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowSharingState);
                if (shRef) CFNumberGetValue(shRef, kCFNumberIntType, &sharingState);
                if (sharingState != 0) continue;

                int layer = 0;
                CFNumberRef layerRef = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowLayer);
                if (layerRef) CFNumberGetValue(layerRef, kCFNumberIntType, &layer);
                if (layer < 0 || layer >= 20) continue;

                CFNumberRef numRef = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowNumber);
                if (!numRef) continue;
                int widInt = 0;
                CFNumberGetValue(numRef, kCFNumberIntType, &widInt);
                if (widInt == 0) continue;

                CFDictionaryRef boundsDict = (CFDictionaryRef)CFDictionaryGetValue(d, kCGWindowBounds);
                CGRect r = CGRectZero;
                if (!boundsDict || !CGRectMakeWithDictionaryRepresentation(boundsDict, &r)) continue;
                if (r.size.width < 40 || r.size.height < 40) continue;

                double alpha = 1.0;
                CFNumberRef alphaRef = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowAlpha);
                if (alphaRef) CFNumberGetValue(alphaRef, kCFNumberDoubleType, &alpha);
                if (alpha < 0.05) continue;

                NSString *ownerName = (__bridge NSString *)CFDictionaryGetValue(d, kCGWindowOwnerName);
                if (sdMirrorIsExcludedOwner(ownerName)) continue;

                int32_t slsState = -1;
                if (sdSLSGetWindowSharingState((uint32_t)widInt, &slsState) == 0 && slsState > 0) {
                    continue;
                }

                wins[nw].wid = (CGWindowID)widInt;
                wins[nw].ownerPid = (pid_t)ownerPid;
                snprintf(wins[nw].ownerName, sizeof(wins[nw].ownerName), "%s",
                         ownerName ? ownerName.UTF8String : "App");
                wins[nw].frame = r;
                wins[nw].layer = layer;
                wins[nw].zIndex = (int)i;
                nw++;
            }
            CFRelease(list);

            pthread_mutex_lock(&gTrackRectLock);
            gTrackedProtectedCount = nw;
            for (int i = 0; i < nw; i++) {
                gTrackedProtectedRects[i] = wins[i].frame;
            }
            pthread_mutex_unlock(&gTrackRectLock);

            if (nw != lastLoggedWins) {
                lastLoggedWins = nw;
                sdLog("global mirror protected windows changed: wins=%d frames=%llu fails=%llu",
                      nw, atomic_load(&gCapturedFrames), atomic_load(&gCaptureFails));
            }

            if (nw == 0 && !hadTrackedMirrors) {
                // Zero protected windows and zero existing mirrors: ZERO main-thread wakeups!
                atomic_store(&gApplyInFlight, 0);
                sdMirrorSleepUsec(600000);
                continue;
            }

            if (!atomic_load_explicit(&gMirrorEnabled, memory_order_relaxed) ||
                !atomic_load_explicit(&gPrerequisitesReady, memory_order_relaxed)) {
                atomic_store(&gApplyInFlight, 0);
                sdMirrorSleepUsec(250000);
                continue;
            }

            pruneMotionTracks(wins, nw);

            BOOL anyMoving = NO;
            BOOL anyNewOrReorder = NO;
            uint64_t lastDrag = atomic_load_explicit(&gLastChromeDragUsec, memory_order_relaxed);
            BOOL dragSuppressed = (atomic_load_explicit(&gActiveChromeDrag, memory_order_relaxed) != 0) ||
                                  (lastDrag != 0 && now >= lastDrag && (now - lastDrag) < 80000ULL);

            int outCount = 0;
            for (int i = 0; i < nw; i++) {
                BOOL isNew = NO;
                SDMotionTrack *mt = findOrAddMotionTrack(wins[i].wid, wins[i].frame, &isNew);
                BOOL moving = dragSuppressed;
                if (mt) {
                    if (!isNew && !rectRoughlyEqual(mt->lastFrame, wins[i].frame)) {
                        mt->lastFrame = wins[i].frame;
                        mt->lastMoveUsec = now;
                        moving = YES;
                    } else if (mt->lastMoveUsec != 0 && now >= mt->lastMoveUsec &&
                               (now - mt->lastMoveUsec) < 80000ULL) {
                        moving = YES;
                    }
                }
                if (moving) anyMoving = YES;

                CGWindowID mwid = lookupMirrorWid(wins[i].wid);
                int mZ = -1;
                if (mwid != 0) {
                    for (int s = 0; s < nSelf; s++) {
                        if (selfWids[s] == mwid) { mZ = selfZ[s]; break; }
                    }
                }
                BOOL needsReorder = (mwid == 0) || (mZ != wins[i].zIndex + 1);
                if (mt) {
                    if (needsReorder) {
                        if (mt->reorderRetries < 4) mt->reorderRetries++;
                    } else {
                        mt->reorderRetries = 0;
                    }
                }
                if (isNew || (needsReorder && (!mt || mt->reorderRetries <= 3))) {
                    anyNewOrReorder = YES;
                }

                CGImageRef img = NULL;
                if (!moving) {
                    atomic_fetch_add_explicit(&gCaptureCalls, 1, memory_order_relaxed);
                    img = sdSLSCaptureWindow(wins[i].wid, wins[i].frame);
                    if (!img) {
                        unsigned long long fails = atomic_fetch_add_explicit(&gCaptureFails, 1, memory_order_relaxed) + 1;
                        if (!slsNullLogged || (fails % 300) == 0) {
                            sdLog("SLS capture returned NULL wid=%u owner=%s fails=%llu",
                                  (unsigned)wins[i].wid, wins[i].ownerName, fails);
                            slsNullLogged = 1;
                        }
                        continue;
                    }
                    slsNullLogged = 0;
                    atomic_fetch_add_explicit(&gCapturedFrames, 1, memory_order_relaxed);
                }

                SDMirrorSnapItem *dst = &gPendingItems[outCount++];
                dst->wid          = wins[i].wid;
                dst->frame        = wins[i].frame;
                dst->layer        = wins[i].layer;
                dst->moving       = moving ? 1 : 0;
                dst->needsReorder = needsReorder ? 1 : 0;
                dst->img          = img;
            }

            gPendingItemCount = outCount;
            hadTrackedMirrors = (nw > 0);

            dispatch_async(dispatch_get_main_queue(), ^{
                applyPendingSnapshotOnMain();
                atomic_store(&gApplyInFlight, 0);
            });

            // Activity-driven adaptive cadence (woken instantly via sdMirrorWakeCaptureThread on interaction)
            BOOL protectedIsFront = NO;
            pid_t fp = atomic_load_explicit(&gFrontmostPid, memory_order_relaxed);
            for (int i = 0; i < nw; i++) {
                if (wins[i].ownerPid == fp) { protectedIsFront = YES; break; }
            }
            uint64_t idleUsec = sdMirrorInputIdleUsec(now);

            useconds_t sleepUs;
            if (anyMoving) {
                sleepUs = 20000;       // 50 Hz during window drag/resize
            } else if (anyNewOrReorder) {
                sleepUs = 25000;       // immediate settle on new/reordered window
            } else if (nw == 0) {
                sleepUs = 800000;      // 1.25 Hz idle scan when no protected windows exist
            } else if (!protectedIsFront) {
                sleepUs = (idleUsec < 2000000ULL) ? 350000 : 800000; // 1.25-3 Hz background protected window
            } else if (idleUsec < 1200000ULL) {
                sleepUs = 33000;       // 30 FPS smooth during active interaction
            } else if (idleUsec < 3500000ULL) {
                sleepUs = 140000;      // ~7 Hz short idle
            } else {
                sleepUs = 330000;      // 3 Hz deep idle (wakes in <0.1ms on any input)
            }
            sdMirrorSleepUsec(sleepUs);
        }
    }
    return NULL;
}

void sdMirrorStartCaptureThread(void) {
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    (void)pthread_create(&th, &attr, captureThread, NULL);
    pthread_attr_destroy(&attr);
}

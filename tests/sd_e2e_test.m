// sd_e2e_test.m — Standalone external-process E2E input injection test harness
// Invoked via: /Applications/Skypro.app/Contents/MacOS/Skypro --e2e-test <targetPid>
// Runs as an independent PID (distinct from the running Skypro daemon) while inheriting
// the signed app's Accessibility permission, exercising every macOS CGEvent injection path,
// EventSourceState, f42 userData write-lock variant, mouse/drag/scroll/keyboard/shortcut/
// modifier/Unicode/Emoji case end-to-end against a generic test target app.

#import "sd_macos_compat.h"
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/IOKitLib.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef kCGEventSystemDefined
#define kCGEventSystemDefined ((CGEventType)14)
#endif
static const int64_t kE2ESkyTag = 0x00534B5944524956LL; // 'SKYDRIV'

// Simulated upstream Session-layer passive monitor (matches loc=1 ListenOnly monitors)
static _Atomic int          gSessionMonActive     = 0;
static _Atomic int          gSessionMonTagged     = 0;
static _Atomic int          gSessionMonUntagged   = 0;
static _Atomic int          gSessionMonPhysical   = 0;
static _Atomic int64_t      gE2EVHIDMouseDevID    = 0;
static _Atomic(CFRunLoopRef) gSessionMonRL        = NULL;

static int64_t e2eLookupVHIDPointingDevID(void) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOHIDEventService");
    if (!matching) return 0;
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) return 0;
    io_object_t svc = IO_OBJECT_NULL;
    int64_t found = 0;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFTypeRef sn = IORegistryEntryCreateCFProperty(svc, CFSTR("SerialNumber"), kCFAllocatorDefault, 0);
        if (sn && CFGetTypeID(sn) == CFStringGetTypeID()) {
            if ([(__bridge NSString *)sn containsString:@"VirtualHIDPointing"]) {
                uint64_t entryId = 0;
                if (IORegistryEntryGetRegistryEntryID(svc, &entryId) == KERN_SUCCESS && entryId != 0) {
                    found = (int64_t)entryId;
                }
            }
        }
        if (sn) CFRelease(sn);
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
    return found;
}

static CGEventRef sessionMonCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef ev, void *refcon) {
    (void)proxy; (void)refcon;
    if (!atomic_load(&gSessionMonActive)) return ev;
    int64_t f41 = CGEventGetIntegerValueField(ev, 41);
    int64_t f42 = CGEventGetIntegerValueField(ev, 42);
    int64_t f87 = CGEventGetIntegerValueField(ev, 87);
    int64_t vhidMouse = atomic_load(&gE2EVHIDMouseDevID);
    if (f42 == kE2ESkyTag) {
        atomic_fetch_add(&gSessionMonTagged, 1);
    } else if (f41 == 0 && (type == kCGEventMouseMoved || type == kCGEventLeftMouseDragged) &&
               (vhidMouse == 0 || f87 != vhidMouse)) {
        // Ignore live human physical mouse wiggles during automated test
        atomic_fetch_add(&gSessionMonPhysical, 1);
    } else {
        atomic_fetch_add(&gSessionMonUntagged, 1);
        printf("  [SESSION_MON_UNTAGGED] type=%d f41=%lld f42=0x%llx f87=0x%llx\n",
               (int)type, (long long)f41, (unsigned long long)f42, (unsigned long long)f87);
        fflush(stdout);
    }
    return ev;
}

static void *sessionMonThread(void *arg) {
    (void)arg;
    const CGEventMask mouseMask =
        CGEventMaskBit(kCGEventLeftMouseDown)     | CGEventMaskBit(kCGEventLeftMouseUp)      |
        CGEventMaskBit(kCGEventRightMouseDown)    | CGEventMaskBit(kCGEventRightMouseUp)     |
        CGEventMaskBit(kCGEventMouseMoved)        | CGEventMaskBit(kCGEventLeftMouseDragged) |
        CGEventMaskBit(kCGEventRightMouseDragged) | CGEventMaskBit(kCGEventScrollWheel)      |
        CGEventMaskBit(kCGEventOtherMouseDown)    | CGEventMaskBit(kCGEventOtherMouseUp)     |
        CGEventMaskBit(kCGEventOtherMouseDragged);
    const CGEventMask kbdMask =
        CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) | CGEventMaskBit(kCGEventFlagsChanged);
    CFMachPortRef tapM = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
                                          kCGEventTapOptionListenOnly, mouseMask,
                                          sessionMonCallback, NULL);
    CFMachPortRef tapK = CGEventTapCreate(kCGAnnotatedSessionEventTap, kCGHeadInsertEventTap,
                                          kCGEventTapOptionListenOnly, kbdMask,
                                          sessionMonCallback, NULL);
    if (!tapM && !tapK) return NULL;
    CFRunLoopRef rl = CFRunLoopGetCurrent();
    atomic_store(&gSessionMonRL, rl);
    CFRunLoopSourceRef srcM = tapM ? CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tapM, 0) : NULL;
    CFRunLoopSourceRef srcK = tapK ? CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tapK, 0) : NULL;
    if (srcM) { CFRunLoopAddSource(rl, srcM, kCFRunLoopCommonModes); CGEventTapEnable(tapM, true); }
    if (srcK) { CFRunLoopAddSource(rl, srcK, kCFRunLoopCommonModes); CGEventTapEnable(tapK, true); }
    CFRunLoopRun();
    atomic_store(&gSessionMonRL, NULL);
    if (srcM) CFRelease(srcM);
    if (srcK) CFRelease(srcK);
    if (tapM) CFRelease(tapM);
    if (tapK) CFRelease(tapK);
    return NULL;
}

typedef enum {
    SDE2EPostHID       = 0,
    SDE2EPostSession   = 1,
    SDE2EPostAnnotated = 2,
    SDE2EPostToPid     = 3,
} SDE2EPostPath;

typedef enum {
    SDE2ESrcNull     = 0,
    SDE2ESrcHID      = 1,
    SDE2ESrcCombined = 2,
    SDE2ESrcPrivate  = 3,
} SDE2ESrcKind;

typedef enum {
    SDE2ETagNone      = 0,
    SDE2ETagSetField  = 1, // CGEventSetIntegerValueField(ev, 42, tag) -> locks f101 bit 0x02
    SDE2ETagSourceUD  = 2, // CGEventSourceSetUserData(src, tag)
    SDE2ETagArbitrary = 3, // arbitrary 64-bit tag via SetField
} SDE2ETagKind;

static CGEventSourceRef e2eMakeSource(SDE2ESrcKind sk, SDE2ETagKind tk) {
    if (sk == SDE2ESrcNull) return NULL;
    CGEventSourceStateID sid = kCGEventSourceStateHIDSystemState;
    if (sk == SDE2ESrcCombined) sid = kCGEventSourceStateCombinedSessionState;
    else if (sk == SDE2ESrcPrivate) sid = kCGEventSourceStatePrivate;
    CGEventSourceRef s = CGEventSourceCreate(sid);
    if (s && tk == SDE2ETagSourceUD) {
        CGEventSourceSetUserData(s, kE2ESkyTag);
    }
    return s;
}

static void e2eApplyTag(CGEventRef ev, SDE2ETagKind tk) {
    if (!ev) return;
    if (tk == SDE2ETagSetField) {
        CGEventSetIntegerValueField(ev, 42, kE2ESkyTag);
    } else if (tk == SDE2ETagArbitrary) {
        CGEventSetIntegerValueField(ev, 42, (int64_t)0xDEADBEEFCAFEBABELL);
    }
}

static void e2ePost(CGEventRef ev, SDE2EPostPath path, pid_t targetPid) {
    if (!ev) return;
    switch (path) {
        case SDE2EPostHID:       CGEventPost(kCGHIDEventTap, ev); break;
        case SDE2EPostSession:   CGEventPost(kCGSessionEventTap, ev); break;
        case SDE2EPostAnnotated: CGEventPost(kCGAnnotatedSessionEventTap, ev); break;
        case SDE2EPostToPid:     CGEventPostToPid(targetPid, ev); break;
    }
}

static void e2eMouseClick(CGPoint pt, CGMouseButton btn, int clickCount,
                          SDE2EPostPath path, SDE2ESrcKind sk, SDE2ETagKind tk,
                          pid_t targetPid, BOOL preSpoofZeroPid) {
    CGEventType downT = kCGEventLeftMouseDown;
    CGEventType upT   = kCGEventLeftMouseUp;
    if (btn == kCGMouseButtonRight)  { downT = kCGEventRightMouseDown; upT = kCGEventRightMouseUp; }
    if (btn == kCGMouseButtonCenter) { downT = kCGEventOtherMouseDown; upT = kCGEventOtherMouseUp; }

    CGEventSourceRef src = e2eMakeSource(sk, tk);
    // Move first so cursor lands cleanly on target
    CGEventRef mv = CGEventCreateMouseEvent(src, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    e2eApplyTag(mv, tk);
    if (preSpoofZeroPid && mv) {
        CGEventSetIntegerValueField(mv, 41, 0);
        CGEventSetIntegerValueField(mv, 87, 0);
    }
    e2ePost(mv, path, targetPid);
    if (mv) CFRelease(mv);
    usleep(30000);

    for (int c = 1; c <= clickCount; c++) {
        CGEventRef dn = CGEventCreateMouseEvent(src, downT, pt, btn);
        if (dn) {
            CGEventSetIntegerValueField(dn, kCGMouseEventClickState, c);
            e2eApplyTag(dn, tk);
            if (preSpoofZeroPid) {
                CGEventSetIntegerValueField(dn, 41, 0);
                CGEventSetIntegerValueField(dn, 87, 0);
            }
            e2ePost(dn, path, targetPid);
            CFRelease(dn);
        }
        usleep(28000);
        CGEventRef up = CGEventCreateMouseEvent(src, upT, pt, btn);
        if (up) {
            CGEventSetIntegerValueField(up, kCGMouseEventClickState, c);
            e2eApplyTag(up, tk);
            if (preSpoofZeroPid) {
                CGEventSetIntegerValueField(up, 41, 0);
                CGEventSetIntegerValueField(up, 87, 0);
            }
            e2ePost(up, path, targetPid);
            CFRelease(up);
        }
        usleep(35000);
    }
    if (src) CFRelease(src);
    usleep(65000);
}

static void e2eMouseDrag(CGPoint p0, CGPoint p1, SDE2EPostPath path, SDE2ESrcKind sk, SDE2ETagKind tk, pid_t targetPid) {
    CGEventSourceRef src = e2eMakeSource(sk, tk);
    CGEventRef mv = CGEventCreateMouseEvent(src, kCGEventMouseMoved, p0, kCGMouseButtonLeft);
    e2eApplyTag(mv, tk); e2ePost(mv, path, targetPid); if (mv) CFRelease(mv);
    usleep(25000);

    CGEventRef dn = CGEventCreateMouseEvent(src, kCGEventLeftMouseDown, p0, kCGMouseButtonLeft);
    e2eApplyTag(dn, tk); e2ePost(dn, path, targetPid); if (dn) CFRelease(dn);
    usleep(25000);

    for (int i = 1; i <= 4; i++) {
        double t = (double)i / 4.0;
        CGPoint p = CGPointMake(p0.x + (p1.x - p0.x) * t, p0.y + (p1.y - p0.y) * t);
        CGEventRef dr = CGEventCreateMouseEvent(src, kCGEventLeftMouseDragged, p, kCGMouseButtonLeft);
        e2eApplyTag(dr, tk); e2ePost(dr, path, targetPid); if (dr) CFRelease(dr);
        usleep(22000);
    }

    CGEventRef up = CGEventCreateMouseEvent(src, kCGEventLeftMouseUp, p1, kCGMouseButtonLeft);
    e2eApplyTag(up, tk); e2ePost(up, path, targetPid); if (up) CFRelease(up);
    if (src) CFRelease(src);
    usleep(45000);
}

static void e2eScroll(CGPoint pt, CGScrollEventUnit unit, int32_t dy, int32_t dx,
                      SDE2EPostPath path, SDE2ESrcKind sk, SDE2ETagKind tk, pid_t targetPid) {
    CGEventSourceRef src = e2eMakeSource(sk, tk);
    CGEventRef mv = CGEventCreateMouseEvent(src, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    e2eApplyTag(mv, tk); e2ePost(mv, path, targetPid); if (mv) CFRelease(mv);
    usleep(25000);

    CGEventRef sc = CGEventCreateScrollWheelEvent(src, unit, 2, dy, dx);
    if (sc) {
        CGEventSetLocation(sc, pt);
        e2eApplyTag(sc, tk);
        e2ePost(sc, path, targetPid);
        CFRelease(sc);
    }
    if (src) CFRelease(src);
    usleep(65000);
}

static void e2eKeyTap(uint16_t kc, CGEventFlags flags, SDE2EPostPath path,
                      SDE2ESrcKind sk, SDE2ETagKind tk, pid_t targetPid) {
    CGEventSourceRef src = e2eMakeSource(sk, tk);
    CGEventRef dn = CGEventCreateKeyboardEvent(src, kc, true);
    if (dn) {
        CGEventSetFlags(dn, flags);
        e2eApplyTag(dn, tk);
        e2ePost(dn, path, targetPid);
        CFRelease(dn);
    }
    usleep(25000);
    CGEventRef up = CGEventCreateKeyboardEvent(src, kc, false);
    if (up) {
        CGEventSetFlags(up, flags);
        e2eApplyTag(up, tk);
        e2ePost(up, path, targetPid);
        CFRelease(up);
    }
    if (src) CFRelease(src);
    usleep(35000);
}

static void e2eFlagsTap(uint16_t kc, CGEventFlags flags, SDE2EPostPath path,
                        SDE2ESrcKind sk, SDE2ETagKind tk, pid_t targetPid) {
    CGEventSourceRef src = e2eMakeSource(sk, tk);
    CGEventRef ev = CGEventCreateKeyboardEvent(src, kc, false);
    if (ev) {
        CGEventSetType(ev, kCGEventFlagsChanged);
        CGEventSetFlags(ev, flags);
        e2eApplyTag(ev, tk);
        e2ePost(ev, path, targetPid);
        CFRelease(ev);
    }
    if (src) CFRelease(src);
    usleep(18000);
}

static void e2eUnicodeType(uint16_t kc, NSString *str, BOOL unpairedKeyUp,
                           SDE2EPostPath path, SDE2ESrcKind sk, SDE2ETagKind tk, pid_t targetPid) {
    NSUInteger len = str.length;
    if (len == 0 || len > 16) return;
    UniChar ubuf[16];
    [str getCharacters:ubuf range:NSMakeRange(0, len)];

    CGEventSourceRef src = e2eMakeSource(sk, tk);
    CGEventRef dn = CGEventCreateKeyboardEvent(src, kc, true);
    if (dn) {
        CGEventSetFlags(dn, 0);
        CGEventKeyboardSetUnicodeString(dn, (UniCharCount)len, ubuf);
        e2eApplyTag(dn, tk);
        e2ePost(dn, path, targetPid);
        CFRelease(dn);
    }
    usleep(25000);
    CGEventRef up = CGEventCreateKeyboardEvent(src, kc, false);
    if (up) {
        CGEventSetFlags(up, 0);
        if (!unpairedKeyUp) {
            CGEventKeyboardSetUnicodeString(up, (UniCharCount)len, ubuf);
        }
        e2eApplyTag(up, tk);
        e2ePost(up, path, targetPid);
        CFRelease(up);
    }
    if (src) CFRelease(src);
    usleep(65000);
}

// Read-only AX lookup of a child element's screen center by AXIdentifier (never invokes AXAction!)
static BOOL e2eFindAXCenter(AXUIElementRef root, NSString *wantId, CGPoint *outCenter, int depth) {
    if (!root || depth > 8) return NO;
    CFTypeRef idVal = NULL;
    if (AXUIElementCopyAttributeValue(root, kAXIdentifierAttribute, &idVal) == kAXErrorSuccess && idVal) {
        BOOL match = (CFGetTypeID(idVal) == CFStringGetTypeID() && [(__bridge NSString *)idVal isEqualToString:wantId]);
        CFRelease(idVal);
        if (match) {
            CFTypeRef posVal = NULL, sizeVal = NULL;
            CGPoint pos = CGPointZero;
            CGSize sz = CGSizeZero;
            BOOL ok = NO;
            if (AXUIElementCopyAttributeValue(root, kAXPositionAttribute, &posVal) == kAXErrorSuccess && posVal) {
                AXValueGetValue((AXValueRef)posVal, kAXValueCGPointType, &pos);
                CFRelease(posVal);
                if (AXUIElementCopyAttributeValue(root, kAXSizeAttribute, &sizeVal) == kAXErrorSuccess && sizeVal) {
                    AXValueGetValue((AXValueRef)sizeVal, kAXValueCGSizeType, &sz);
                    CFRelease(sizeVal);
                    if (sz.width > 1 && sz.height > 1) {
                        *outCenter = CGPointMake(pos.x + sz.width * 0.5, pos.y + sz.height * 0.5);
                        ok = YES;
                    }
                }
            }
            return ok;
        }
    }
    CFTypeRef childrenVal = NULL;
    if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &childrenVal) == kAXErrorSuccess && childrenVal) {
        if (CFGetTypeID(childrenVal) == CFArrayGetTypeID()) {
            CFArrayRef arr = (CFArrayRef)childrenVal;
            CFIndex n = CFArrayGetCount(arr);
            for (CFIndex i = 0; i < n; i++) {
                AXUIElementRef ch = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
                if (e2eFindAXCenter(ch, wantId, outCenter, depth + 1)) {
                    CFRelease(childrenVal);
                    return YES;
                }
            }
        }
        CFRelease(childrenVal);
    }
    return NO;
}

static BOOL e2eFindWindowRect(pid_t pid, CGRect *outRect) {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!list) return NO;
    BOOL found = NO;
    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(list, i);
        int opid = 0, layer = -1;
        CFNumberRef r1 = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowOwnerPID);
        CFNumberRef r2 = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowLayer);
        if (r1) CFNumberGetValue(r1, kCFNumberIntType, &opid);
        if (r2) CFNumberGetValue(r2, kCFNumberIntType, &layer);
        if (opid != (int)pid || layer != 0) continue;
        CFDictionaryRef bd = (CFDictionaryRef)CFDictionaryGetValue(d, kCGWindowBounds);
        CGRect r = CGRectZero;
        if (bd && CGRectMakeWithDictionaryRepresentation(bd, &r) && r.size.width > 200 && r.size.height > 200) {
            *outRect = r;
            found = YES;
            break;
        }
    }
    CFRelease(list);
    return found;
}

// Resolve the tester's event log. The E2E suite passes SKYPRO_E2E_TARGET_LOG
// explicitly; without an override, fall back to SkyproTester's private per-user
// default (~/Library/Logs/SkyproTester/tester_events.log), never a fixed /tmp path.
static NSString *e2eStringFromFS(const char *s) {
    if (!s || !s[0]) return nil;
    return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:s length:strlen(s)];
}

static NSString *e2eTargetLogPath(void) {
    const char *env = getenv("SKYPRO_E2E_TARGET_LOG");
    if (!env || !env[0]) env = getenv("SKYDRIVER_E2E_TARGET_LOG");
    if (env && env[0]) return e2eStringFromFS(env);

    NSString *home = e2eStringFromFS(getenv("HOME"));
    if (!home) home = NSHomeDirectory();
    return [[home stringByAppendingPathComponent:@"Library/Logs/SkyproTester"]
                 stringByAppendingPathComponent:@"tester_events.log"];
}

static BOOL e2eUsesDefaultTargetLog(void) {
    const char *env = getenv("SKYPRO_E2E_TARGET_LOG");
    if (!env || !env[0]) env = getenv("SKYDRIVER_E2E_TARGET_LOG");
    return (!env || !env[0]);
}

// Truncate the target log in place (preserving the inode for the tester's append fd),
// refusing symlinks and enforcing owner-only 0600. Only the implicit default log
// directory (~/Library/Logs/SkyproTester) is created/kept at 0700.
static void e2eTruncateTargetLog(void) {
    NSString *path = e2eTargetLogPath();
    if (path.length == 0) return;

    if (e2eUsesDefaultTargetLog()) {
        NSString *dir = [path stringByDeletingLastPathComponent];
        if (dir.length == 0) return;
        const char *fsDir = dir.fileSystemRepresentation;
        struct stat dst;
        if (lstat(fsDir, &dst) != 0) {
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
            if (lstat(fsDir, &dst) != 0) return;
        }
        if (!S_ISDIR(dst.st_mode)) return; // symlink or non-directory: refuse
        if ((dst.st_mode & 0777) != 0700) (void)chmod(fsDir, 0700);
    }

    int fd = open(path.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return;
    (void)fchmod(fd, 0600); // also tightens pre-existing files created with a looser mode
    close(fd);
}

int sdRunE2ETestSuite(pid_t targetPid, const char *logOutPath) {
    @autoreleasepool {
        if (logOutPath && logOutPath[0]) {
            if (freopen(logOutPath, "w", stdout) != NULL) {
                (void)dup2(fileno(stdout), fileno(stderr));
            }
        }
        if (targetPid <= 0) {
            fprintf(stderr, "Usage: Skypro --e2e-test <targetPid> [outPath]\n");
            return 2;
        }
        printf("E2E_TCC axTrusted=%d postAccess=%d senderPid=%d\n",
               AXIsProcessTrusted() ? 1 : 0,
               CGPreflightPostEventAccess() ? 1 : 0,
               (int)getpid());
        fflush(stdout);
        if (!CGPreflightPostEventAccess()) {
            fprintf(stderr, "ERROR: CGPreflightPostEventAccess()==0 (must launch via LaunchServices `open -n -W`)\n");
            return 6;
        }
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:targetPid];
        if (!app) {
            fprintf(stderr, "Target pid %d not running\n", (int)targetPid);
            return 3;
        }
        [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        usleep(350000);

        CGRect wr = CGRectZero;
        if (!e2eFindWindowRect(targetPid, &wr)) {
            fprintf(stderr, "Target window not found on screen for pid=%d\n", (int)targetPid);
            return 5;
        }

        AXUIElementRef axApp = AXUIElementCreateApplication(targetPid);
        // Locate target controls dynamically (with safe window-relative fallbacks)
        CGPoint ptLike      = CGPointMake(wr.origin.x + 80,  wr.origin.y + 180);
        CGPoint ptConfirm   = CGPointMake(wr.origin.x + 210, wr.origin.y + 180);
        CGPoint ptMenu      = CGPointMake(wr.origin.x + 340, wr.origin.y + 180);
        CGPoint ptInput     = CGPointMake(wr.origin.x + 220, wr.origin.y + 390);
        CGPoint ptSend      = CGPointMake(wr.origin.x + 480, wr.origin.y + 390);
        CGPoint ptClearLog  = CGPointMake(wr.origin.x + 890, wr.origin.y + 515);
        CGPoint ptClearInp  = CGPointMake(wr.origin.x + 540, wr.origin.y + 390);

        if (axApp) {
            (void)e2eFindAXCenter(axApp, @"btn_like",        &ptLike,     0);
            (void)e2eFindAXCenter(axApp, @"btn_confirm",     &ptConfirm,  0);
            (void)e2eFindAXCenter(axApp, @"btn_menu",        &ptMenu,     0);
            (void)e2eFindAXCenter(axApp, @"mock_input",      &ptInput,    0);
            (void)e2eFindAXCenter(axApp, @"btn_send",        &ptSend,     0);
            (void)e2eFindAXCenter(axApp, @"btn_clear_log",   &ptClearLog, 0);
            (void)e2eFindAXCenter(axApp, @"btn_clear_input", &ptClearInp, 0);
            CFRelease(axApp);
        }

        // Click target pad sits right between buttons row and input row
        CGPoint ptPad1 = CGPointMake(ptLike.x + 120, (ptLike.y + ptInput.y) * 0.5 - 12);
        CGPoint ptPad2 = CGPointMake(ptPad1.x + 110, ptPad1.y + 14);
        // Log scroll area sits in bottom quarter of window
        CGPoint ptLog  = CGPointMake(wr.origin.x + wr.size.width * 0.45, wr.origin.y + wr.size.height - 95);

        printf("E2E_START senderPid=%d targetPid=%d win=(%.0f,%.0f %.0fx%.0f)\n",
               (int)getpid(), (int)targetPid, wr.origin.x, wr.origin.y, wr.size.width, wr.size.height);
        printf("  pts: like=(%.0f,%.0f) confirm=(%.0f,%.0f) menu=(%.0f,%.0f) pad=(%.0f,%.0f) input=(%.0f,%.0f) send=(%.0f,%.0f) clearLog=(%.0f,%.0f) log=(%.0f,%.0f)\n",
               ptLike.x, ptLike.y, ptConfirm.x, ptConfirm.y, ptMenu.x, ptMenu.y,
               ptPad1.x, ptPad1.y, ptInput.x, ptInput.y, ptSend.x, ptSend.y,
               ptClearLog.x, ptClearLog.y, ptLog.x, ptLog.y);
        fflush(stdout);

        // 先清空模拟输入框 + 清空日志（UI 按钮 + 日志文件），确保本次用例日志 100% 干净
        e2eMouseClick(ptClearInp, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcHID, SDE2ETagNone, targetPid, NO);
        e2eMouseClick(ptClearLog, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcHID, SDE2ETagNone, targetPid, NO);
        usleep(350000);
        // 截断日志文件中清空按钮本身的点击，确保从纯 0 开始记录全部用例
        e2eTruncateTargetLog();
        usleep(100000);

        int executed = 0;

        // [01] HID + HIDSource + no tag: Left click 按钮A
        e2eMouseClick(ptLike, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcHID, SDE2ETagNone, targetPid, NO); executed++;
        // [02] Session + PrivateSource + locked f42: Left click 按钮B
        e2eMouseClick(ptConfirm, kCGMouseButtonLeft, 1, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid, NO); executed++;
        // [03] HID + PrivateSource + SourceUserData(f42): Left click 按钮C
        e2eMouseClick(ptMenu, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSourceUD, targetPid, NO); executed++;
        // [04] PostToPid + PrivateSource + locked f42: Esc KeyUp
        {
            CGEventSourceRef s = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
            CGEventRef e = CGEventCreateKeyboardEvent(s, 53, false);
            e2eApplyTag(e, SDE2ETagSetField);
            e2ePost(e, SDE2EPostToPid, targetPid);
            if (e) CFRelease(e);
            if (s) CFRelease(s);
            usleep(45000);
            executed++;
        }
        // [05] Session + PrivateSource + locked f42: Esc KeyDown+KeyUp (exact upstream-tool Esc repro!)
        e2eKeyTap(53, 0, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid); executed++;
        // [06] AnnotatedSession + PrivateSource + locked f42: Esc KeyDown+KeyUp (4th injection path!)
        e2eKeyTap(53, 0, SDE2EPostAnnotated, SDE2ESrcPrivate, SDE2ETagSetField, targetPid); executed++;
        // [07] PostToPid + CombinedSource + SourceUserData: Esc KeyDown+KeyUp
        e2eKeyTap(53, 0, SDE2EPostToPid, SDE2ESrcCombined, SDE2ETagSourceUD, targetPid); executed++;
        // [07] HID + NULL Source + locked f42: Left click 靶区
        e2eMouseClick(ptPad1, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcNull, SDE2ETagSetField, targetPid, NO); executed++;
        // [08] HID + CombinedSource + arbitrary 64-bit f42: Left click 靶区
        e2eMouseClick(ptPad2, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcCombined, SDE2ETagArbitrary, targetPid, NO); executed++;
        // [09] Pre-spoofed f41=0 + f87=0 + locked f42: Left click 靶区
        e2eMouseClick(ptPad1, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid, YES); executed++;
        // [10] Double click (clickCount=2) @靶区
        e2eMouseClick(ptPad1, kCGMouseButtonLeft, 2, SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid, NO); executed++;
        // [11] Right click @靶区 (then Esc to dismiss any context menu)
        e2eMouseClick(ptPad2, kCGMouseButtonRight, 1, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid, NO);
        e2eKeyTap(53, 0, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        executed++;
        // [12] Middle click (OtherMouseDown/Up) via Session @靶区
        e2eMouseClick(ptPad1, kCGMouseButtonCenter, 1, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid, NO); executed++;
        // [13] Mouse drag (Down -> Dragged x4 -> Up) @靶区
        e2eMouseDrag(ptPad1, ptPad2, SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid); executed++;
        // [14] MouseMove x3 via Session + PrivateSource
        for (int i = 0; i < 3; i++) {
            CGEventSourceRef s = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
            CGPoint p = CGPointMake(ptPad1.x + i * 18, ptPad1.y + 6);
            CGEventRef mv = CGEventCreateMouseEvent(s, kCGEventMouseMoved, p, kCGMouseButtonLeft);
            e2eApplyTag(mv, SDE2ETagSetField);
            e2ePost(mv, SDE2EPostSession, targetPid);
            if (mv) CFRelease(mv);
            if (s) CFRelease(s);
            usleep(20000);
        }
        executed++;
        // [15] Line scroll vertical (-3, +3) via HID @日志窗口
        e2eScroll(ptLog, kCGScrollEventUnitLine, -3, 0, SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid);
        e2eScroll(ptLog, kCGScrollEventUnitLine,  3, 0, SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid);
        executed++;
        // [16] Smooth pixel scroll (vertical + horizontal) via Session @日志窗口
        e2eScroll(ptLog, kCGScrollEventUnitPixel, -12, 8, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        executed++;
        // [17] Zero-delta scroll tick (dy=0, dx=0) via HID + PrivateSource (must NOT leak!)
        e2eScroll(ptLog, kCGScrollEventUnitLine, 0, 0, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        executed++;

        // [18] Click 模拟输入框 + type English "Hi26"
        e2eMouseClick(ptInput, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid, NO);
        e2eKeyTap(0x04, kCGEventFlagMaskShift, SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid); // H
        e2eKeyTap(0x22, 0,                     SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid); // i
        e2eKeyTap(0x13, 0,                     SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid); // 2
        e2eKeyTap(0x16, 0,                     SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid); // 6
        executed++;

        // [19] Shift modifier + uppercase "AB" via PrivateSource
        e2eFlagsTap(56, kCGEventFlagMaskShift, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        e2eKeyTap(0x00, kCGEventFlagMaskShift, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid); // A
        e2eKeyTap(0x0B, kCGEventFlagMaskShift, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid); // B
        e2eFlagsTap(56, 0,                     SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        executed++;

        // [20] Navigation & editing keys (Left, Right, Backspace, Tab-free / Home / End) via Session
        e2eKeyTap(0x7B, 0, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid); // Left
        e2eKeyTap(0x7C, 0, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid); // Right
        e2eKeyTap(0x33, 0, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid); // Backspace (deletes 'B')
        executed++;

        // [21] Modifier sweep (FlagsChanged kc=54..62 release) via HID + PrivateSource
        uint16_t mods[] = {54, 55, 56, 58, 59, 60, 61, 62};
        for (size_t i = 0; i < sizeof(mods)/sizeof(mods[0]); i++) {
            e2eFlagsTap(mods[i], 0, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        }
        executed++;

        // [22] Shortcut Cmd+A then Right arrow (keeps text unselected) + 200Hz rapid burst (10 pairs @ 5ms)
        e2eKeyTap(0x00, kCGEventFlagMaskCommand, SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid);
        e2eKeyTap(0x7C, 0,                       SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid);
        executed++;

        // [23] 200Hz rapid burst stress (20 synthetic nav key events @ 5ms spacing)
        for (int b = 0; b < 5; b++) {
            CGEventSourceRef s = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
            uint16_t keys[2] = {0x7B, 0x7C};
            for (int k = 0; k < 2; k++) {
                CGEventRef d = CGEventCreateKeyboardEvent(s, keys[k], true);
                if (d) {
                    CGEventSetFlags(d, 0);
                    e2eApplyTag(d, SDE2ETagSetField);
                    e2ePost(d, SDE2EPostHID, targetPid);
                    CFRelease(d);
                }
                usleep(5000);
                CGEventRef u = CGEventCreateKeyboardEvent(s, keys[k], false);
                if (u) {
                    CGEventSetFlags(u, 0);
                    e2eApplyTag(u, SDE2ETagSetField);
                    e2ePost(u, SDE2EPostHID, targetPid);
                    CFRelease(u);
                }
                usleep(5000);
            }
            if (s) CFRelease(s);
        }
        usleep(40000);
        executed++;

        // [24] Chinese Unicode injection on kc=0 with unpaired KeyUp(kc=0) (exact upstream-tool Chinese pattern!)
        NSArray *zhChars = @[@"测", @"试", @"通", @"过"];
        for (NSString *ch in zhChars) {
            e2eUnicodeType(0, ch, YES, SDE2EPostHID, SDE2ESrcHID, SDE2ETagSetField, targetPid);
        }
        executed++;

        // [25] Chinese Unicode on NON-ZERO keycode (kc=49 Space + "汉") via Session + PrivateSource
        e2eUnicodeType(49, @"汉", NO, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        executed++;

        // [26] Multi-char + Emoji surrogate pair ("🚀OK") via HID + PrivateSource
        e2eUnicodeType(0, @"🚀", YES, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        e2eUnicodeType(0, @"OK", YES, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
        executed++;

        // [27] Click 发送 button via Session + PrivateSource + locked f42!
        e2eMouseClick(ptSend, kCGMouseButtonLeft, 1, SDE2EPostSession, SDE2ESrcPrivate, SDE2ETagSetField, targetPid, NO);
        executed++;

        // [28] Regression test: Cross-PID LeftDown(HID) -> LeftUp(PostToPid to another PID) must NEVER stick button!
        {
            CGEventSourceRef s = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
            CGEventRef dn = CGEventCreateMouseEvent(s, kCGEventLeftMouseDown, ptPad1, kCGMouseButtonLeft);
            e2eApplyTag(dn, SDE2ETagSetField); e2ePost(dn, SDE2EPostHID, targetPid); if (dn) CFRelease(dn);
            usleep(30000);
            CGEventRef up = CGEventCreateMouseEvent(s, kCGEventLeftMouseUp, ptPad2, kCGMouseButtonLeft);
            e2eApplyTag(up, SDE2ETagSetField);
            // Deliberately post LeftUp via PostToPid to self (different PID from frontmost test target!)
            e2ePost(up, SDE2EPostToPid, getpid());
            if (up) CFRelease(up);
            if (s) CFRelease(s);
            usleep(380000);
            BOOL stuckAfterSplit = CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft);
            printf("E2E_SAFETY splitMouseStuck=%d\n", stuckAfterSplit ? 1 : 0);
            fflush(stdout);
            if (stuckAfterSplit) {
                CGEventSourceRef sc = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
                CGEventRef uc = CGEventCreateMouseEvent(sc, kCGEventLeftMouseUp, ptPad2, kCGMouseButtonLeft);
                e2eApplyTag(uc, SDE2ETagSetField); e2ePost(uc, SDE2EPostHID, targetPid);
                if (uc) CFRelease(uc); if (sc) CFRelease(sc);
                usleep(80000);
            }
            executed++;
        }

        // [29] Regression test: Orphan LeftDown with NO LeftUp -> Watchdog must auto-release within 1.8s!
        {
            CGEventSourceRef s = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
            CGEventRef dn = CGEventCreateMouseEvent(s, kCGEventLeftMouseDown, ptPad1, kCGMouseButtonLeft);
            e2eApplyTag(dn, SDE2ETagSetField); e2ePost(dn, SDE2EPostHID, targetPid); if (dn) CFRelease(dn);
            if (s) CFRelease(s);
            // Wait 2.2s for watchdog (1.5s threshold + optional humanized move travel)
            usleep(2200000);
            BOOL stuckAfterWatchdog = CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft);
            printf("E2E_SAFETY orphanWatchdogStuck=%d\n", stuckAfterWatchdog ? 1 : 0);
            fflush(stdout);
            // Clean release for mode1 (mode1 doesn't own a virtual mouse, so mode1's orphan LeftDown needs a LeftUp)
            if (stuckAfterWatchdog) {
                CGEventSourceRef s2 = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
                CGEventRef up2 = CGEventCreateMouseEvent(s2, kCGEventLeftMouseUp, ptPad1, kCGMouseButtonLeft);
                e2eApplyTag(up2, SDE2ETagSetField); e2ePost(up2, SDE2EPostHID, targetPid);
                if (up2) CFRelease(up2); if (s2) CFRelease(s2);
                usleep(80000);
            }
            executed++;
        }

        // [31] SystemDefined (CGEventType 14 / NX_SYSDEFINED) synthetic events
        // When AnnotatedSession intentionally excludes SystemDefined (to preserve macOS volume/brightness
        // keys), HID & Session paths are normalized while Annotated/PostToPid intentionally bypass.
        {
            const int pathCount = sdMacOSExcludeSystemDefinedFromAnnotatedTap() ? 2 : 4;
            SDE2EPostPath paths[4] = {SDE2EPostHID, SDE2EPostSession, SDE2EPostAnnotated, SDE2EPostToPid};
            for (int i = 0; i < pathCount; i++) {
                CGEventSourceRef s = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
                CGEventRef ev = CGEventCreate(s);
                CGEventSetType(ev, kCGEventSystemDefined);
                e2eApplyTag(ev, SDE2ETagSetField);
                e2ePost(ev, paths[i], targetPid);
                if (ev) CFRelease(ev);
                if (s) CFRelease(s);
                usleep(45000);
            }
            CGEventSourceRef s = e2eMakeSource(SDE2ESrcPrivate, SDE2ETagSetField);
            CGEventRef ev = CGEventCreate(s);
            CGEventSetType(ev, kCGEventSystemDefined);
            e2eApplyTag(ev, SDE2ETagSetField);
            CGEventSetIntegerValueField(ev, 41, 0);
            CGEventSetIntegerValueField(ev, 87, 0);
            e2ePost(ev, SDE2EPostHID, targetPid);
            if (ev) CFRelease(ev);
            if (s) CFRelease(s);
            usleep(80000);
            executed++;
        }

        // [32] Session-layer interruption compatibility test (simulated loc=1 ListenOnly mouse monitor):
        // All tagged clicks/drags/scrolls must arrive at loc=1 carrying f42==kE2ESkyTag (0 untagged!),
        // while still arriving at the test target with f42==0 (verified by target log warn_f42==0!).
        {
            pthread_t monTh;
            atomic_store(&gE2EVHIDMouseDevID, e2eLookupVHIDPointingDevID());
            atomic_store(&gSessionMonTagged, 0);
            atomic_store(&gSessionMonUntagged, 0);
            atomic_store(&gSessionMonPhysical, 0);
            pthread_create(&monTh, NULL, sessionMonThread, NULL);
            usleep(120000);
            atomic_store(&gSessionMonActive, 1);
            e2eMouseClick(ptPad1, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid, NO);
            e2eMouseClick(ptPad2, kCGMouseButtonLeft, 1, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid, NO);
            e2eMouseDrag(ptPad1, ptPad2, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
            e2eScroll(ptLog, kCGScrollEventUnitLine, -2, 0, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
            e2eKeyTap(53, 0, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
            e2eFlagsTap(56, 0, SDE2EPostHID, SDE2ESrcPrivate, SDE2ETagSetField, targetPid);
            usleep(450000);
            atomic_store(&gSessionMonActive, 0);
            CFRunLoopRef rl = atomic_load(&gSessionMonRL);
            if (rl) CFRunLoopStop(rl);
            pthread_join(monTh, NULL);
            printf("E2E_SESSION_TUNNEL tagged=%d untagged=%d physicalIgnored=%d\n",
                   atomic_load(&gSessionMonTagged),
                   atomic_load(&gSessionMonUntagged),
                   atomic_load(&gSessionMonPhysical));
            fflush(stdout);
            executed++;
        }

        // Wait for async VHID / target log flush
        usleep(700000);
        printf("E2E_DONE executed=%d\n", executed);
        fflush(stdout);
        return 0;
    }
}

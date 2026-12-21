// sd_control_socket.m — Randomized per-launch JSON-line IPC server & screenshot helper

#import "sd_control_socket.h"
#import "sd_event_tap.h"
#import "sd_hid_relay.h"
#import "sd_mirror.h"
#import "sd_skylight.h"
#import "sd_state.h"
#import "sd_vhid_client.h"

#include <errno.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

static char gControlSockPath[104] = {0};

const char *sdControlSocketPath(void) {
    return gControlSockPath;
}

static void initControlSocketPath(void) {
    if (gControlSockPath[0] != '\0') return;

    const char *envPath = getenv("SKYPRO_CONTROL_SOCK");
    if (!envPath || envPath[0] != '/') envPath = getenv("SKYDRIVER_CONTROL_SOCK");
    if (envPath && envPath[0] == '/' && strlen(envPath) < sizeof(gControlSockPath)) {
        snprintf(gControlSockPath, sizeof(gControlSockPath), "%s", envPath);
        return;
    }

    // Generate a random UUID once on first launch and persist it (zero static paths, stable across restarts)
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *uuid = [ud stringForKey:@"SDControlSocketUUID"];
    if (!uuid || uuid.length < 16 || [uuid containsString:@"/"]) {
        uuid = [[[NSUUID UUID] UUIDString] lowercaseString];
        [ud setObject:uuid forKey:@"SDControlSocketUUID"];
        [ud synchronize];
    }
    NSString *fname = [NSString stringWithFormat:@"%@.sock", uuid];

    NSString *tmpDir = NSTemporaryDirectory();
    if (tmpDir && tmpDir.length > 0) {
        NSString *cand = [tmpDir stringByAppendingPathComponent:fname];
        const char *utf8 = cand.UTF8String;
        if (utf8 && strlen(utf8) < sizeof(gControlSockPath)) {
            snprintf(gControlSockPath, sizeof(gControlSockPath), "%s", utf8);
            return;
        }
    }

    // Fallback when $TMPDIR is unusually long (sockaddr_un.sun_path max is 104 bytes on macOS)
    snprintf(gControlSockPath, sizeof(gControlSockPath), "/tmp/.%s", fname.UTF8String);
}

void sdCleanupControlSocket(void) {
    if (gControlSockPath[0] != '\0') {
        unlink(gControlSockPath);
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud removeObjectForKey:@"SDControlSocketPath"];
    [ud synchronize];
}

int sdTakeScreenshotToPathWid(NSString *path, uint32_t wid) {
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = @"/usr/sbin/screencapture";
    if (wid > 0) {
        t.arguments = @[@"-x", @"-l", [NSString stringWithFormat:@"%u", wid], path];
    } else {
        t.arguments = @[@"-x", path];
    }
    int rc = -1;
    @try {
        [t launch];
        [t waitUntilExit];
        rc = t.terminationStatus;
    } @catch (NSException *e) {
        sdLog("screencapture exception: %s", e.reason.UTF8String);
    }
    [t release];
    return rc;
}

static int sdTakeScreenshotToPathRect(NSString *path, NSString *rectArg) {
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = @"/usr/sbin/screencapture";
    t.arguments = @[@"-x", @"-R", rectArg, path];
    int rc = -1;
    @try {
        [t launch];
        [t waitUntilExit];
        rc = t.terminationStatus;
    } @catch (NSException *e) {
        sdLog("screencapture -R exception: %s", e.reason.UTF8String);
    }
    [t release];
    return rc;
}

static BOOL sdIsValidRectArg(NSString *rect) {
    if (![rect isKindOfClass:[NSString class]] || rect.length < 7 || rect.length > 64) return NO;
    NSArray<NSString *> *parts = [rect componentsSeparatedByString:@","];
    if (parts.count != 4) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789.-"];
    for (NSString *p in parts) {
        if (p.length == 0) return NO;
        if ([p rangeOfCharacterFromSet:[allowed invertedSet]].location != NSNotFound) return NO;
    }
    return YES;
}

int sdTakeScreenshotToPath(NSString *path) {
    return sdTakeScreenshotToPathWid(path, 0);
}

static NSString *sdMakeTempShotPath(void) {
    uint8_t rnd[6];
    arc4random_buf(rnd, sizeof(rnd));
    NSString *name = [NSString stringWithFormat:@"shot-%02x%02x%02x%02x%02x%02x.png",
                      rnd[0], rnd[1], rnd[2], rnd[3], rnd[4], rnd[5]];
    return [NSTemporaryDirectory() stringByAppendingPathComponent:name];
}

static NSDictionary *sdBuildStatusDict(void) {
    SDBridgeReply vstat;
    int vOnline = 0;
    sdVHIDGetStatusSnapshot(&vstat, &vOnline);

    int protCount = sdMirrorTrackedProtectedCount();
    int tapLevel  = atomic_load(&gTapLevel);
    int mode      = atomic_load(&gInputMode);

    return @{
        @"ok": @YES,
        @"pid": @(getpid()),
        @"socket": [NSString stringWithUTF8String:gControlSockPath],
        @"prerequisitesReady": @(atomic_load(&gPrerequisitesReady)),
        @"mirror": @(atomic_load(&gMirrorEnabled)),
        @"mirrorMode": @"global",
        @"mirrorWindows": @(atomic_load(&gMirrorWindows)),
        @"protectedWindows": @(protCount),
        @"frames": @(atomic_load(&gCapturedFrames)),
        @"tapReady": @(atomic_load(&gTapReady)),
        @"tapLevel": (tapLevel == 4 ? @"vhid-rt" : (tapLevel == 3 ? @"annotated-rt" : (tapLevel == 1 ? @"session-rt" : @"none"))),
        @"mode": [NSString stringWithUTF8String:sdInputModeKey(mode)],
        @"humanizeMouse": @(atomic_load(&gHumanizeMouse)),
        @"scope": @"global",
        @"counts": @{
            @"vhidRelay": @(atomic_load(&gMode2ARelayCount)),
            @"unicodePassthrough": @(atomic_load(&gDroppedUnicode)),
            @"passthroughNorm": @(atomic_load(&gPassthroughNormCount)),
            @"exitAssertFix": @(atomic_load(&gExitFixCount)),
        },
        @"vhid": @{
            @"bridgeOnline": @(vOnline),
            @"karabinerConnected": @(vstat.connected),
            @"driverActivated": @(vstat.driver_activated),
            @"driverConnected": @(vstat.driver_connected),
            @"versionMismatch": @(vstat.version_mismatch),
            @"kbdReady": @(vstat.kbd_ready),
            @"pointingReady": @(vstat.pointing_ready),
            @"bridgePid": @(vstat.bridge_pid),
            @"reportsSent": @(vstat.reports_sent),
        },
    };
}

static NSDictionary *sdInspectWindowsDict(void) {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    NSMutableArray *arr = [NSMutableArray array];
    if (list) {
        pid_t myPid = getpid();
        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n && arr.count < 30; i++) {
            CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(list, i);
            int ownerPid = 0, widInt = 0, layer = 0, sh = -1;
            CFNumberRef r1 = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowOwnerPID);
            if (r1) CFNumberGetValue(r1, kCFNumberIntType, &ownerPid);
            if (ownerPid == myPid) continue;
            CFNumberRef r2 = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowNumber);
            if (r2) CFNumberGetValue(r2, kCFNumberIntType, &widInt);
            CFNumberRef r3 = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowLayer);
            if (r3) CFNumberGetValue(r3, kCFNumberIntType, &layer);
            if (layer < 0 || layer >= 20) continue;
            CFDictionaryRef bd = (CFDictionaryRef)CFDictionaryGetValue(d, kCGWindowBounds);
            CGRect r = CGRectZero;
            if (!bd || !CGRectMakeWithDictionaryRepresentation(bd, &r)) continue;
            if (r.size.width < 40 || r.size.height < 40) continue;
            CFNumberRef r4 = (CFNumberRef)CFDictionaryGetValue(d, kCGWindowSharingState);
            if (r4) CFNumberGetValue(r4, kCFNumberIntType, &sh);
            NSString *owner = (__bridge NSString *)CFDictionaryGetValue(d, kCGWindowOwnerName) ?: @"?";
            int32_t slsState = -99;
            int32_t slsRc = sdSLSGetWindowSharingState((uint32_t)widInt, &slsState);
            int prot = sdMirrorIsExcludedOwner(owner) ? 0 : sdMirrorIsWindowCaptureProtected((CGWindowID)widInt, sh);
            [arr addObject:@{
                @"wid": @(widInt),
                @"pid": @(ownerPid),
                @"owner": owner,
                @"layer": @(layer),
                @"cgSharing": @(sh),
                @"slsRc": @(slsRc),
                @"slsSharing": @(slsState),
                @"protected": @(prot),
            }];
        }
        CFRelease(list);
    }
    return @{@"ok": @YES, @"windows": arr};
}

static NSDictionary *sdHandleControlCommand(NSDictionary *req) {
    NSString *cmd = req[@"cmd"];
    if (![cmd isKindOfClass:[NSString class]]) return @{@"ok": @NO, @"error": @"missing cmd"};

    if ([cmd isEqualToString:@"status"]) {
        return sdBuildStatusDict();
    }
    if ([cmd isEqualToString:@"inspect_windows"]) {
        return sdInspectWindowsDict();
    }
    if ([cmd isEqualToString:@"vhid_status"]) {
        sdVHIDProbeStatus();
        return sdBuildStatusDict();
    }
    if ([cmd isEqualToString:@"mirror"]) {
        id enabledObj = req[@"enabled"];
        if (enabledObj != nil) {
            if (![enabledObj isKindOfClass:[NSNumber class]]) {
                return @{@"ok": @NO, @"error": @"invalid enabled (expected boolean)"};
            }
            int on = [(NSNumber *)enabledObj boolValue] ? 1 : 0;
            if (on && (sdForceLockIsActive() || !atomic_load(&gPrerequisitesReady))) {
                return @{@"ok": @NO, @"error": @"prerequisites not ready (Screen Recording, Accessibility, and Kernel Virtual HID required)"};
            }
            atomic_store(&gMirrorEnabled, on);
            sdSavePrefs();
            sdLog("socket: mirror=%d", on);
            if (!on) {
                dispatch_async(dispatch_get_main_queue(), ^{ sdMirrorClearAllOnMain(); });
            } else {
                sdMirrorWakeCaptureThread();
            }
        }
        return @{@"ok": @YES, @"mirror": @(atomic_load(&gMirrorEnabled)), @"mirrorWindows": @(atomic_load(&gMirrorWindows))};
    }
    if ([cmd isEqualToString:@"mode"]) {
        NSString *m = req[@"mode"];
        if (![m isKindOfClass:[NSString class]]) return @{@"ok": @NO, @"error": @"missing mode (off|vhid)"};
        if ([m isEqualToString:@"off"]) {
            sdSetInputMode(SDInputModeOff);
        } else if ([m isEqualToString:@"vhid"] || [m isEqualToString:@"on"] ||
                   [m isEqualToString:@"mode2"] || [m isEqualToString:@"mode2a"]) {
            if (sdForceLockIsActive() || !atomic_load(&gPrerequisitesReady)) {
                return @{@"ok": @NO, @"error": @"prerequisites not ready (Screen Recording, Accessibility, and Kernel Virtual HID required)"};
            }
            sdSetInputMode(SDInputModeKarabinerVHID);
        } else {
            return @{@"ok": @NO, @"error": @"invalid mode (use off|vhid)"};
        }
        return @{@"ok": @YES, @"mode": [NSString stringWithUTF8String:sdInputModeKey(atomic_load(&gInputMode))]};
    }
    if ([cmd isEqualToString:@"humanize"]) {
        id enabledObj = req[@"enabled"];
        if (enabledObj != nil) {
            if (![enabledObj isKindOfClass:[NSNumber class]]) {
                return @{@"ok": @NO, @"error": @"invalid enabled (expected boolean)"};
            }
            int on = [(NSNumber *)enabledObj boolValue] ? 1 : 0;
            if (on && (sdForceLockIsActive() || !atomic_load(&gPrerequisitesReady))) {
                return @{@"ok": @NO, @"error": @"prerequisites not ready (Screen Recording, Accessibility, and Kernel Virtual HID required)"};
            }
            if (on) {
                sdRelaySeedRealCursorFromOS();
            }
            int prev = atomic_exchange(&gHumanizeMouse, on);
            if (prev != on && !on && atomic_load(&gInputMode) == SDInputModeOff) {
                sdRelayEnqueueResetAll();
            }
            sdSyncTapEnableForMode(atomic_load(&gInputMode));
            sdSavePrefs();
            sdLog("socket: humanizeMouse=%d", on);
        }
        return @{@"ok": @YES, @"humanizeMouse": @(atomic_load(&gHumanizeMouse))};
    }
    if ([cmd isEqualToString:@"screenshot"]) {
        id pathObj = req[@"path"];
        if (pathObj != nil && ![pathObj isKindOfClass:[NSString class]]) {
            return @{@"ok": @NO, @"error": @"invalid path (expected string)"};
        }
        id rectObj = req[@"rect"];
        if (rectObj != nil && ![rectObj isKindOfClass:[NSString class]]) {
            return @{@"ok": @NO, @"error": @"invalid rect (expected string)"};
        }
        id widObj = req[@"wid"];
        if (widObj != nil && ![widObj isKindOfClass:[NSNumber class]]) {
            return @{@"ok": @NO, @"error": @"invalid wid (expected number)"};
        }

        NSString *path = (NSString *)pathObj;
        if (path.length == 0) {
            path = sdMakeTempShotPath();
        }
        NSString *std = [path stringByStandardizingPath];
        if ([path containsString:@".."] || [std hasSuffix:@"/"]) {
            return @{@"ok": @NO, @"error": @"path must be a file under /tmp/ or user temp dir"};
        }
        // Resolve symlinks on parent directory via realpath() and ensure strict trailing '/' boundary.
        NSString *parentDir = [std stringByDeletingLastPathComponent];
        NSString *fileName  = [std lastPathComponent];
        if (fileName.length == 0 || [fileName isEqualToString:@"."] || [fileName isEqualToString:@".."]) {
            return @{@"ok": @NO, @"error": @"invalid screenshot filename"};
        }
        char realParent[PATH_MAX];
        char realTmpDir[PATH_MAX];
        if (!realpath(parentDir.fileSystemRepresentation, realParent)) {
            return @{@"ok": @NO, @"error": @"screenshot parent directory does not exist"};
        }
        NSString *realParentStr = [NSString stringWithUTF8String:realParent];
        if (![realParentStr hasSuffix:@"/"]) {
            realParentStr = [realParentStr stringByAppendingString:@"/"];
        }
        BOOL allowedDir = [realParentStr hasPrefix:@"/private/tmp/"];
        NSString *userTmp = NSTemporaryDirectory();
        if (!allowedDir && userTmp.length > 0 && realpath(userTmp.fileSystemRepresentation, realTmpDir)) {
            NSString *realUserTmp = [NSString stringWithUTF8String:realTmpDir];
            if (![realUserTmp hasSuffix:@"/"]) {
                realUserTmp = [realUserTmp stringByAppendingString:@"/"];
            }
            allowedDir = [realParentStr hasPrefix:realUserTmp];
        }
        if (!allowedDir) {
            return @{@"ok": @NO, @"error": @"path must resolve under /tmp/ or user temp dir"};
        }
        NSString *safeTarget = [realParentStr stringByAppendingString:fileName];
        struct stat stTarget;
        if (lstat(safeTarget.fileSystemRepresentation, &stTarget) == 0 && S_ISLNK(stTarget.st_mode)) {
            return @{@"ok": @NO, @"error": @"refusing to overwrite symlink"};
        }
        NSString *rectArg = (NSString *)rectObj;
        int rc = -1;
        if (rectArg.length > 0) {
            if (!sdIsValidRectArg(rectArg)) {
                return @{@"ok": @NO, @"error": @"invalid rect format (expected x,y,w,h)"};
            }
            rc = sdTakeScreenshotToPathRect(safeTarget, rectArg);
        } else {
            uint32_t wid = widObj ? (uint32_t)[(NSNumber *)widObj unsignedIntValue] : 0;
            rc = sdTakeScreenshotToPathWid(safeTarget, wid);
        }
        if (rc != 0) return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"screencapture rc=%d", rc]};
        return @{@"ok": @YES, @"path": safeTarget, @"mirror": @(atomic_load(&gMirrorEnabled)), @"mirrorWindows": @(atomic_load(&gMirrorWindows))};
    }
    if ([cmd isEqualToString:@"synth_click"]) {
        NSNumber *nx = req[@"x"];
        NSNumber *ny = req[@"y"];
        if (![nx isKindOfClass:[NSNumber class]] || ![ny isKindOfClass:[NSNumber class]]) {
            return @{@"ok": @NO, @"error": @"missing numeric x/y"};
        }
        double x = [nx doubleValue];
        double y = [ny doubleValue];
        if (!isfinite(x) || !isfinite(y) || fabs(x) > 100000.0 || fabs(y) > 100000.0) {
            return @{@"ok": @NO, @"error": @"invalid or out-of-range x/y"};
        }
        CGPoint pt = CGPointMake(x, y);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, pt, kCGMouseButtonLeft);
            if (down) {
                CGEventPost(kCGHIDEventTap, down);
                CFRelease(down);
            }
            usleep(40000);
            CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, pt, kCGMouseButtonLeft);
            if (up) {
                CGEventPost(kCGHIDEventTap, up);
                CFRelease(up);
            }
        });
        int curMode = atomic_load(&gInputMode);
        return @{
            @"ok": @YES,
            @"pid": @(getpid()),
            @"mode": [NSString stringWithUTF8String:sdInputModeKey(curMode)],
            @"prerequisitesReady": @(atomic_load(&gPrerequisitesReady)),
        };
    }

    return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"unknown cmd: %@", cmd]};
}

static int sockWriteAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, p + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

static ssize_t sockReadLine(int fd, char *buf, size_t cap) {
    size_t total = 0;
    while (total + 1 < cap) {
        ssize_t n = read(fd, buf + total, cap - 1 - total);
        if (n < 0) {
            if (errno == EINTR) continue;
            return total > 0 ? (ssize_t)total : -1;
        }
        if (n == 0) break;
        total += (size_t)n;
        if (memchr(buf, '\n', total) != NULL) break;
    }
    buf[total] = '\0';
    return (ssize_t)total;
}

static void *controlSocketThread(void *arg) {
    (void)arg;
    unlink(gControlSockPath);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        sdLog("control socket create failed: %s", strerror(errno));
        return NULL;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, gControlSockPath, strlen(gControlSockPath) + 1);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        sdLog("control socket bind failed (%s): %s", gControlSockPath, strerror(errno));
        close(fd);
        return NULL;
    }
    chmod(gControlSockPath, 0600);
    if (listen(fd, 8) < 0) {
        sdLog("control socket listen failed: %s", strerror(errno));
        close(fd);
        unlink(gControlSockPath);
        return NULL;
    }

    @autoreleasepool {
        NSString *sockStr = [[NSString alloc] initWithUTF8String:gControlSockPath];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setObject:sockStr forKey:@"SDControlSocketPath"];
            [ud synchronize];
            [sockStr release];
        });
    }
    sdLog("control socket ready (randomized): %s", gControlSockPath);

    while (1) {
        int c = accept(fd, NULL, NULL);
        if (c < 0) {
            if (errno == EINTR) continue;
            usleep(100000);
            continue;
        }
        // Only accept same-user (or root) peers; 0600 socket is a second layer of defense.
        uid_t peerUid = (uid_t)-1;
        gid_t peerGid = (gid_t)-1;
        if (getpeereid(c, &peerUid, &peerGid) != 0) {
            sdLog("control socket: getpeereid failed, rejecting connection: %s", strerror(errno));
            close(c);
            continue;
        }
        uid_t selfUid = geteuid();
        if (peerUid != selfUid && peerUid != 0) {
            sdLog("control socket: rejected peer uid=%u gid=%u (allowed uid=%u or 0)",
                  (unsigned)peerUid, (unsigned)peerGid, (unsigned)selfUid);
            close(c);
            continue;
        }
        struct timeval tv = { 3, 0 };
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

        char buf[16384];
        ssize_t n = sockReadLine(c, buf, sizeof(buf));
        if (n > 0) {
            @autoreleasepool {
                NSDictionary *reply = nil;
                NSData *d = [NSData dataWithBytes:buf length:strnlen(buf, (size_t)n)];
                NSError *err = nil;
                id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:&err];
                if (![obj isKindOfClass:[NSDictionary class]]) {
                    reply = @{@"ok": @NO, @"error": @"invalid json"};
                } else {
                    reply = sdHandleControlCommand((NSDictionary *)obj);
                }
                NSData *out = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
                if (out) {
                    (void)sockWriteAll(c, out.bytes, out.length);
                    (void)sockWriteAll(c, "\n", 1);
                }
            }
        }
        close(c);
    }
    return NULL;
}

void sdStartControlSocketThread(void) {
    initControlSocketPath();
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    (void)pthread_create(&th, &attr, controlSocketThread, NULL);
    pthread_attr_destroy(&attr);
}

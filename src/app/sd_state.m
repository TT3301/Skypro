// sd_state.m — Global atomic state, UUID-randomized private logging, preferences, and RT scheduling

#import "sd_state.h"

#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach/thread_policy.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static pthread_mutex_t gLogLock   = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gPrefsLock = PTHREAD_MUTEX_INITIALIZER;
static char            gLogPathBuf[512];

_Atomic int   gPrerequisitesReady = 0;
_Atomic int   gMirrorEnabled      = 1;
_Atomic int   gInputMode          = SDInputModeKarabinerVHID;
_Atomic int   gHumanizeMouse      = 0; // Experimental: off by default ("宁可不开，绝不错杀")
_Atomic pid_t gFrontmostPid       = 0;
_Atomic int   gSLSOk              = 0;
_Atomic int   gTapReady           = 0;
_Atomic int   gTapLevel           = 0;
_Atomic int   gAXTrusted          = 0;
_Atomic int   gMirrorWindows      = 0;
_Atomic int   gForceLockState     = SD_FORCE_LOCK_NONE;

_Atomic unsigned long long gCapturedFrames       = 0;
_Atomic unsigned long long gCaptureFails         = 0;
_Atomic unsigned long long gCaptureCalls         = 0;
_Atomic unsigned long long gMode2ARelayCount     = 0;
_Atomic unsigned long long gDroppedUnicode       = 0;
_Atomic unsigned long long gPassthroughNormCount = 0;
_Atomic unsigned long long gExitFixCount         = 0;

_Atomic int64_t gLearnedMouseDevID    = 0x100000D3DLL;
_Atomic int64_t gLearnedKeyboardDevID = 0x100000D32LL;
_Atomic int     gLearnedMouseOk       = 0;
_Atomic int     gLearnedKeyboardOk    = 0;
_Atomic int     gLearnedBothOk        = 0;

_Atomic int      gMouseDownInProtectedChrome = 0;
_Atomic int      gActiveChromeDrag           = 0;
_Atomic uint64_t gLastChromeDragUsec         = 0;
_Atomic uint64_t gLastInputActivityUsec      = 0;

dispatch_queue_t gAsyncActionQueue = nil;

const char *sdInputModeKey(int mode) {
    switch (mode) {
        case SDInputModeOff:           return "off";
        case SDInputModeKarabinerVHID: return "vhid";
        default:                       return "vhid";
    }
}

const char *sdInputModeLabel(int mode) {
    switch (mode) {
        case SDInputModeOff:           return "关闭";
        case SDInputModeKarabinerVHID: return "内核虚拟 HID";
        default:                       return "未知";
    }
}

uint64_t sdNowUsec(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000ULL;
}

const char *sdLogFilePath(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            NSString *dirUUID  = [ud stringForKey:@"SDLogDirUUID"];
            NSString *fileUUID = [ud stringForKey:@"SDLogFileUUID"];
            if (!dirUUID || dirUUID.length < 16 || [dirUUID containsString:@"/"]) {
                dirUUID = [[[NSUUID UUID] UUIDString] lowercaseString];
                [ud setObject:dirUUID forKey:@"SDLogDirUUID"];
            }
            if (!fileUUID || fileUUID.length < 16 || [fileUUID containsString:@"/"]) {
                fileUUID = [[[NSUUID UUID] UUIDString] lowercaseString];
                [ud setObject:fileUUID forKey:@"SDLogFileUUID"];
            }
            [ud synchronize];

            const char *home = getenv("HOME");
            if (home && home[0]) {
                char dir[512];
                snprintf(dir, sizeof(dir), "%s/Library/Logs", home);
                (void)mkdir(dir, 0700);
                snprintf(dir, sizeof(dir), "%s/Library/Logs/%s", home, dirUUID.UTF8String);
                (void)mkdir(dir, 0700);
                snprintf(gLogPathBuf, sizeof(gLogPathBuf), "%s/%s.log", dir, fileUUID.UTF8String);
            } else {
                NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                 [NSString stringWithFormat:@"%@.log", fileUUID]];
                snprintf(gLogPathBuf, sizeof(gLogPathBuf), "%s", tmp.UTF8String);
            }
        }
    });
    return gLogPathBuf;
}

void sdLog(const char *fmt, ...) {
    char buf[2048];
    struct timeval tv;
    gettimeofday(&tv, NULL);
    int prefixLen = snprintf(buf, sizeof(buf) - 2, "[%ld.%03d pid=%d] ",
                             (long)tv.tv_sec, (int)(tv.tv_usec / 1000), (int)getpid());
    if (prefixLen < 0) return;

    size_t pos = (size_t)prefixLen;
    if (pos >= sizeof(buf) - 2) {
        pos = sizeof(buf) - 2;
    } else {
        va_list ap;
        va_start(ap, fmt);
        int msgLen = vsnprintf(buf + pos, sizeof(buf) - 1 - pos, fmt, ap);
        va_end(ap);
        if (msgLen < 0) return;
        if ((size_t)msgLen >= sizeof(buf) - 1 - pos) {
            pos = sizeof(buf) - 2;
        } else {
            pos += (size_t)msgLen;
        }
    }
    buf[pos++] = '\n';

    const char *path = sdLogFilePath();
    pthread_mutex_lock(&gLogLock);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600);
    if (fd < 0 && errno == ENOENT) {
        // Re-create parent log directory if removed externally while app is running
        char dirBuf[512];
        snprintf(dirBuf, sizeof(dirBuf), "%s", path);
        char *slash = strrchr(dirBuf, '/');
        if (slash && slash > dirBuf) {
            *slash = '\0';
            (void)mkdir(dirBuf, 0700);
        }
        fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600);
    }
    if (fd >= 0) {
        (void)write(fd, buf, pos);
        close(fd);
    }
    pthread_mutex_unlock(&gLogLock);
}

void sdElevateRealtimeThread(double periodMs, double compMs, double constraintMs) {
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    mach_timebase_info_data_t tb;
    if (mach_timebase_info(&tb) != KERN_SUCCESS || tb.numer == 0) return;
    double ticksPerMs = (1e6 * (double)tb.denom) / (double)tb.numer;
    thread_time_constraint_policy_data_t pol;
    pol.period      = (uint32_t)(periodMs * ticksPerMs);
    pol.computation = (uint32_t)(compMs * ticksPerMs);
    pol.constraint  = (uint32_t)(constraintMs * ticksPerMs);
    pol.preemptible = TRUE;
    thread_t selfThread = mach_thread_self();
    (void)thread_policy_set(selfThread,
                            THREAD_TIME_CONSTRAINT_POLICY,
                            (thread_policy_t)&pol,
                            THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    (void)mach_port_deallocate(mach_task_self(), selfThread);
}

void sdLoadPrefs(void) {
    pthread_mutex_lock(&gPrefsLock);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"SDMirrorEnabled"] != nil) {
        atomic_store(&gMirrorEnabled, [ud boolForKey:@"SDMirrorEnabled"] ? 1 : 0);
    }
    if ([ud objectForKey:@"SDInputMode"] != nil) {
        int m = (int)[ud integerForKey:@"SDInputMode"];
        atomic_store(&gInputMode, (m == SDInputModeOff) ? SDInputModeOff : SDInputModeKarabinerVHID);
    }
    if ([ud objectForKey:@"SDHumanizeMouse"] != nil) {
        atomic_store(&gHumanizeMouse, [ud boolForKey:@"SDHumanizeMouse"] ? 1 : 0);
    }
    pthread_mutex_unlock(&gPrefsLock);
}

void sdSavePrefs(void) {
    pthread_mutex_lock(&gPrefsLock);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:(atomic_load(&gMirrorEnabled) != 0) forKey:@"SDMirrorEnabled"];
    [ud setInteger:atomic_load(&gInputMode) forKey:@"SDInputMode"];
    [ud setBool:(atomic_load(&gHumanizeMouse) != 0) forKey:@"SDHumanizeMouse"];
    [ud synchronize];
    pthread_mutex_unlock(&gPrefsLock);
}

void sdForceLockEngage(void) {
    int prev = atomic_exchange_explicit(&gForceLockState,
                                        SD_FORCE_LOCK_ARMED,
                                        memory_order_acq_rel);
    if (prev != SD_FORCE_LOCK_ARMED) {
        sdLog("force-lock engaged (%d -> %d): prerequisite gate locked until driver reinstall",
              prev, SD_FORCE_LOCK_ARMED);
    }
}

void sdForceLockRelease(void) {
    int prev = atomic_exchange_explicit(&gForceLockState,
                                        SD_FORCE_LOCK_NONE,
                                        memory_order_acq_rel);
    sdLog("force-lock: explicit release (%d -> %d) after uninstall canceled/failed",
          prev, SD_FORCE_LOCK_NONE);
}

int sdForceLockObserveVHIDReadyEx(int vhidReady, int fresh) {
    int ready = vhidReady ? 1 : 0;
    int isFresh = fresh ? 1 : 0;

    for (;;) {
        int st = atomic_load_explicit(&gForceLockState, memory_order_acquire);
        if (st == SD_FORCE_LOCK_NONE) return 0;

        int desired = st;
        if (st == SD_FORCE_LOCK_ARMED) {
            if (!ready) {
                desired = SD_FORCE_LOCK_OFFLINE;
            }
        } else if (st == SD_FORCE_LOCK_OFFLINE) {
            if (isFresh && ready) {
                desired = SD_FORCE_LOCK_NONE;
            }
        }

        if (desired == st) return 1;

        int expected = st;
        if (atomic_compare_exchange_weak_explicit(&gForceLockState, &expected, desired,
                                                  memory_order_acq_rel, memory_order_acquire)) {
            if (desired == SD_FORCE_LOCK_OFFLINE) {
                sdLog("force-lock: VHID unavailable observed, waiting for reinstall (%d -> %d)",
                      st, desired);
            } else {
                sdLog("force-lock: fresh VHID ready probe after offline observed, unlocking (%d -> %d)",
                      st, desired);
            }
            return desired == SD_FORCE_LOCK_NONE ? 0 : 1;
        }
    }
}

int sdForceLockObserveVHIDReady(int vhidReady) {
    return sdForceLockObserveVHIDReadyEx(vhidReady, 0);
}

int sdForceLockIsActive(void) {
    return atomic_load_explicit(&gForceLockState, memory_order_acquire) != SD_FORCE_LOCK_NONE ? 1 : 0;
}

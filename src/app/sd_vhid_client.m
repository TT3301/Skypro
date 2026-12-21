// sd_vhid_client.m — Dual-channel Unix socket client with dynamic randomized endpoint discovery

#import "sd_vhid_client.h"
#import "sd_event_tap.h"
#import "sd_state.h"

#import <IOKit/IOKitLib.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

static pthread_mutex_t gVHIDStatusLock = PTHREAD_MUTEX_INITIALIZER;
static int             gVHIDRelayFd    = -1; // Owned exclusively by hidRelayThread
static int             gVHIDStatusFd   = -1; // Protected by gVHIDStatusLock
static SDBridgeReply   gVHIDLastStatus;

_Atomic int     gVHIDBridgeOnline = 0;
_Atomic int     gVHIDMouseReady   = 0;
_Atomic int     gVHIDKbdReady     = 0;
_Atomic int64_t gVHIDMouseDevID   = 0;
_Atomic int64_t gVHIDKbdDevID     = 0;

static int vhidWriteAll(int fd, const void *buf, size_t len) {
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

static int vhidReadExact(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, p + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        got += (size_t)n;
    }
    return 0;
}

// Resolve SkyProHIDBridge's active UUID-randomized socket path via env override or install manifest
static int resolveBridgeSocketPath(char *out, size_t cap, int *outIsEnvOverride) {
    if (outIsEnvOverride) *outIsEnvOverride = 0;
    const char *envPath = getenv("SKYPRO_VHID_SOCK");
    if (!envPath || envPath[0] != '/') envPath = getenv("SKYDRIVER_VHID_SOCK");
    if (envPath && envPath[0] == '/' && strlen(envPath) < cap) {
        snprintf(out, cap, "%s", envPath);
        if (outIsEnvOverride) *outIsEnvOverride = 1;
        return 0;
    }

    // Read UUID endpoint file path directly from /Library/Preferences/com.skypro.app.plist
    // (direct file read avoids cfprefsd caching stale paths across install/uninstall cycles)
    char epFile[512] = {0};
    @autoreleasepool {
        NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfFile:@"/Library/Preferences/com.skypro.app.plist"];
        id epVal = manifest[@"SDInstallEndpointFile"];
        if ([epVal isKindOfClass:[NSString class]]) {
            NSString *s = (NSString *)epVal;
            if (s.length > 1 && [s hasPrefix:@"/"]) {
                snprintf(epFile, sizeof(epFile), "%s", s.UTF8String);
            }
        }
    }
    if (epFile[0] == '\0') return -1;

    int fd = open(epFile, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return -1;
    ssize_t n = read(fd, out, cap - 1);
    close(fd);
    if (n <= 0) return -1;
    out[n] = '\0';
    while (n > 0 && (out[n - 1] == '\n' || out[n - 1] == '\r' || out[n - 1] == ' ')) {
        out[--n] = '\0';
    }
    if (n <= 1 || out[0] != '/') return -1;
    return 0;
}

static int vhidConnectSocket(int timeoutUs) {
    struct sockaddr_un addr;
    char sockPath[sizeof(addr.sun_path)];
    int isEnvOverride = 0;
    if (resolveBridgeSocketPath(sockPath, sizeof(sockPath), &isEnvOverride) != 0) {
        return -1;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct timeval tv = { 0, timeoutUs };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    int bufSz = 65536;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSz, sizeof(bufSz));

    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, sockPath, strlen(sockPath) + 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }

    // Authenticate the bridge server peer UID: production LaunchDaemon MUST be root (uid 0).
    // Allow same-UID only when an explicit SKYPRO_VHID_SOCK test override is in use.
    uid_t peerUid = (uid_t)-1;
    gid_t peerGid = (gid_t)-1;
    if (getpeereid(fd, &peerUid, &peerGid) != 0 ||
        (peerUid != 0 && !(isEnvOverride && peerUid == geteuid()))) {
        sdLog("vhid client: rejected unexpected bridge server peer uid=%u (envOverride=%d)",
              (unsigned)peerUid, isEnvOverride);
        close(fd);
        return -1;
    }
    return fd;
}

static void vhidMarkOffline(void) {
    pthread_mutex_lock(&gVHIDStatusLock);
    memset(&gVHIDLastStatus, 0, sizeof(gVHIDLastStatus));
    atomic_store(&gVHIDBridgeOnline, 0);
    atomic_store(&gVHIDMouseReady,   0);
    atomic_store(&gVHIDKbdReady,     0);
    pthread_mutex_unlock(&gVHIDStatusLock);
}

int sdVHIDIsReady(void) {
    pthread_mutex_lock(&gVHIDStatusLock);
    int ready = (atomic_load(&gVHIDBridgeOnline) &&
                 gVHIDLastStatus.connected &&
                 !gVHIDLastStatus.version_mismatch &&
                 gVHIDLastStatus.kbd_ready &&
                 gVHIDLastStatus.pointing_ready) ? 1 : 0;
    pthread_mutex_unlock(&gVHIDStatusLock);
    return ready;
}

int sdVHIDRelayRequest(const SDBridgeRequest *req) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (gVHIDRelayFd < 0) {
            gVHIDRelayFd = vhidConnectSocket(120000);
            if (gVHIDRelayFd < 0) {
                vhidMarkOffline();
                return -1;
            }
        }
        SDBridgeReply rep;
        if (vhidWriteAll(gVHIDRelayFd, req, sizeof(*req)) == 0 &&
            vhidReadExact(gVHIDRelayFd, &rep, sizeof(rep)) == 0 &&
            rep.magic == SD_BRIDGE_MAGIC) {
            atomic_store(&gVHIDBridgeOnline, 1);
            atomic_store(&gVHIDMouseReady,   (rep.connected && !rep.version_mismatch && rep.pointing_ready) ? 1 : 0);
            atomic_store(&gVHIDKbdReady,     (rep.connected && !rep.version_mismatch && rep.kbd_ready) ? 1 : 0);
            return rep.ok ? 0 : -2;
        }
        close(gVHIDRelayFd);
        gVHIDRelayFd = -1;
    }
    vhidMarkOffline();
    return -1;
}

static int sdVHIDStatusRequest(const SDBridgeRequest *req, SDBridgeReply *outReply) {
    pthread_mutex_lock(&gVHIDStatusLock);
    int rc = -1;
    for (int attempt = 0; attempt < 2; attempt++) {
        if (gVHIDStatusFd < 0) {
            gVHIDStatusFd = vhidConnectSocket(250000);
            if (gVHIDStatusFd < 0) {
                memset(&gVHIDLastStatus, 0, sizeof(gVHIDLastStatus));
                atomic_store(&gVHIDBridgeOnline, 0);
                atomic_store(&gVHIDMouseReady,   0);
                atomic_store(&gVHIDKbdReady,     0);
                break;
            }
        }
        SDBridgeReply rep;
        if (vhidWriteAll(gVHIDStatusFd, req, sizeof(*req)) == 0 &&
            vhidReadExact(gVHIDStatusFd, &rep, sizeof(rep)) == 0 &&
            rep.magic == SD_BRIDGE_MAGIC) {
            gVHIDLastStatus = rep;
            atomic_store(&gVHIDBridgeOnline, 1);
            atomic_store(&gVHIDMouseReady,   (rep.connected && !rep.version_mismatch && rep.pointing_ready) ? 1 : 0);
            atomic_store(&gVHIDKbdReady,     (rep.connected && !rep.version_mismatch && rep.kbd_ready) ? 1 : 0);
            if (outReply) *outReply = rep;
            rc = rep.ok ? 0 : -2;
            break;
        }
        close(gVHIDStatusFd);
        gVHIDStatusFd = -1;
        memset(&gVHIDLastStatus, 0, sizeof(gVHIDLastStatus));
        atomic_store(&gVHIDBridgeOnline, 0);
        atomic_store(&gVHIDMouseReady,   0);
        atomic_store(&gVHIDKbdReady,     0);
    }
    pthread_mutex_unlock(&gVHIDStatusLock);
    return rc;
}

void sdVHIDProbeStatus(void) {
    SDBridgeRequest req;
    memset(&req, 0, sizeof(req));
    req.magic = SD_BRIDGE_MAGIC;
    req.op    = SD_BRIDGE_OP_STATUS;
    (void)sdVHIDStatusRequest(&req, NULL);
}

void sdVHIDSendReset(void) {
    if (!atomic_load(&gVHIDBridgeOnline)) return;
    SDBridgeRequest req;
    memset(&req, 0, sizeof(req));
    req.magic = SD_BRIDGE_MAGIC;
    req.op    = SD_BRIDGE_OP_RESET;
    (void)sdVHIDStatusRequest(&req, NULL);
}

void sdVHIDGetStatusSnapshot(SDBridgeReply *outReply, int *outOnline) {
    pthread_mutex_lock(&gVHIDStatusLock);
    if (outReply)  *outReply  = gVHIDLastStatus;
    if (outOnline) *outOnline = atomic_load(&gVHIDBridgeOnline);
    pthread_mutex_unlock(&gVHIDStatusLock);
}

void sdVHIDRefreshRegistryIDs(void) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOHIDEventService");
    if (!matching) return;
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) return;

    io_object_t svc = IO_OBJECT_NULL;
    int64_t foundMouse = 0, foundKbd = 0;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFTypeRef sn = IORegistryEntryCreateCFProperty(svc, CFSTR("SerialNumber"), kCFAllocatorDefault, 0);
        if (sn && CFGetTypeID(sn) == CFStringGetTypeID()) {
            NSString *s = (__bridge NSString *)sn;
            uint64_t entryId = 0;
            if (IORegistryEntryGetRegistryEntryID(svc, &entryId) == KERN_SUCCESS && entryId != 0) {
                if ([s containsString:@"VirtualHIDPointing"]) {
                    foundMouse = (int64_t)entryId;
                } else if ([s containsString:@"VirtualHIDKeyboard"]) {
                    foundKbd = (int64_t)entryId;
                }
            }
        }
        if (sn) CFRelease(sn);
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);

    if (foundMouse != 0 && atomic_load(&gVHIDMouseDevID) != foundMouse) {
        atomic_store(&gVHIDMouseDevID, foundMouse);
        sdLog("IOKit exact VHID mouse devID=0x%llx", (unsigned long long)foundMouse);
    }
    if (foundKbd != 0 && atomic_load(&gVHIDKbdDevID) != foundKbd) {
        atomic_store(&gVHIDKbdDevID, foundKbd);
        sdLog("IOKit exact VHID kbd devID=0x%llx", (unsigned long long)foundKbd);
    }
}

static void *vhidStatusThread(void *arg) {
    (void)arg;
    (void)pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
    int wasReady = 0;
    int healthyTicks = 0;
    while (1) {
        @autoreleasepool {
            sdVHIDProbeStatus();
            int nowReady = sdVHIDIsReady();
            // Feed fresh live probe into the force-lock state machine so DriverKit approval
            // in System Settings unlocks SD_FORCE_LOCK_OFFLINE automatically without relaunching.
            if (sdForceLockIsActive()) {
                (void)sdForceLockObserveVHIDReadyEx(nowReady, 1);
            }
            // Refresh IOKit device IDs on startup/reconnect, when missing, or periodically
            // every ~30s while healthy (6 x 5s) so sleep/wake re-enumeration never leaves
            // gVHIDMouseDevID / gVHIDKbdDevID stale for Session f42 tunneling.
            BOOL periodicRefresh = nowReady && (++healthyTicks >= 6);
            if (nowReady && (!wasReady || periodicRefresh ||
                             atomic_load_explicit(&gVHIDMouseDevID, memory_order_relaxed) == 0 ||
                             atomic_load_explicit(&gVHIDKbdDevID, memory_order_relaxed) == 0)) {
                sdVHIDRefreshRegistryIDs();
                healthyTicks = 0;
            }
            if (!nowReady) {
                healthyTicks = 0;
                atomic_store_explicit(&gVHIDMouseDevID, 0, memory_order_relaxed);
                atomic_store_explicit(&gVHIDKbdDevID,   0, memory_order_relaxed);
            }
            wasReady = nowReady;
            sdEventTapHealthCheck();
        }
        // Adaptive health cadence: 5.0s when healthy & connected, 1.0s while connecting/waiting
        usleep(wasReady ? 5000000 : 1000000);
    }
    return NULL;
}

void sdVHIDStartStatusThread(void) {
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    (void)pthread_create(&th, &attr, vhidStatusThread, NULL);
    pthread_attr_destroy(&attr);
}

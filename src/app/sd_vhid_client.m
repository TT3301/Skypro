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

// Keep status/reset requests serialized, but never hold the UI snapshot lock
// across a socket connect, send or read. Writers take status then snapshot.
static pthread_mutex_t gVHIDStatusLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gVHIDSnapshotLock = PTHREAD_MUTEX_INITIALIZER;
static int             gVHIDRelayFd    = -1; // Owned exclusively by hidRelayThread
static int             gVHIDStatusFd   = -1; // Protected by gVHIDStatusLock
static SDBridgeReply   gVHIDLastStatus;

_Atomic int     gVHIDBridgeOnline = 0;
_Atomic int     gVHIDMouseReady   = 0;
_Atomic int     gVHIDKbdReady     = 0;
_Atomic int64_t gVHIDMouseDevID   = 0;
_Atomic int64_t gVHIDKbdDevID     = 0;

#define SD_MAX_VHID_DEV_IDS 8
static _Atomic int64_t gVHIDMouseDevIDs[SD_MAX_VHID_DEV_IDS];
static _Atomic int     gVHIDMouseDevIDCount = 0;
static _Atomic int64_t gVHIDKbdDevIDs[SD_MAX_VHID_DEV_IDS];
static _Atomic int     gVHIDKbdDevIDCount   = 0;

static void vhidStoreDevIDSet(_Atomic int64_t *primary,
                              _Atomic int64_t slots[SD_MAX_VHID_DEV_IDS],
                              _Atomic int *countOut,
                              const int64_t *ids,
                              int count) {
    if (count > SD_MAX_VHID_DEV_IDS) count = SD_MAX_VHID_DEV_IDS;
    for (int i = 0; i < count; i++) {
        atomic_store_explicit(&slots[i], ids[i], memory_order_relaxed);
    }
    for (int i = count; i < SD_MAX_VHID_DEV_IDS; i++) {
        atomic_store_explicit(&slots[i], 0, memory_order_relaxed);
    }
    atomic_store_explicit(countOut, count, memory_order_release);
    atomic_store_explicit(primary, (count > 0) ? ids[0] : 0, memory_order_release);
}

int sdVHIDHasMouseDevID(void) {
    return atomic_load_explicit(&gVHIDMouseDevID, memory_order_relaxed) != 0 ? 1 : 0;
}

int sdVHIDHasKbdDevID(void) {
    return atomic_load_explicit(&gVHIDKbdDevID, memory_order_relaxed) != 0 ? 1 : 0;
}

int sdVHIDMatchesMouseDevID(int64_t f87) {
    if (f87 == 0) return 0;
    int64_t primary = atomic_load_explicit(&gVHIDMouseDevID, memory_order_relaxed);
    if (primary == 0) return 0;
    if (f87 == primary) return 1;
    int count = atomic_load_explicit(&gVHIDMouseDevIDCount, memory_order_acquire);
    if (__builtin_expect(count <= 1, 1)) return 0;
    if (count > SD_MAX_VHID_DEV_IDS) count = SD_MAX_VHID_DEV_IDS;
    for (int i = 1; i < count; i++) {
        if (atomic_load_explicit(&gVHIDMouseDevIDs[i], memory_order_relaxed) == f87) return 1;
    }
    return 0;
}

int sdVHIDMatchesKbdDevID(int64_t f87) {
    if (f87 == 0) return 0;
    int64_t primary = atomic_load_explicit(&gVHIDKbdDevID, memory_order_relaxed);
    if (primary == 0) return 0;
    if (f87 == primary) return 1;
    int count = atomic_load_explicit(&gVHIDKbdDevIDCount, memory_order_acquire);
    if (__builtin_expect(count <= 1, 1)) return 0;
    if (count > SD_MAX_VHID_DEV_IDS) count = SD_MAX_VHID_DEV_IDS;
    for (int i = 1; i < count; i++) {
        if (atomic_load_explicit(&gVHIDKbdDevIDs[i], memory_order_relaxed) == f87) return 1;
    }
    return 0;
}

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

static void vhidPublishOfflineLocked(void) {
    pthread_mutex_lock(&gVHIDSnapshotLock);
    memset(&gVHIDLastStatus, 0, sizeof(gVHIDLastStatus));
    atomic_store(&gVHIDBridgeOnline, 0);
    atomic_store(&gVHIDMouseReady,   0);
    atomic_store(&gVHIDKbdReady,     0);
    pthread_mutex_unlock(&gVHIDSnapshotLock);
}

static void vhidMarkOffline(void) {
    pthread_mutex_lock(&gVHIDStatusLock);
    vhidPublishOfflineLocked();
    pthread_mutex_unlock(&gVHIDStatusLock);
}

int sdVHIDIsReady(void) {
    pthread_mutex_lock(&gVHIDSnapshotLock);
    int ready = (atomic_load(&gVHIDBridgeOnline) &&
                 gVHIDLastStatus.connected &&
                 !gVHIDLastStatus.version_mismatch &&
                 gVHIDLastStatus.kbd_ready &&
                 gVHIDLastStatus.pointing_ready) ? 1 : 0;
    pthread_mutex_unlock(&gVHIDSnapshotLock);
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
                vhidPublishOfflineLocked();
                break;
            }
        }
        SDBridgeReply rep;
        if (vhidWriteAll(gVHIDStatusFd, req, sizeof(*req)) == 0 &&
            vhidReadExact(gVHIDStatusFd, &rep, sizeof(rep)) == 0 &&
            rep.magic == SD_BRIDGE_MAGIC) {
            pthread_mutex_lock(&gVHIDSnapshotLock);
            gVHIDLastStatus = rep;
            atomic_store(&gVHIDBridgeOnline, 1);
            atomic_store(&gVHIDMouseReady,   (rep.connected && !rep.version_mismatch && rep.pointing_ready) ? 1 : 0);
            atomic_store(&gVHIDKbdReady,     (rep.connected && !rep.version_mismatch && rep.kbd_ready) ? 1 : 0);
            pthread_mutex_unlock(&gVHIDSnapshotLock);
            if (outReply) *outReply = rep;
            rc = rep.ok ? 0 : -2;
            break;
        }
        close(gVHIDStatusFd);
        gVHIDStatusFd = -1;
        vhidPublishOfflineLocked();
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
    pthread_mutex_lock(&gVHIDSnapshotLock);
    if (outReply)  *outReply  = gVHIDLastStatus;
    if (outOnline) *outOnline = atomic_load(&gVHIDBridgeOnline);
    pthread_mutex_unlock(&gVHIDSnapshotLock);
}

void sdVHIDRefreshRegistryIDs(void) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOHIDEventService");
    if (!matching) return;
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) return;

    io_object_t svc = IO_OBJECT_NULL;
    int64_t foundMouse[SD_MAX_VHID_DEV_IDS];
    int64_t foundKbd[SD_MAX_VHID_DEV_IDS];
    int foundMouseCount = 0;
    int foundKbdCount   = 0;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFTypeRef sn = IORegistryEntryCreateCFProperty(svc, CFSTR("SerialNumber"), kCFAllocatorDefault, 0);
        if (sn && CFGetTypeID(sn) == CFStringGetTypeID()) {
            NSString *s = (__bridge NSString *)sn;
            uint64_t entryId = 0;
            if (IORegistryEntryGetRegistryEntryID(svc, &entryId) == KERN_SUCCESS && entryId != 0) {
                int64_t idVal = (int64_t)entryId;
                if ([s containsString:@"VirtualHIDPointing"]) {
                    int dup = 0;
                    for (int i = 0; i < foundMouseCount; i++) {
                        if (foundMouse[i] == idVal) { dup = 1; break; }
                    }
                    if (!dup && foundMouseCount < SD_MAX_VHID_DEV_IDS) {
                        foundMouse[foundMouseCount++] = idVal;
                    }
                } else if ([s containsString:@"VirtualHIDKeyboard"]) {
                    int dup = 0;
                    for (int i = 0; i < foundKbdCount; i++) {
                        if (foundKbd[i] == idVal) { dup = 1; break; }
                    }
                    if (!dup && foundKbdCount < SD_MAX_VHID_DEV_IDS) {
                        foundKbd[foundKbdCount++] = idVal;
                    }
                }
            }
        }
        if (sn) CFRelease(sn);
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);

    if (foundMouseCount > 0) {
        int prevCount = atomic_load_explicit(&gVHIDMouseDevIDCount, memory_order_relaxed);
        int64_t prevPrimary = atomic_load_explicit(&gVHIDMouseDevID, memory_order_relaxed);
        vhidStoreDevIDSet(&gVHIDMouseDevID, gVHIDMouseDevIDs, &gVHIDMouseDevIDCount, foundMouse, foundMouseCount);
        if (prevPrimary != foundMouse[0] || prevCount != foundMouseCount) {
            sdLog("IOKit exact VHID mouse devID=0x%llx (count=%d)",
                  (unsigned long long)foundMouse[0], foundMouseCount);
        }
    }
    if (foundKbdCount > 0) {
        int prevCount = atomic_load_explicit(&gVHIDKbdDevIDCount, memory_order_relaxed);
        int64_t prevPrimary = atomic_load_explicit(&gVHIDKbdDevID, memory_order_relaxed);
        vhidStoreDevIDSet(&gVHIDKbdDevID, gVHIDKbdDevIDs, &gVHIDKbdDevIDCount, foundKbd, foundKbdCount);
        if (prevPrimary != foundKbd[0] || prevCount != foundKbdCount) {
            sdLog("IOKit exact VHID kbd devID=0x%llx (count=%d)",
                  (unsigned long long)foundKbd[0], foundKbdCount);
        }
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
                vhidStoreDevIDSet(&gVHIDMouseDevID, gVHIDMouseDevIDs, &gVHIDMouseDevIDCount, NULL, 0);
                vhidStoreDevIDSet(&gVHIDKbdDevID,   gVHIDKbdDevIDs,   &gVHIDKbdDevIDCount,   NULL, 0);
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

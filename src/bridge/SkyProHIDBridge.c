// SkyProHIDBridge.c — Root helper daemon bridging SkyPro.app <-> Karabiner-DriverKit-VirtualHIDDevice v9.0.0
//
// Why this bridge exists:
//   Karabiner-VirtualHIDDevice-Daemon creates its Unix socket inside a root-only directory (0700):
//     /Library/Application Support/org.pqrs/tmp/rootonly/karabiner_virtual_hid_device_service.sock
//   SkyPro.app runs as the logged-in user (needed for Screen Recording, Accessibility, GUI, WindowServer).
//   SkyProHIDBridge runs as root (LaunchDaemon), keeps a persistent session + heartbeat with Karabiner,
//   and exposes a low-latency local binary socket at a randomized per-launch path recorded in
//   /Library/Application Support/SkyPro/.vhid_endpoint for SkyPro.app.
//
// Security:
//   The bridge socket and endpoint file are owner-only (0600), owned by the allowed console/GUI user
//   (--allow-uid, or the non-root euid, or the /dev/console owner when running as root).
//   Every accepted connection is verified with getpeereid(); peers with any other uid (including root
//   unless allowed uid is 0) are logged and closed without processing any request.

#include "sd_vhid_proto.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static const char *gKarabinerSockPath = SD_KARABINER_DEFAULT_SOCK;
static const char *gBridgeSockArg     = NULL;
static const char *gEndpointFilePath  = NULL;
static const char *gLogPathArg        = NULL;
static char        gBridgeSockBuf[104];
static char        gLogPathBuf[512];
static const char *gBridgeSockPath    = gBridgeSockBuf;
static const char *gLogPath           = gLogPathBuf;

// Only this uid may connect to the bridge socket and read the endpoint file.
static uid_t gAllowedUid          = 0;
static int   gAllowedUidExplicit  = 0;
static gid_t gAllowedGid          = (gid_t)-1; // (gid_t)-1 = keep existing gid (getpwuid miss / non-root)

static volatile sig_atomic_t gRunning = 1;

static pthread_mutex_t gKLock = PTHREAD_MUTEX_INITIALIZER;
static int      gKFd              = -1;
static uint64_t gNextReqId        = 1;
static uint8_t  gConnected        = 0;
static uint8_t  gDriverActivated  = 0;
static uint8_t  gDriverConnected  = 0;
static uint8_t  gVersionMismatch  = 0;
static uint8_t  gKbdReady         = 0;
static uint8_t  gPointingReady    = 0;
static uint64_t gReportsSent      = 0;
static uint64_t gReportsFailed    = 0;

static void blog(const char *fmt, ...) {
    char buf[1024];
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
    buf[pos] = '\0';

    int fd = open(gLogPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600);
    if (fd >= 0) {
        (void)write(fd, buf, pos);
        close(fd);
    }
}

static uint64_t monotonicMs(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000ULL);
}

static void encodeBE32(uint8_t out[4], uint32_t v) {
    out[0] = (uint8_t)((v >> 24) & 0xFF);
    out[1] = (uint8_t)((v >> 16) & 0xFF);
    out[2] = (uint8_t)((v >> 8)  & 0xFF);
    out[3] = (uint8_t)(v & 0xFF);
}

static uint32_t decodeBE32(const uint8_t in[4]) {
    return ((uint32_t)in[0] << 24) |
           ((uint32_t)in[1] << 16) |
           ((uint32_t)in[2] << 8)  |
           (uint32_t)in[3];
}

static void encodeBE64(uint8_t out[8], uint64_t v) {
    out[0] = (uint8_t)((v >> 56) & 0xFF);
    out[1] = (uint8_t)((v >> 48) & 0xFF);
    out[2] = (uint8_t)((v >> 40) & 0xFF);
    out[3] = (uint8_t)((v >> 32) & 0xFF);
    out[4] = (uint8_t)((v >> 24) & 0xFF);
    out[5] = (uint8_t)((v >> 16) & 0xFF);
    out[6] = (uint8_t)((v >> 8)  & 0xFF);
    out[7] = (uint8_t)(v & 0xFF);
}

static uint64_t decodeBE64(const uint8_t in[8]) {
    return ((uint64_t)in[0] << 56) |
           ((uint64_t)in[1] << 48) |
           ((uint64_t)in[2] << 40) |
           ((uint64_t)in[3] << 32) |
           ((uint64_t)in[4] << 24) |
           ((uint64_t)in[5] << 16) |
           ((uint64_t)in[6] << 8)  |
           (uint64_t)in[7];
}

static int writeAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, p + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct pollfd pfd = { fd, POLLOUT, 0 };
                int pr = poll(&pfd, 1, 50);
                if (pr > 0 && (pfd.revents & POLLOUT)) continue;
            }
            return -1;
        }
        if (n == 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

static int readExact(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, p + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return 0; // EOF
        got += (size_t)n;
    }
    return 1;
}

// Signal karabinerClientThread to tear down & reconnect after a write error
// without closing gKFd out from under its active poll() call.
// Must be called with gKLock held.
static void kInvalidateStreamLocked(void) {
    if (gKFd >= 0) {
        (void)shutdown(gKFd, SHUT_RDWR);
    }
    gConnected     = 0;
    gKbdReady      = 0;
    gPointingReady = 0;
}

// Must be called with gKLock held
static int kSendSimpleFrameLocked(uint8_t msgType) {
    if (gKFd < 0) return -1;
    uint8_t frame[5];
    encodeBE32(frame, 1u);
    frame[4] = msgType;
    return writeAll(gKFd, frame, sizeof(frame));
}

// Must be called with gKLock held
static int kSendResponseLocked(uint64_t reqId, const uint8_t *data, size_t len) {
    if (gKFd < 0 || len > 1024) return -1;
    uint8_t frame[4 + 1 + 8 + 1024];
    uint32_t bodySize = (uint32_t)(1u + 8u + len);
    encodeBE32(frame, bodySize);
    frame[4] = SD_UDS_MSG_RESPONSE;
    encodeBE64(frame + 5, reqId);
    if (len > 0 && data) memcpy(frame + 13, data, len);
    return writeAll(gKFd, frame, 4u + bodySize);
}

// Must be called with gKLock held
static int kSendKarabinerReqLocked(uint8_t karabinerReqType, const void *payload, size_t payloadLen) {
    if (gKFd < 0 || payloadLen > 512) return -1;
    uint64_t reqId = gNextReqId++;
    uint8_t frame[4 + 1 + 8 + 2 + 1 + 512];
    uint32_t bodySize = (uint32_t)(1u + 8u + 2u + 1u + payloadLen);
    encodeBE32(frame, bodySize);
    frame[4] = SD_UDS_MSG_REQUEST;
    encodeBE64(frame + 5, reqId);
    uint16_t protoVer = SD_KARABINER_CLIENT_PROTOCOL_VERSION;
    memcpy(frame + 13, &protoVer, sizeof(protoVer)); // little-endian uint16_t = 7
    frame[15] = karabinerReqType;
    if (payloadLen > 0 && payload) {
        memcpy(frame + 16, payload, payloadLen);
    }
    return writeAll(gKFd, frame, 4u + bodySize);
}

static void kApplyStatusPairsLocked(const uint8_t *buf, size_t len) {
    if (!buf || len == 0 || (len % 2) != 0) return;
    for (size_t i = 0; i + 1 < len; i += 2) {
        uint8_t rtype = buf[i];
        uint8_t rval  = buf[i + 1] ? 1 : 0;
        switch (rtype) {
            case SD_KARABINER_RESP_DRIVER_ACTIVATED:
                if (gDriverActivated != rval) {
                    gDriverActivated = rval;
                    blog("karabiner: driver_activated=%u", rval);
                }
                break;
            case SD_KARABINER_RESP_DRIVER_CONNECTED:
                if (gDriverConnected != rval) {
                    gDriverConnected = rval;
                    blog("karabiner: driver_connected=%u", rval);
                }
                break;
            case SD_KARABINER_RESP_DRIVER_VERSION_MISMATCHED:
                if (gVersionMismatch != rval) {
                    gVersionMismatch = rval;
                    blog("karabiner: driver_version_mismatched=%u", rval);
                }
                break;
            case SD_KARABINER_RESP_VIRTUAL_HID_KBD_READY:
                if (gKbdReady != rval) {
                    gKbdReady = rval;
                    blog("karabiner: virtual_hid_keyboard_ready=%u", rval);
                }
                break;
            case SD_KARABINER_RESP_VIRTUAL_HID_POINTING_READY:
                if (gPointingReady != rval) {
                    gPointingReady = rval;
                    blog("karabiner: virtual_hid_pointing_ready=%u", rval);
                }
                break;
            default:
                break;
        }
    }
}

static void kResetStateLocked(void) {
    if (gKFd >= 0) {
        close(gKFd);
        gKFd = -1;
    }
    gConnected       = 0;
    gDriverActivated = 0;
    gDriverConnected = 0;
    gVersionMismatch = 0;
    gKbdReady        = 0;
    gPointingReady   = 0;
}

static int kConnectToKarabiner(void) {
    struct sockaddr_un addr;
    if (strlen(gKarabinerSockPath) >= sizeof(addr.sun_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct timeval tv;
    tv.tv_sec = 5;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, gKarabinerSockPath, strlen(gKarabinerSockPath) + 1);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

static void *karabinerClientThread(void *arg) {
    (void)arg;
    uint64_t lastConnectErrLogMs = 0;

    while (gRunning) {
        int fd = kConnectToKarabiner();
        if (fd < 0) {
            uint64_t now = monotonicMs();
            if (now - lastConnectErrLogMs >= 10000) {
                lastConnectErrLogMs = now;
                blog("waiting for Karabiner daemon (%s): %s", gKarabinerSockPath, strerror(errno));
            }
            for (int i = 0; i < 10 && gRunning; i++) usleep(100000);
            continue;
        }

        blog("connected to Karabiner daemon: %s", gKarabinerSockPath);

        pthread_mutex_lock(&gKLock);
        gKFd = fd;
        gConnected = 1;

        SDKarabinerKbdParams kparams;
        kparams.vendor_id    = 0x16c0ULL;
        kparams.product_id   = 0x27dbULL;
        kparams.country_code = 33ULL; // US

        int initOk = 1;
        if (kSendKarabinerReqLocked(SD_KARABINER_REQ_KBD_INITIALIZE, &kparams, sizeof(kparams)) != 0) {
            initOk = 0;
        }
        if (initOk && kSendKarabinerReqLocked(SD_KARABINER_REQ_POINTING_INITIALIZE, NULL, 0) != 0) {
            initOk = 0;
        }
        if (!initOk) {
            blog("failed to send initialize requests to Karabiner daemon");
            kResetStateLocked();
            pthread_mutex_unlock(&gKLock);
            usleep(500000);
            continue;
        }
        pthread_mutex_unlock(&gKLock);

        uint64_t lastHeartbeatMs = monotonicMs();

        while (gRunning) {
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            pfd.revents = 0;

            int pr = poll(&pfd, 1, 5000);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }

            uint64_t now = monotonicMs();
            if (now - lastHeartbeatMs >= 5000) {
                lastHeartbeatMs = now;
                pthread_mutex_lock(&gKLock);
                int hbrc = gConnected ? kSendSimpleFrameLocked(SD_UDS_MSG_HEARTBEAT) : -1;
                pthread_mutex_unlock(&gKLock);
                if (hbrc != 0) {
                    blog("karabiner heartbeat send failed");
                    break;
                }
            }

            if (pr == 0) continue;
            if (pfd.revents & POLLNVAL) {
                blog("karabiner socket invalid fd");
                break;
            }
            if (!(pfd.revents & POLLIN)) {
                if (pfd.revents & (POLLERR | POLLHUP)) {
                    blog("karabiner socket closed (revents=0x%x)", pfd.revents);
                    break;
                }
                continue;
            }

            uint8_t hdr[4];
            int rr = readExact(fd, hdr, sizeof(hdr));
            if (rr <= 0) {
                blog("karabiner socket EOF/read error (%d)", rr);
                break;
            }
            uint32_t bodySize = decodeBE32(hdr);
            if (bodySize == 0 || bodySize > 4096) {
                blog("karabiner invalid frame body_size=%u", bodySize);
                break;
            }

            uint8_t body[4096];
            rr = readExact(fd, body, bodySize);
            if (rr <= 0) {
                blog("karabiner frame body read failed");
                break;
            }

            uint8_t msgType = body[0];
            pthread_mutex_lock(&gKLock);
            int writeErr = 0;
            switch (msgType) {
                case SD_UDS_MSG_HEARTBEAT:
                case SD_UDS_MSG_HEALTH_CHECK_RESPONSE:
                    break;
                case SD_UDS_MSG_HEALTH_CHECK:
                    if (kSendSimpleFrameLocked(SD_UDS_MSG_HEALTH_CHECK_RESPONSE) != 0) {
                        writeErr = 1;
                    }
                    break;
                case SD_UDS_MSG_USER_DATA:
                    kApplyStatusPairsLocked(body + 1, bodySize - 1);
                    break;
                case SD_UDS_MSG_REQUEST:
                    if (bodySize >= 9) {
                        uint64_t rid = decodeBE64(body + 1);
                        kApplyStatusPairsLocked(body + 9, bodySize - 9);
                        if (kSendResponseLocked(rid, NULL, 0) != 0) {
                            writeErr = 1;
                        }
                    }
                    break;
                case SD_UDS_MSG_RESPONSE:
                    if (bodySize >= 9) {
                        kApplyStatusPairsLocked(body + 9, bodySize - 9);
                    }
                    break;
                default:
                    break;
            }
            pthread_mutex_unlock(&gKLock);
            if (writeErr) {
                blog("karabiner reply write failed; reconnecting");
                break;
            }
        }

        pthread_mutex_lock(&gKLock);
        kResetStateLocked();
        pthread_mutex_unlock(&gKLock);
        blog("disconnected from Karabiner daemon; retrying in 1s");
        for (int i = 0; i < 10 && gRunning; i++) usleep(100000);
    }

    return NULL;
}

static void fillReplyLocked(SDBridgeReply *rep, uint8_t ok) {
    memset(rep, 0, sizeof(*rep));
    rep->magic            = SD_BRIDGE_MAGIC;
    rep->ok               = ok;
    rep->connected        = gConnected;
    rep->driver_activated = gDriverActivated;
    rep->driver_connected = gDriverConnected;
    rep->version_mismatch = gVersionMismatch;
    rep->kbd_ready        = gKbdReady;
    rep->pointing_ready   = gPointingReady;
    rep->bridge_pid       = (int32_t)getpid();
    rep->reports_sent     = gReportsSent;
    rep->reports_failed   = gReportsFailed;
}

static void handleBridgeRequest(const SDBridgeRequest *req, SDBridgeReply *rep) {
    pthread_mutex_lock(&gKLock);
    if (req->magic != SD_BRIDGE_MAGIC) {
        fillReplyLocked(rep, 0);
        pthread_mutex_unlock(&gKLock);
        return;
    }

    uint8_t ok = 0;
    switch (req->op) {
        case SD_BRIDGE_OP_STATUS:
            ok = 1;
            break;
        case SD_BRIDGE_OP_POINTING:
            if (gKFd >= 0 && gConnected && gPointingReady) {
                if (kSendKarabinerReqLocked(SD_KARABINER_REQ_POST_POINTING_REPORT,
                                            &req->payload.pointing,
                                            sizeof(SDKarabinerPointingInput)) == 0) {
                    gReportsSent++;
                    ok = 1;
                } else {
                    gReportsFailed++;
                    kInvalidateStreamLocked();
                }
            } else {
                gReportsFailed++;
            }
            break;
        case SD_BRIDGE_OP_KEYBOARD:
            if (gKFd >= 0 && gConnected && gKbdReady) {
                SDKarabinerKeyboardInput kbd = req->payload.keyboard;
                kbd.report_id = 1;
                kbd.reserved  = 0;
                if (kSendKarabinerReqLocked(SD_KARABINER_REQ_POST_KEYBOARD_REPORT,
                                            &kbd,
                                            sizeof(SDKarabinerKeyboardInput)) == 0) {
                    gReportsSent++;
                    ok = 1;
                } else {
                    gReportsFailed++;
                    kInvalidateStreamLocked();
                }
            } else {
                gReportsFailed++;
            }
            break;
        case SD_BRIDGE_OP_RESET:
            if (gKFd >= 0 && gConnected) {
                int r1 = kSendKarabinerReqLocked(SD_KARABINER_REQ_KBD_RESET, NULL, 0);
                int r2 = (r1 == 0) ? kSendKarabinerReqLocked(SD_KARABINER_REQ_POINTING_RESET, NULL, 0) : -1;
                if (r1 == 0 && r2 == 0) {
                    ok = 1;
                } else {
                    kInvalidateStreamLocked();
                }
            }
            break;
        default:
            ok = 0;
            break;
    }

    fillReplyLocked(rep, ok);
    pthread_mutex_unlock(&gKLock);
}

static void handleSignal(int sig) {
    (void)sig;
    gRunning = 0;
}

static void ensureParentDir(const char *filePath, mode_t mode) {
    char tmp[512];
    int n = snprintf(tmp, sizeof(tmp), "%s", filePath);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return;
    char *dir = dirname(tmp);
    if (!dir || dir[0] == '\0' || strcmp(dir, "/") == 0 || strcmp(dir, ".") == 0) return;
    (void)mkdir(dir, mode);
}

static void generateUUIDv4(char out[37]) {
    uint8_t b[16];
    arc4random_buf(b, sizeof(b));
    b[6] = (uint8_t)((b[6] & 0x0Fu) | 0x40u);
    b[8] = (uint8_t)((b[8] & 0x3Fu) | 0x80u);
    snprintf(out, 37,
             "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
             b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
             b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
}

static void initLogPath(void) {
    if (gLogPathArg && gLogPathArg[0]) {
        snprintf(gLogPathBuf, sizeof(gLogPathBuf), "%s", gLogPathArg);
        ensureParentDir(gLogPathBuf, 0700);
        return;
    }
    char dirUuid[37], fileUuid[37];
    generateUUIDv4(dirUuid);
    generateUUIDv4(fileUuid);
    if (geteuid() == 0) {
        char logDir[512];
        snprintf(logDir, sizeof(logDir), "/Library/Logs/%s", dirUuid);
        (void)mkdir(logDir, 0700);
        snprintf(gLogPathBuf, sizeof(gLogPathBuf), "%s/%s.log", logDir, fileUuid);
        return;
    }
    const char *home = getenv("HOME");
    if (home && home[0]) {
        char logDir[512];
        snprintf(logDir, sizeof(logDir), "%s/Library/Logs/%s", home, dirUuid);
        (void)mkdir(logDir, 0700);
        snprintf(gLogPathBuf, sizeof(gLogPathBuf), "%s/%s.log", logDir, fileUuid);
    } else {
        snprintf(gLogPathBuf, sizeof(gLogPathBuf), "/tmp/.%s.log", fileUuid);
    }
}

static void generateRandomBridgeSockPath(char *out, size_t cap) {
    char uuid[37];
    generateUUIDv4(uuid);
    snprintf(out, cap, "/tmp/.%s.sock", uuid);
}

// Strict endpoint content validation. The endpoint file is owned/writable by the
// allowed non-root uid, so its content is untrusted. Accept only the exact
// bridge-generated hidden socket format "/tmp/.<uuidv4>.sock" (47 chars):
// lowercase hex UUIDv4 with version nibble 4, variant nibble 8/9/a/b, and
// hyphens at the 8-4-4-4-12 positions. No other slashes, "..", whitespace, or
// characters can pass, so a tampered endpoint file cannot name an arbitrary
// system path for unlink().
static int isValidEndpointSocketPath(const char *s) {
    if (!s || strlen(s) != 47) return 0;
    if (memcmp(s, "/tmp/.", 6) != 0) return 0;
    if (memcmp(s + 42, ".sock", 5) != 0) return 0;
    for (int i = 0; i < 36; i++) {
        char c = s[6 + i];
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (c != '-') return 0;
        } else if (i == 14) {
            if (c != '4') return 0;
        } else if (i == 19) {
            if (c != '8' && c != '9' && c != 'a' && c != 'b') return 0;
        } else if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) {
            return 0;
        }
    }
    return 1;
}

static void cleanupStaleEndpointSocket(const char *endpointFile) {
    if (!endpointFile || !endpointFile[0]) return;
    int fd = open(endpointFile, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return;
    struct stat fst;
    if (fstat(fd, &fst) != 0 || !S_ISREG(fst.st_mode)) {
        close(fd);
        return;
    }
    char raw[256];
    size_t total = 0;
    int tooLong = 0;
    for (;;) {
        ssize_t n = read(fd, raw + total, sizeof(raw) - 1 - total);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return;
        }
        if (n == 0) break;
        total += (size_t)n;
        if (total == sizeof(raw) - 1) {
            tooLong = 1;
            break;
        }
    }
    close(fd);
    if (total == 0 || tooLong) return;
    raw[total] = '\0';

    // Strip ASCII whitespace on both ends, then require the exact strict format.
    size_t start = 0;
    while (start < total && isspace((unsigned char)raw[start])) start++;
    size_t end = total;
    while (end > start && isspace((unsigned char)raw[end - 1])) end--;
    size_t len = end - start;
    if (len != 47) return;
    char oldPath[48];
    memcpy(oldPath, raw + start, len);
    oldPath[len] = '\0';
    if (!isValidEndpointSocketPath(oldPath)) return;

    // Only unlink an existing Unix socket owned by root or gAllowedUid; never follow symlinks.
    struct stat st;
    if (lstat(oldPath, &st) != 0) return;
    if (!S_ISSOCK(st.st_mode)) return;
    if (geteuid() == 0 && st.st_uid != 0 && st.st_uid != gAllowedUid) return;
    (void)unlink(oldPath);
}

static uid_t resolveDefaultAllowedUid(void) {
    if (geteuid() != 0) {
        return geteuid();
    }
    struct stat st;
    if (stat("/dev/console", &st) == 0) {
        return st.st_uid;
    }
    return 0;
}

static void initAllowedIdentity(void) {
    if (!gAllowedUidExplicit) {
        gAllowedUid = resolveDefaultAllowedUid();
    }
    gAllowedGid = (gid_t)-1;
    if (geteuid() == 0 && gAllowedUid != 0) {
        struct passwd *pw = getpwuid(gAllowedUid);
        if (pw != NULL) {
            gAllowedGid = pw->pw_gid;
        }
    }
}

// Apply 0600 mode BEFORE transferring ownership to non-root gAllowedUid, using symlink-safe
// lchmod/lchown so root never modifies mode on a path after handing ownership to a non-root user.
static int applySocketOwnerAndMode(const char *path) {
    if (lchmod(path, 0600) != 0) {
        int err = errno;
        blog("bridge lchmod(%s, 0600) failed: %s", path, strerror(err));
        errno = err;
        return -1;
    }
    if (geteuid() == 0 && gAllowedUid != 0) {
        if (lchown(path, gAllowedUid, gAllowedGid) != 0) {
            int err = errno;
            blog("bridge lchown(%s -> uid %u) failed: %s",
                 path, (unsigned)gAllowedUid, strerror(err));
            errno = err;
            return -1;
        }
    }
    return 0;
}

static int publishEndpointFile(const char *endpointFile, const char *sockPath) {
    if (!endpointFile || !endpointFile[0]) return 0;
    ensureParentDir(endpointFile, 0755);
    uint8_t rnd[6];
    arc4random_buf(rnd, sizeof(rnd));
    char tmpPath[560];
    int tlen = snprintf(tmpPath, sizeof(tmpPath), "%s.tmp.%d.%02x%02x%02x%02x%02x%02x",
                        endpointFile, (int)getpid(),
                        rnd[0], rnd[1], rnd[2], rnd[3], rnd[4], rnd[5]);
    if (tlen < 0 || (size_t)tlen >= sizeof(tmpPath)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    // Create the temporary endpoint file owner-only, write content before transferring ownership.
    int fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;
    if (fchmod(fd, 0600) != 0) {
        int err = errno;
        close(fd);
        unlink(tmpPath);
        errno = err;
        return -1;
    }
    char line[128];
    int len = snprintf(line, sizeof(line), "%s\n", sockPath);
    int wrc = (len > 0 && (size_t)len < sizeof(line) && writeAll(fd, line, (size_t)len) == 0) ? 0 : -1;
    if (wrc == 0 && geteuid() == 0 && gAllowedUid != 0) {
        if (fchown(fd, gAllowedUid, gAllowedGid) != 0) {
            int err = errno;
            close(fd);
            unlink(tmpPath);
            errno = err;
            return -1;
        }
    }
    if (close(fd) != 0) wrc = -1;
    if (wrc != 0) {
        unlink(tmpPath);
        return -1;
    }
    if (rename(tmpPath, endpointFile) != 0) {
        int err = errno;
        unlink(tmpPath);
        errno = err;
        return -1;
    }
    return 0;
}

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--karabiner-sock") == 0 && i + 1 < argc) {
            gKarabinerSockPath = argv[++i];
        } else if (strcmp(argv[i], "--bridge-sock") == 0 && i + 1 < argc) {
            gBridgeSockArg = argv[++i];
        } else if (strcmp(argv[i], "--endpoint-file") == 0 && i + 1 < argc) {
            gEndpointFilePath = argv[++i];
        } else if (strcmp(argv[i], "--log") == 0 && i + 1 < argc) {
            gLogPathArg = argv[++i];
        } else if (strcmp(argv[i], "--allow-uid") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "--allow-uid requires a numeric uid\n");
                return 1;
            }
            const char *val = argv[++i];
            if (val[0] == '\0' || strspn(val, "0123456789") != strlen(val)) {
                fprintf(stderr, "Invalid --allow-uid value: %s\n", val);
                return 1;
            }
            errno = 0;
            char *end = NULL;
            unsigned long long v = strtoull(val, &end, 10);
            if (errno != 0 || end == val || *end != '\0' || v >= 0xFFFFFFFFULL) {
                fprintf(stderr, "Invalid --allow-uid value: %s\n", val);
                return 1;
            }
            gAllowedUid = (uid_t)v;
            gAllowedUidExplicit = 1;
        } else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            fprintf(stderr, "Usage: %s [--karabiner-sock PATH] [--bridge-sock PATH] [--endpoint-file PATH] [--log PATH] [--allow-uid UID]\n", argv[0]);
            return 0;
        }
    }

    initAllowedIdentity();
    initLogPath();

    struct sockaddr_un addr;
    if (gBridgeSockArg && gBridgeSockArg[0]) {
        if (strlen(gBridgeSockArg) >= sizeof(addr.sun_path)) {
            fprintf(stderr, "Bridge socket path too long: %s\n", gBridgeSockArg);
            return 1;
        }
        snprintf(gBridgeSockBuf, sizeof(gBridgeSockBuf), "%s", gBridgeSockArg);
    } else {
        cleanupStaleEndpointSocket(gEndpointFilePath);
        generateRandomBridgeSockPath(gBridgeSockBuf, sizeof(gBridgeSockBuf));
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGINT, handleSignal);
    signal(SIGTERM, handleSignal);

    blog("SkyproHIDBridge starting (euid=%d allowed_uid=%u karabiner=%s bridge=%s endpoint=%s)",
         (int)geteuid(), (unsigned)gAllowedUid, gKarabinerSockPath, gBridgeSockPath,
         gEndpointFilePath ? gEndpointFilePath : "(none)");

    unlink(gBridgeSockPath);
    int listenFd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listenFd < 0) {
        blog("bridge socket() failed: %s", strerror(errno));
        return 1;
    }
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, gBridgeSockPath, strlen(gBridgeSockPath) + 1);
    // Create the socket node without any group/other permission window, then apply explicit owner/mode.
    mode_t oldUmask = umask(0077);
    int bindRc = bind(listenFd, (struct sockaddr *)&addr, sizeof(addr));
    int bindErr = errno;
    umask(oldUmask);
    if (bindRc < 0) {
        blog("bridge bind(%s) failed: %s", gBridgeSockPath, strerror(bindErr));
        close(listenFd);
        return 1;
    }
    if (listen(listenFd, 16) < 0) {
        blog("bridge listen() failed: %s", strerror(errno));
        close(listenFd);
        unlink(gBridgeSockPath);
        return 1;
    }
    if (applySocketOwnerAndMode(gBridgeSockPath) != 0) {
        blog("bridge failed to secure socket %s", gBridgeSockPath);
        close(listenFd);
        unlink(gBridgeSockPath);
        return 1;
    }
    if (publishEndpointFile(gEndpointFilePath, gBridgeSockPath) != 0) {
        blog("warning: failed to write endpoint file %s: %s", gEndpointFilePath, strerror(errno));
    }
    blog("bridge listening on %s (mode 0600, allowed uid=%u)", gBridgeSockPath, (unsigned)gAllowedUid);

    pthread_t kth;
    if (pthread_create(&kth, NULL, karabinerClientThread, NULL) != 0) {
        blog("failed to start karabinerClientThread");
        close(listenFd);
        unlink(gBridgeSockPath);
        return 1;
    }

    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    enum { MAX_CLIENTS = 16 };
    typedef struct {
        int      fd;
        uint8_t  rxBuf[sizeof(SDBridgeRequest)];
        size_t   rxLen;
        uint64_t partialSinceMs;
    } ClientSlot;
    ClientSlot clients[MAX_CLIENTS];
    for (int i = 0; i < MAX_CLIENTS; i++) {
        clients[i].fd = -1;
        clients[i].rxLen = 0;
        clients[i].partialSinceMs = 0;
    }

    while (gRunning) {
        struct pollfd pfds[1 + MAX_CLIENTS];
        int nfds = 0;
        pfds[nfds].fd = listenFd;
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        nfds++;

        int slotMap[1 + MAX_CLIENTS];
        slotMap[0] = -1;
        int hasPartial = 0;
        for (int i = 0; i < MAX_CLIENTS; i++) {
            if (clients[i].fd >= 0) {
                pfds[nfds].fd = clients[i].fd;
                pfds[nfds].events = POLLIN;
                pfds[nfds].revents = 0;
                slotMap[nfds] = i;
                nfds++;
                if (clients[i].rxLen > 0) hasPartial = 1;
            }
        }

        int pr = poll(pfds, (nfds_t)nfds, hasPartial ? 250 : 3000);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }

        uint64_t nowMs = monotonicMs();
        if (pr > 0 && (pfds[0].revents & POLLIN)) {
            int cfd = accept(listenFd, NULL, NULL);
            if (cfd >= 0) {
                uid_t peerUid = (uid_t)-1;
                gid_t peerGid = (gid_t)-1;
                if (getpeereid(cfd, &peerUid, &peerGid) != 0) {
                    blog("rejecting bridge client: getpeereid failed: %s", strerror(errno));
                    close(cfd);
                } else if (peerUid != gAllowedUid) {
                    blog("rejecting bridge client: peer uid=%u != allowed uid=%u",
                         (unsigned)peerUid, (unsigned)gAllowedUid);
                    close(cfd);
                } else {
                    int flags = fcntl(cfd, F_GETFL, 0);
                    if (flags >= 0) {
                        (void)fcntl(cfd, F_SETFL, flags | O_NONBLOCK);
                    }
                    struct timeval tv = { 1, 0 };
                    int bufSz = 65536;
                    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
                    setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &bufSz, sizeof(bufSz));
                    setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &bufSz, sizeof(bufSz));
                    int placed = 0;
                    for (int i = 0; i < MAX_CLIENTS; i++) {
                        if (clients[i].fd < 0) {
                            clients[i].fd = cfd;
                            clients[i].rxLen = 0;
                            clients[i].partialSinceMs = 0;
                            placed = 1;
                            break;
                        }
                    }
                    if (!placed) close(cfd);
                }
            }
        }

        for (int k = 1; k < nfds; k++) {
            int slot = slotMap[k];
            if (slot < 0 || clients[slot].fd < 0) continue;

            if (pr > 0 && (pfds[k].revents & POLLNVAL)) {
                clients[slot].fd = -1;
                clients[slot].rxLen = 0;
                clients[slot].partialSinceMs = 0;
                continue;
            }

            // Drain POLLIN before checking POLLHUP so half-closed clients don't lose buffered requests.
            if (pr > 0 && (pfds[k].revents & POLLIN)) {
                int dropClient = 0;
                for (int burst = 0; burst < 8 && !dropClient; burst++) {
                    size_t need = sizeof(SDBridgeRequest) - clients[slot].rxLen;
                    ssize_t n = read(clients[slot].fd, clients[slot].rxBuf + clients[slot].rxLen, need);
                    if (n < 0) {
                        if (errno == EINTR) continue;
                        if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                        dropClient = 1;
                        break;
                    }
                    if (n == 0) {
                        dropClient = 1;
                        break;
                    }
                    if (clients[slot].rxLen == 0) {
                        clients[slot].partialSinceMs = nowMs;
                    }
                    clients[slot].rxLen += (size_t)n;
                    if (clients[slot].rxLen == sizeof(SDBridgeRequest)) {
                        SDBridgeRequest req;
                        memcpy(&req, clients[slot].rxBuf, sizeof(req));
                        clients[slot].rxLen = 0;
                        clients[slot].partialSinceMs = 0;

                        SDBridgeReply rep;
                        handleBridgeRequest(&req, &rep);
                        if (writeAll(clients[slot].fd, &rep, sizeof(rep)) != 0) {
                            dropClient = 1;
                            break;
                        }
                    }
                }
                if (dropClient) {
                    close(clients[slot].fd);
                    clients[slot].fd = -1;
                    clients[slot].rxLen = 0;
                    clients[slot].partialSinceMs = 0;
                    continue;
                }
            } else if (pr > 0 && (pfds[k].revents & (POLLERR | POLLHUP))) {
                close(clients[slot].fd);
                clients[slot].fd = -1;
                clients[slot].rxLen = 0;
                clients[slot].partialSinceMs = 0;
                continue;
            }

            // Evict stalled clients that dribble partial frames beyond 1.5s
            if (clients[slot].fd >= 0 && clients[slot].rxLen > 0 &&
                nowMs >= clients[slot].partialSinceMs &&
                (nowMs - clients[slot].partialSinceMs) > 1500ULL) {
                close(clients[slot].fd);
                clients[slot].fd = -1;
                clients[slot].rxLen = 0;
                clients[slot].partialSinceMs = 0;
            }
        }
    }

    blog("SkyproHIDBridge shutting down");
    for (int i = 0; i < MAX_CLIENTS; i++) {
        if (clients[i].fd >= 0) close(clients[i].fd);
    }
    close(listenFd);
    unlink(gBridgeSockPath);
    if (!gBridgeSockArg && gEndpointFilePath && gEndpointFilePath[0]) {
        unlink(gEndpointFilePath);
    }
    pthread_join(kth, NULL);
    return 0;
}

// test_hid_protocols.c — Automated unit + live loopback integration test suite
// Verifies:
//   1) macOS CGKeyCode -> USB HID Usage Page 0x07 mapping
//   2) SkyproHIDBridge <-> Mock Karabiner v9.0.0 unix_domain_stream live socket loopback
//      (explicit socket: status, pointing, keyboard, reset, invalid magic, half-close handling)
//   3) SkyproHIDBridge randomized per-launch socket generation + endpoint discovery + clean shutdown
//   4) Bridge socket/endpoint are 0600 and --allow-uid rejects peers with a different uid
//   5) Input-method sender path filter (macOS standard Input Methods directories)

#include "sd_cursor_step.h"
#include "sd_hid_keymap.h"
#include "sd_input_filter.h"
#include "sd_tap_order.h"
#include "sd_vhid_proto.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

static int writeAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t s = 0;
    while (s < len) {
        ssize_t n = write(fd, p + s, len - s);
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; return -1; }
        s += (size_t)n;
    }
    return 0;
}

static int readExact(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t g = 0;
    while (g < len) {
        ssize_t n = read(fd, p + g, len - g);
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; return -1; }
        g += (size_t)n;
    }
    return 0;
}

static uint32_t decBE32(const uint8_t b[4]) {
    return ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3];
}
static void encBE32(uint8_t b[4], uint32_t v) {
    b[0] = (v >> 24) & 0xFF; b[1] = (v >> 16) & 0xFF; b[2] = (v >> 8) & 0xFF; b[3] = v & 0xFF;
}
static uint64_t decBE64(const uint8_t b[8]) {
    return ((uint64_t)b[0] << 56) | ((uint64_t)b[1] << 48) | ((uint64_t)b[2] << 40) | ((uint64_t)b[3] << 32) |
           ((uint64_t)b[4] << 24) | ((uint64_t)b[5] << 16) | ((uint64_t)b[6] << 8)  | b[7];
}
static void encBE64(uint8_t b[8], uint64_t v) {
    b[0] = (v >> 56) & 0xFF; b[1] = (v >> 48) & 0xFF; b[2] = (v >> 40) & 0xFF; b[3] = (v >> 32) & 0xFF;
    b[4] = (v >> 24) & 0xFF; b[5] = (v >> 16) & 0xFF; b[6] = (v >> 8)  & 0xFF; b[7] = v & 0xFF;
}

// ---------------- Test 1: Keymap ----------------
static void test_keymap(void) {
    assert(sdCGKeyCodeToHIDUsage(0x00) == 0x04); // A
    assert(sdCGKeyCodeToHIDUsage(0x08) == 0x06); // C
    assert(sdCGKeyCodeToHIDUsage(0x04) == 0x0B); // H
    assert(sdCGKeyCodeToHIDUsage(0x09) == 0x19); // V
    assert(sdCGKeyCodeToHIDUsage(0x06) == 0x1D); // Z
    assert(sdCGKeyCodeToHIDUsage(0x12) == 0x1E); // 1
    assert(sdCGKeyCodeToHIDUsage(0x1D) == 0x27); // 0
    assert(sdCGKeyCodeToHIDUsage(0x24) == 0x28); // Return
    assert(sdCGKeyCodeToHIDUsage(0x35) == 0x29); // Esc
    assert(sdCGKeyCodeToHIDUsage(0x33) == 0x2A); // Backspace
    assert(sdCGKeyCodeToHIDUsage(0x30) == 0x2B); // Tab
    assert(sdCGKeyCodeToHIDUsage(0x31) == 0x2C); // Space
    assert(sdCGKeyCodeToHIDUsage(0x7A) == 0x3A); // F1
    assert(sdCGKeyCodeToHIDUsage(0x6F) == 0x45); // F12
    assert(sdCGKeyCodeToHIDUsage(0x7B) == 0x50); // Left
    assert(sdCGKeyCodeToHIDUsage(0x7C) == 0x4F); // Right
    assert(sdCGKeyCodeToHIDUsage(0x7D) == 0x51); // Down
    assert(sdCGKeyCodeToHIDUsage(0x7E) == 0x52); // Up
    assert(sdCGKeyCodeToModifierBit(0x37) == SD_HID_MOD_LGUI);
    assert(sdCGKeyCodeToModifierBit(0x38) == SD_HID_MOD_LSHIFT);
    assert(sdModifierMaskFromCGFlags(kCGEventFlagMaskCommand | kCGEventFlagMaskShift) ==
           (SD_HID_MOD_LGUI | SD_HID_MOD_LSHIFT));
    printf("[PASS] Test 1: macOS CGKeyCode -> USB HID keymap\n");
}

// ---------------- Mock Karabiner v9 Server ----------------
typedef struct {
    int listenFd;
    volatile int sawKbdInit;
    volatile int sawPtrInit;
    volatile int sawStatusAck;
    volatile int sawPointingReport;
    volatile int sawKeyboardReport;
    volatile int sawKbdReset;
    volatile int sawPtrReset;
    volatile int stop;
} MockKarabinerState;

static void *mockKarabinerServerThread(void *arg) {
    MockKarabinerState *st = (MockKarabinerState *)arg;
    struct pollfd lpfd = { st->listenFd, POLLIN, 0 };
    if (poll(&lpfd, 1, 3000) <= 0) return NULL;
    int cfd = accept(st->listenFd, NULL, NULL);
    if (cfd < 0) return NULL;

    uint8_t statusPairs[8] = {
        SD_KARABINER_RESP_DRIVER_ACTIVATED, 1,
        SD_KARABINER_RESP_DRIVER_CONNECTED, 1,
        SD_KARABINER_RESP_VIRTUAL_HID_KBD_READY, 1,
        SD_KARABINER_RESP_VIRTUAL_HID_POINTING_READY, 1,
    };
    uint8_t pushFrame[4 + 1 + 8 + 8];
    encBE32(pushFrame, 1 + 8 + 8);
    pushFrame[4] = SD_UDS_MSG_REQUEST;
    encBE64(pushFrame + 5, 999ULL);
    memcpy(pushFrame + 13, statusPairs, 8);
    (void)writeAll(cfd, pushFrame, sizeof(pushFrame));

    while (!st->stop) {
        struct pollfd pfd = { cfd, POLLIN, 0 };
        if (poll(&pfd, 1, 50) <= 0) continue;
        uint8_t hdr[4];
        if (readExact(cfd, hdr, 4) != 0) break;
        uint32_t bsz = decBE32(hdr);
        assert(bsz >= 1 && bsz <= 2048);
        uint8_t body[2048];
        if (readExact(cfd, body, bsz) != 0) break;

        uint8_t mtype = body[0];
        if (mtype == SD_UDS_MSG_RESPONSE) {
            uint64_t rid = decBE64(body + 1);
            if (rid == 999ULL) st->sawStatusAck = 1;
        } else if (mtype == SD_UDS_MSG_REQUEST) {
            assert(bsz >= 12);
            uint64_t rid = decBE64(body + 1);
            uint16_t pver = 0;
            memcpy(&pver, body + 9, 2);
            assert(pver == SD_KARABINER_CLIENT_PROTOCOL_VERSION);
            uint8_t reqType = body[11];
            const uint8_t *payload = body + 12;
            size_t plen = bsz - 12;

            if (reqType == SD_KARABINER_REQ_KBD_INITIALIZE) {
                assert(plen == sizeof(SDKarabinerKbdParams));
                SDKarabinerKbdParams kp;
                memcpy(&kp, payload, sizeof(kp));
                assert(kp.vendor_id == 0x16c0ULL && kp.product_id == 0x27dbULL && kp.country_code == 33ULL);
                st->sawKbdInit = 1;
            } else if (reqType == SD_KARABINER_REQ_POINTING_INITIALIZE) {
                assert(plen == 0);
                st->sawPtrInit = 1;
            } else if (reqType == SD_KARABINER_REQ_POST_POINTING_REPORT) {
                assert(plen == sizeof(SDKarabinerPointingInput));
                SDKarabinerPointingInput pi;
                memcpy(&pi, payload, sizeof(pi));
                assert(pi.buttons == 1 && pi.x == 15 && pi.y == -20 && pi.vertical_wheel == 3 && pi.horizontal_wheel == 0);
                st->sawPointingReport = 1;
            } else if (reqType == SD_KARABINER_REQ_POST_KEYBOARD_REPORT) {
                assert(plen == sizeof(SDKarabinerKeyboardInput));
                SDKarabinerKeyboardInput ki;
                memcpy(&ki, payload, sizeof(ki));
                assert(ki.report_id == 1 && ki.modifiers == SD_HID_MOD_LGUI && ki.reserved == 0 && ki.keys[0] == 0x06);
                st->sawKeyboardReport = 1;
            } else if (reqType == SD_KARABINER_REQ_KBD_RESET) {
                assert(plen == 0);
                st->sawKbdReset = 1;
            } else if (reqType == SD_KARABINER_REQ_POINTING_RESET) {
                assert(plen == 0);
                st->sawPtrReset = 1;
            }

            uint8_t ack[13];
            encBE32(ack, 9);
            ack[4] = SD_UDS_MSG_RESPONSE;
            encBE64(ack + 5, rid);
            (void)writeAll(cfd, ack, sizeof(ack));
        }
    }
    close(cfd);
    return NULL;
}

static int connectUnixWithRetry(const char *path) {
    for (int i = 0; i < 40; i++) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return -1;
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) return fd;
        close(fd);
        usleep(50000);
    }
    return -1;
}

static int statWithRetry(const char *path, struct stat *out) {
    for (int i = 0; i < 40; i++) {
        if (stat(path, out) == 0) return 0;
        usleep(50000);
    }
    return -1;
}

static void assertPrivateFileMode(const char *path, const char *label) {
    struct stat st;
    if (statWithRetry(path, &st) != 0) {
        fprintf(stderr, "assertPrivateFileMode: %s missing at %s\n", label, path);
        assert(0);
    }
    if ((st.st_mode & 0777) != 0600) {
        fprintf(stderr, "assertPrivateFileMode: %s at %s has mode %04o (expected 0600)\n",
                label, path, (unsigned)(st.st_mode & 0777));
        assert(0);
    }
}

static void assertFileOwnerUid(const char *path, const char *label, uid_t expectedUid) {
    struct stat st;
    if (statWithRetry(path, &st) != 0) {
        fprintf(stderr, "assertFileOwnerUid: %s missing at %s\n", label, path);
        assert(0);
    }
    if (st.st_uid != expectedUid) {
        fprintf(stderr, "assertFileOwnerUid: %s at %s is owned by uid %u (expected %u)\n",
                label, path, (unsigned)st.st_uid, (unsigned)expectedUid);
        assert(0);
    }
}

// Create a private (0700) per-run fixture directory, analogous to tempfile.mkdtemp().
// Never reuse predictable fixed paths in shared /tmp.
static int makePrivateTestDir(char *dir, size_t cap) {
    const char *tmp = getenv("TMPDIR");
    const char *bases[2] = { (tmp && tmp[0] == '/') ? tmp : NULL, "/tmp" };
    const size_t sunMax = sizeof(((struct sockaddr_un *)0)->sun_path);
    for (int i = 0; i < 2; i++) {
        const char *base = bases[i];
        if (!base) continue;
        size_t blen = strlen(base);
        const char *sep = (blen > 0 && base[blen - 1] == '/') ? "" : "/";
        int n = snprintf(dir, cap, "%s%sskypro_hid_test.XXXXXX", base, sep);
        // Leave room for "/ep.txt" plus NUL within sockaddr_un.sun_path.
        if (n < 0 || (size_t)n >= cap || (size_t)n + 10 > sunMax) continue;
        if (mkdtemp(dir) != NULL) return 0;
    }
    return -1;
}

// ---------------- Test 2: Explicit Bridge Socket Loopback ----------------
static void test_karabiner_bridge_loopback(const char *bridgeBin) {
    char dir[160], ksock[128], bsock[128], epfile[128], blog[128];
    assert(makePrivateTestDir(dir, sizeof(dir)) == 0);
    snprintf(ksock,  sizeof(ksock),  "%s/k.sock", dir);
    snprintf(bsock,  sizeof(bsock),  "%s/b.sock", dir);
    snprintf(epfile, sizeof(epfile), "%s/ep.txt", dir);
    snprintf(blog,   sizeof(blog),   "%s/b.log", dir);
    unlink(ksock); unlink(bsock); unlink(epfile); unlink(blog);

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(lfd >= 0);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, ksock, sizeof(addr.sun_path) - 1);
    assert(bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    assert(listen(lfd, 4) == 0);

    MockKarabinerState mst;
    memset(&mst, 0, sizeof(mst));
    mst.listenFd = lfd;
    pthread_t sth;
    assert(pthread_create(&sth, NULL, mockKarabinerServerThread, &mst) == 0);

    pid_t cpid = fork();
    assert(cpid >= 0);
    if (cpid == 0) {
        if (geteuid() == 0) {
            // Running tests as root: explicitly allow uid 0 (default would be the /dev/console owner).
            execl(bridgeBin, bridgeBin,
                  "--karabiner-sock", ksock,
                  "--bridge-sock", bsock,
                  "--endpoint-file", epfile,
                  "--log", blog,
                  "--allow-uid", "0",
                  (char *)NULL);
        } else {
            execl(bridgeBin, bridgeBin,
                  "--karabiner-sock", ksock,
                  "--bridge-sock", bsock,
                  "--endpoint-file", epfile,
                  "--log", blog,
                  (char *)NULL);
        }
        _exit(127);
    }

    int bfd = connectUnixWithRetry(bsock);
    assert(bfd >= 0);

    // Bridge socket and endpoint file must be owner-only (0600).
    assertPrivateFileMode(bsock, "bridge socket");
    assertPrivateFileMode(epfile, "endpoint file");

    SDBridgeReply rep;
    memset(&rep, 0, sizeof(rep));
    for (int i = 0; i < 40; i++) {
        SDBridgeRequest req;
        memset(&req, 0, sizeof(req));
        req.magic = SD_BRIDGE_MAGIC;
        req.op = SD_BRIDGE_OP_STATUS;
        assert(writeAll(bfd, &req, sizeof(req)) == 0);
        assert(readExact(bfd, &rep, sizeof(rep)) == 0);
        if (rep.connected && rep.kbd_ready && rep.pointing_ready) break;
        usleep(50000);
    }
    assert(rep.ok == 1 && rep.connected == 1 && rep.driver_activated == 1 &&
           rep.driver_connected == 1 && rep.kbd_ready == 1 && rep.pointing_ready == 1);

    // Pointing report
    SDBridgeRequest preq;
    memset(&preq, 0, sizeof(preq));
    preq.magic = SD_BRIDGE_MAGIC;
    preq.op = SD_BRIDGE_OP_POINTING;
    preq.payload.pointing.buttons = 1;
    preq.payload.pointing.x = 15;
    preq.payload.pointing.y = -20;
    preq.payload.pointing.vertical_wheel = 3;
    assert(writeAll(bfd, &preq, sizeof(preq)) == 0);
    assert(readExact(bfd, &rep, sizeof(rep)) == 0);
    assert(rep.ok == 1);

    // Keyboard report
    SDBridgeRequest kreq;
    memset(&kreq, 0, sizeof(kreq));
    kreq.magic = SD_BRIDGE_MAGIC;
    kreq.op = SD_BRIDGE_OP_KEYBOARD;
    kreq.payload.keyboard.report_id = 1;
    kreq.payload.keyboard.modifiers = SD_HID_MOD_LGUI;
    kreq.payload.keyboard.keys[0] = 0x06;
    assert(writeAll(bfd, &kreq, sizeof(kreq)) == 0);
    assert(readExact(bfd, &rep, sizeof(rep)) == 0);
    assert(rep.ok == 1 && rep.reports_sent >= 2);

    // Invalid magic rejected without disconnecting
    SDBridgeRequest badReq;
    memset(&badReq, 0, sizeof(badReq));
    badReq.magic = 0xDEADBEEFu;
    badReq.op = SD_BRIDGE_OP_STATUS;
    assert(writeAll(bfd, &badReq, sizeof(badReq)) == 0);
    assert(readExact(bfd, &rep, sizeof(rep)) == 0);
    assert(rep.magic == SD_BRIDGE_MAGIC && rep.ok == 0);

    // Half-closed client RESET test
    int hfd = connectUnixWithRetry(bsock);
    assert(hfd >= 0);
    SDBridgeRequest rreq;
    memset(&rreq, 0, sizeof(rreq));
    rreq.magic = SD_BRIDGE_MAGIC;
    rreq.op = SD_BRIDGE_OP_RESET;
    assert(writeAll(hfd, &rreq, sizeof(rreq)) == 0);
    shutdown(hfd, SHUT_WR);
    assert(readExact(hfd, &rep, sizeof(rep)) == 0);
    assert(rep.magic == SD_BRIDGE_MAGIC && rep.ok == 1);
    close(hfd);

    for (int i = 0; i < 40 && !(mst.sawPointingReport && mst.sawKeyboardReport &&
                                mst.sawStatusAck && mst.sawKbdReset && mst.sawPtrReset); i++) {
        usleep(10000);
    }
    assert(mst.sawKbdInit && mst.sawPtrInit && mst.sawStatusAck &&
           mst.sawPointingReport && mst.sawKeyboardReport &&
           mst.sawKbdReset && mst.sawPtrReset);

    close(bfd);
    kill(cpid, SIGTERM);
    int wstatus = 0;
    waitpid(cpid, &wstatus, 0);
    mst.stop = 1;
    pthread_join(sth, NULL);
    close(lfd);
    unlink(ksock); unlink(bsock); unlink(epfile); unlink(blog);
    rmdir(dir);
    printf("[PASS] Test 2: SkyproHIDBridge <-> Mock Karabiner v9.0.0 live socket loopback\n");
}

// ---------------- Test 3: Randomized Per-Launch Bridge Socket & Endpoint Discovery ----------------
static void test_randomized_bridge_socket(const char *bridgeBin) {
    char dir[160], ksock[128], epfile[128], blog[128];
    assert(makePrivateTestDir(dir, sizeof(dir)) == 0);
    snprintf(ksock,  sizeof(ksock),  "%s/k.sock", dir);
    snprintf(epfile, sizeof(epfile), "%s/ep.txt", dir);
    snprintf(blog,   sizeof(blog),   "%s/b.log", dir);
    unlink(ksock); unlink(epfile); unlink(blog);

    char sockPath1[128] = {0}, sockPath2[128] = {0};
    for (int run = 0; run < 2; run++) {
        pid_t cpid = fork();
        assert(cpid >= 0);
        if (cpid == 0) {
            if (geteuid() == 0) {
                // Running tests as root: explicitly allow uid 0 (default would be the /dev/console owner).
                execl(bridgeBin, bridgeBin,
                      "--karabiner-sock", ksock,
                      "--endpoint-file", epfile,
                      "--log", blog,
                      "--allow-uid", "0",
                      (char *)NULL);
            } else {
                execl(bridgeBin, bridgeBin,
                      "--karabiner-sock", ksock,
                      "--endpoint-file", epfile,
                      "--log", blog,
                      (char *)NULL);
            }
            _exit(127);
        }

        // Wait for endpoint file to appear
        char discovered[128] = {0};
        for (int i = 0; i < 40; i++) {
            int fd = open(epfile, O_RDONLY);
            if (fd >= 0) {
                ssize_t n = read(fd, discovered, sizeof(discovered) - 1);
                close(fd);
                if (n > 0) {
                    discovered[n] = '\0';
                    while (n > 0 && (discovered[n - 1] == '\n' || discovered[n - 1] == '\r')) discovered[--n] = '\0';
                    if (discovered[0] == '/') break;
                }
            }
            usleep(50000);
        }
        // Verify strict UUIDv4 hidden socket path: /tmp/.xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx.sock (47 chars)
        assertPrivateFileMode(epfile, "endpoint file");
        assertPrivateFileMode(discovered, "randomized bridge socket");
        assert(strncmp(discovered, "/tmp/.", 6) == 0);
        assert(strlen(discovered) == 47);
        assert(strcmp(discovered + 42, ".sock") == 0);
        assert(strstr(discovered, "sky") == NULL && strstr(discovered, "Sky") == NULL && strstr(discovered, "hid") == NULL);

        // Verify live STATUS request works on discovered randomized socket
        int bfd = connectUnixWithRetry(discovered);
        assert(bfd >= 0);
        SDBridgeRequest req;
        SDBridgeReply rep;
        memset(&req, 0, sizeof(req));
        req.magic = SD_BRIDGE_MAGIC;
        req.op = SD_BRIDGE_OP_STATUS;
        assert(writeAll(bfd, &req, sizeof(req)) == 0);
        assert(readExact(bfd, &rep, sizeof(rep)) == 0);
        assert(rep.magic == SD_BRIDGE_MAGIC && rep.ok == 1);
        close(bfd);

        if (run == 0) snprintf(sockPath1, sizeof(sockPath1), "%s", discovered);
        else          snprintf(sockPath2, sizeof(sockPath2), "%s", discovered);

        kill(cpid, SIGTERM);
        int ws = 0;
        waitpid(cpid, &ws, 0);

        // Verify both randomized socket and endpoint file were cleaned up on exit
        struct stat st;
        assert(stat(discovered, &st) != 0);
        assert(stat(epfile, &st) != 0);
    }

    // Two launches MUST produce distinct randomized socket paths
    assert(strcmp(sockPath1, sockPath2) != 0);
    unlink(ksock); unlink(blog);
    rmdir(dir);
    printf("[PASS] Test 3: Randomized per-launch bridge socket (%s != %s) & clean teardown\n",
           sockPath1, sockPath2);
}

// ---------------- Test 4: --allow-uid Peer UID Enforcement ----------------
static void test_allow_uid_rejection(const char *bridgeBin) {
    char dir[160], ksock[128], bsock[128], epfile[128], blog[128];
    assert(makePrivateTestDir(dir, sizeof(dir)) == 0);
    snprintf(ksock,  sizeof(ksock),  "%s/k.sock", dir);
    snprintf(bsock,  sizeof(bsock),  "%s/b.sock", dir);
    snprintf(epfile, sizeof(epfile), "%s/ep.txt", dir);
    snprintf(blog,   sizeof(blog),   "%s/b.log", dir);
    unlink(ksock); unlink(bsock); unlink(epfile); unlink(blog);

    unsigned long long currentUid = (unsigned long long)geteuid();
    unsigned long long otherUid = (currentUid == 0xFFFFFFFFULL) ? 1ULL : currentUid + 1ULL;
    char allowUidArg[32];
    snprintf(allowUidArg, sizeof(allowUidArg), "%llu", otherUid);

    pid_t cpid = fork();
    assert(cpid >= 0);
    if (cpid == 0) {
        execl(bridgeBin, bridgeBin,
              "--karabiner-sock", ksock,
              "--bridge-sock", bsock,
              "--endpoint-file", epfile,
              "--log", blog,
              "--allow-uid", allowUidArg,
              (char *)NULL);
        _exit(127);
    }

    int bfd = connectUnixWithRetry(bsock);
    if (bfd < 0) {
        kill(cpid, SIGTERM);
        waitpid(cpid, NULL, 0);
        unlink(ksock); unlink(bsock); unlink(epfile); unlink(blog); rmdir(dir);
        assert(bfd >= 0);
    }

    assertPrivateFileMode(bsock, "bridge socket");
    assertPrivateFileMode(epfile, "endpoint file");

    if (geteuid() == 0) {
        // Root runs the bridge and chowns socket + endpoint to --allow-uid. Assert the
        // ownership directly so a broken chown/--allow-uid parse cannot still pass via the
        // default /dev/console-owner rejection path (which also rejects root).
        assertFileOwnerUid(bsock, "bridge socket", (uid_t)otherUid);
        assertFileOwnerUid(epfile, "endpoint file", (uid_t)otherUid);
    }

    // Bound the exchange so a buggy bridge can never hang the test suite.
    struct timeval tv = { 0, 500000 };
    setsockopt(bfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(bfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    SDBridgeRequest req;
    memset(&req, 0, sizeof(req));
    req.magic = SD_BRIDGE_MAGIC;
    req.op = SD_BRIDGE_OP_STATUS;

    int rejected = 0;
    if (writeAll(bfd, &req, sizeof(req)) != 0) {
        rejected = 1; // peer closed before/during write
    } else {
        uint8_t buf[sizeof(SDBridgeReply)];
        ssize_t n;
        do {
            n = read(bfd, buf, sizeof(buf));
        } while (n < 0 && errno == EINTR);
        if (n == 0) {
            rejected = 1; // EOF from bridge close()
        } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            rejected = 1; // ECONNRESET / EPIPE etc.
        }
    }
    if (!rejected) {
        close(bfd);
        kill(cpid, SIGTERM);
        waitpid(cpid, NULL, 0);
        unlink(ksock); unlink(bsock); unlink(epfile); unlink(blog); rmdir(dir);
        fprintf(stderr, "Test 4: mismatched peer uid %llu was not rejected by --allow-uid %llu\n",
                currentUid, otherUid);
        assert(0);
    }

    // Confirm the rejection came from the bridge's peer-uid check.
    int sawRejectLog = 0;
    for (int i = 0; i < 40 && !sawRejectLog; i++) {
        int lf = open(blog, O_RDONLY);
        if (lf >= 0) {
            char logBuf[8192];
            ssize_t n = read(lf, logBuf, sizeof(logBuf) - 1);
            close(lf);
            if (n > 0) {
                logBuf[n] = '\0';
                if (strstr(logBuf, "rejecting bridge client") != NULL) sawRejectLog = 1;
            }
        }
        if (!sawRejectLog) usleep(50000);
    }
    if (!sawRejectLog) {
        close(bfd);
        kill(cpid, SIGTERM);
        waitpid(cpid, NULL, 0);
        unlink(ksock); unlink(bsock); unlink(epfile); unlink(blog); rmdir(dir);
        fprintf(stderr, "Test 4: bridge log did not record the peer-uid rejection\n");
        assert(0);
    }

    close(bfd);
    kill(cpid, SIGTERM);
    int ws = 0;
    waitpid(cpid, &ws, 0);
    unlink(ksock); unlink(bsock); unlink(epfile); unlink(blog); rmdir(dir);
    printf("[PASS] Test 4: --allow-uid rejects mismatched peer uid (%llu != %llu)\n",
           currentUid, otherUid);
}

// ---------------- Test 5: Input Method Path Filter ----------------
static void test_input_method_filter(void) {
    // Positive standard macOS Input Methods bundle paths
    assert(sdIsInputMethodPath("/Library/Input Methods/CustomIME.app/Contents/MacOS/CustomIME") == 1);
    assert(sdIsInputMethodPath("/System/Library/Input Methods/SCIM.app/Contents/MacOS/SCIM") == 1);
    assert(sdIsInputMethodPath("/Users/alice/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel") == 1);

    // Counterexamples: empty, spoofed sibling dirs, empty username, path traversal, regular apps
    assert(sdIsInputMethodPath(NULL) == 0);
    assert(sdIsInputMethodPath("") == 0);
    assert(sdIsInputMethodPath("/Library/Input Methods/") == 0);
    assert(sdIsInputMethodPath("/System/Library/Input Methods/") == 0);
    assert(sdIsInputMethodPath("/Users//Library/Input Methods/Fake.app/Contents/MacOS/Fake") == 0);
    assert(sdIsInputMethodPath("/Library/Input Methods/../Applications/Fake.app/Contents/MacOS/Fake") == 0);
    assert(sdIsInputMethodPath("/Library/Input Methods/..") == 0);
    assert(sdIsInputMethodPath("/Library/Input MethodsEvil/FakeIME.app/Contents/MacOS/FakeIME") == 0);
    assert(sdIsInputMethodPath("/Users/alice/evil/Library/Input Methods/Fake.app/Contents/MacOS/Fake") == 0);
    assert(sdIsInputMethodPath("/Applications/ExampleAgent.app/Contents/MacOS/Helper") == 0);
    printf("[PASS] Test 5: Input-method path filter\n");
}

// ---------------- Test 6: Display-Safe Micro-Step Selector ----------------
static void test_cursor_micro_step(void) {
    CGRect mainDisp = CGRectMake(0, 0, 1440, 900);
    int8_t sx = 0, sy = 0;

    // Interior horizontal move: approach from left -> stepX = +1, preX inside bounds
    sdChooseMicroStepInBounds(500, 400, 100, 400, mainDisp, &sx, &sy);
    assert(sx == 1 && sy == 0);
    assert(500 - sx >= 0 && 500 - sx < 1440);

    // Interior vertical move: approach from bottom -> stepY = -1
    sdChooseMicroStepInBounds(500, 200, 500, 700, mainDisp, &sx, &sy);
    assert(sx == 0 && sy == -1);

    // All 4 display corners (in-place probe and incoming moves): pre-position stays strictly inside bounds
    double corners[4][2] = { {0, 0}, {1439, 0}, {0, 899}, {1439, 899} };
    for (int i = 0; i < 4; i++) {
        double tx = corners[i][0], ty = corners[i][1];
        sdChooseMicroStepInBounds(tx, ty, tx, ty, mainDisp, &sx, &sy);
        assert((sx != 0) ^ (sy != 0));
        double px = tx - (double)sx, py = ty - (double)sy;
        assert(px >= mainDisp.origin.x && px < mainDisp.origin.x + mainDisp.size.width);
        assert(py >= mainDisp.origin.y && py < mainDisp.origin.y + mainDisp.size.height);
    }

    // Negative multi-monitor left edge (-1920, 0)
    CGRect leftDisp = CGRectMake(-1920, 0, 1920, 1080);
    sdChooseMicroStepInBounds(-1920, 0, -1920, 0, leftDisp, &sx, &sy);
    assert(sx == -1 && sy == 0);
    assert(-1920 - sx == -1919);

    printf("[PASS] Test 6: Display-safe VHID MouseMoved micro-step selector\n");
}

// ---------------- Test 7: Tap-Ordering Audit (Newest-First CGGetEventTapList) ----------------
static void test_tap_order_audit(void) {
    const pid_t myPid = 70867;
    const pid_t otherPid = 2093;
    const CGEventMask mouseMask = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDown);
    const CGEventMask kbdMask   = CGEventMaskBit(kCGEventKeyDown);

    // Foreign enabled tap at index 0 (newer than ours at index 1) with overlapping mask -> reseat!
    CGEventTapInformation newerForeign[2];
    memset(newerForeign, 0, sizeof(newerForeign));
    newerForeign[0].tapPoint = kCGAnnotatedSessionEventTap;
    newerForeign[0].tappingProcess = otherPid;
    newerForeign[0].enabled = true;
    newerForeign[0].eventsOfInterest = mouseMask;
    newerForeign[1].tapPoint = kCGAnnotatedSessionEventTap;
    newerForeign[1].tappingProcess = myPid;
    newerForeign[1].enabled = true;
    newerForeign[1].eventsOfInterest = mouseMask | kbdMask;
    assert(sdTapListHasNewerForeignTap(newerForeign, 2, myPid, kCGAnnotatedSessionEventTap, mouseMask | kbdMask) == 1);

    // Disabled or non-overlapping or process-targeted foreign tap -> NO reseat
    newerForeign[0].enabled = false;
    assert(sdTapListHasNewerForeignTap(newerForeign, 2, myPid, kCGAnnotatedSessionEventTap, mouseMask | kbdMask) == 0);
    newerForeign[0].enabled = true;
    newerForeign[0].eventsOfInterest = CGEventMaskBit(kCGEventScrollWheel);
    assert(sdTapListHasNewerForeignTap(newerForeign, 2, myPid, kCGAnnotatedSessionEventTap, mouseMask | kbdMask) == 0);
    newerForeign[0].eventsOfInterest = mouseMask;
    newerForeign[0].processBeingTapped = otherPid;
    assert(sdTapListHasNewerForeignTap(newerForeign, 2, myPid, kCGAnnotatedSessionEventTap, mouseMask | kbdMask) == 0);

    // Ours is already newest (index 0), foreign is older (index 1) -> NO reseat!
    CGEventTapInformation oursNewest[2];
    memset(oursNewest, 0, sizeof(oursNewest));
    oursNewest[0].tapPoint = kCGAnnotatedSessionEventTap;
    oursNewest[0].tappingProcess = myPid;
    oursNewest[0].enabled = true;
    oursNewest[0].eventsOfInterest = mouseMask;
    oursNewest[1].tapPoint = kCGAnnotatedSessionEventTap;
    oursNewest[1].tappingProcess = otherPid;
    oursNewest[1].enabled = true;
    oursNewest[1].eventsOfInterest = mouseMask;
    assert(sdTapListHasNewerForeignTap(oursNewest, 2, myPid, kCGAnnotatedSessionEventTap, mouseMask) == 0);

    // Disabled retiring own tap at index 0 should be skipped (active own tap at index 2 is older than foreign at index 1)
    CGEventTapInformation retiringOwn[3];
    memset(retiringOwn, 0, sizeof(retiringOwn));
    retiringOwn[0].tapPoint = kCGAnnotatedSessionEventTap;
    retiringOwn[0].tappingProcess = myPid;
    retiringOwn[0].enabled = false;
    retiringOwn[0].eventsOfInterest = mouseMask;
    retiringOwn[1].tapPoint = kCGAnnotatedSessionEventTap;
    retiringOwn[1].tappingProcess = otherPid;
    retiringOwn[1].enabled = true;
    retiringOwn[1].eventsOfInterest = mouseMask;
    retiringOwn[2].tapPoint = kCGAnnotatedSessionEventTap;
    retiringOwn[2].tappingProcess = myPid;
    retiringOwn[2].enabled = true;
    retiringOwn[2].eventsOfInterest = mouseMask;
    assert(sdTapListHasNewerForeignTap(retiringOwn, 3, myPid, kCGAnnotatedSessionEventTap, mouseMask) == 1);

    // Multi-tap same-tapPoint mask disambiguation (Session HEAD + SessionTail, AnnotatedHead + AnnotatedTail)
    const CGEventMask moveSplitMask = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDragged);
    const CGEventMask fullMask = mouseMask | kbdMask | moveSplitMask;
    CGEventTapInformation multiOwn[3];
    memset(multiOwn, 0, sizeof(multiOwn));
    // Newest-first at pt=2: [0]=own full tail (reseated), [1]=foreign mouse tap, [2]=own moveSplit head (stale!)
    multiOwn[0].tapPoint = kCGAnnotatedSessionEventTap;
    multiOwn[0].tappingProcess = myPid;
    multiOwn[0].enabled = true;
    multiOwn[0].eventsOfInterest = fullMask;
    multiOwn[1].tapPoint = kCGAnnotatedSessionEventTap;
    multiOwn[1].tappingProcess = otherPid;
    multiOwn[1].enabled = true;
    multiOwn[1].eventsOfInterest = mouseMask;
    multiOwn[2].tapPoint = kCGAnnotatedSessionEventTap;
    multiOwn[2].tappingProcess = myPid;
    multiOwn[2].enabled = true;
    multiOwn[2].eventsOfInterest = moveSplitMask;
    // Full tail is already newest (0), while moveSplit head is behind foreign mouse tap (1)!
    assert(sdTapListHasNewerForeignTap(multiOwn, 3, myPid, kCGAnnotatedSessionEventTap, fullMask) == 0);
    assert(sdTapListHasNewerForeignTap(multiOwn, 3, myPid, kCGAnnotatedSessionEventTap, moveSplitMask) == 1);
    // If foreign tap is keyboard-only, moveSplit head does NOT overlap and needs no reseat (0).
    multiOwn[1].eventsOfInterest = kbdMask;
    assert(sdTapListHasNewerForeignTap(multiOwn, 3, myPid, kCGAnnotatedSessionEventTap, moveSplitMask) == 0);

    // Sliding-window burst limiter: rapid consecutive AI actions (e.g. 200ms apart) allowed,
    // <100ms duplicate blocked, and >8 reseats in 2s triggers 2s ping-pong backoff.
    SDTapReseatLimiter lim;
    memset(&lim, 0, sizeof(lim));
    uint64_t t = 10000000ULL;
    assert(sdTapReseatLimiterAllow(&lim, t) == 1);
    assert(sdTapReseatLimiterAllow(&lim, t + 50000ULL) == 0);   // < 100ms min gap
    for (int i = 1; i < SD_TAP_RESEAT_BURST_MAX; i++) {
        t += 150000ULL; // 150ms spacing: back-to-back move/click actions within 2s
        assert(sdTapReseatLimiterAllow(&lim, t) == 1);
    }
    // 9th attempt within the 2.0s window enters 2.0s backoff
    t += 150000ULL;
    assert(sdTapReseatLimiterAllow(&lim, t) == 0);
    assert(sdTapReseatLimiterAllow(&lim, t + 1000000ULL) == 0); // still in backoff
    assert(sdTapReseatLimiterAllow(&lim, t + 1999999ULL) == 0); // still in backoff
    // Recovers cleanly once backoff expires
    assert(sdTapReseatLimiterAllow(&lim, t + SD_TAP_RESEAT_BACKOFF_USEC) == 1);

    // Backward clock jump safety (no uint64 underflow / permanent lockout)
    assert(sdTapReseatLimiterAllow(&lim, 5000000ULL) == 1);

    printf("[PASS] Test 7: CGGetEventTapList newer-foreign-tap audit & burst limiter\n");
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    const char *bridgeBin = (argc > 1) ? argv[1] : "./SkyproHIDBridge";
    test_keymap();
    test_karabiner_bridge_loopback(bridgeBin);
    test_randomized_bridge_socket(bridgeBin);
    test_allow_uid_rejection(bridgeBin);
    test_input_method_filter();
    test_cursor_micro_step();
    test_tap_order_audit();
    printf("ALL SKYPRO HID PROTOCOL & RANDOMIZED SOCKET TESTS PASSED!\n");
    return 0;
}

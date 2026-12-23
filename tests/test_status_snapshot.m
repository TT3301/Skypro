// Hold a status reply back on an isolated socket pair. A UI snapshot must be
// readable before that reply arrives, even if the status worker is blocked.
#import <Foundation/Foundation.h>
#include <assert.h>
#include <sys/socket.h>
#include <unistd.h>

#import "../src/app/sd_vhid_client.m"

void sdLog(const char *fmt, ...) { (void)fmt; abort(); }
void sdEventTapHealthCheck(void) { abort(); }
int sdForceLockIsActive(void) { abort(); }
int sdForceLockObserveVHIDReadyEx(int ready, int fresh) { (void)ready; (void)fresh; abort(); }

int main(void) {
    @autoreleasepool {
        int pair[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
        gVHIDStatusFd = pair[0];
        dispatch_queue_t worker = dispatch_queue_create("test.status", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_t reader = dispatch_queue_create("test.snapshot", DISPATCH_QUEUE_SERIAL);
        for (int n = 1; n <= 2; n++) {
            dispatch_async(worker, ^{ sdVHIDProbeStatus(); });
            SDBridgeRequest req;
            assert(recv(pair[1], &req, sizeof(req), MSG_WAITALL) == sizeof(req));
            assert(req.magic == SD_BRIDGE_MAGIC && req.op == SD_BRIDGE_OP_STATUS);
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block SDBridgeReply cached;
            __block int online;
            __block int readySnapshot;
            dispatch_async(reader, ^{
                sdVHIDGetStatusSnapshot(&cached, &online);
                readySnapshot = sdVHIDIsReady();
                dispatch_semaphore_signal(done);
            });
            long blocked = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC));
            SDBridgeReply next = { .magic = SD_BRIDGE_MAGIC, .ok = 1, .bridge_pid = n,
                                   .connected = (n == 1), .kbd_ready = 1, .pointing_ready = 1 };
            assert(send(pair[1], &next, sizeof(next), 0) == sizeof(next));
            dispatch_sync(worker, ^{});
            dispatch_sync(reader, ^{});
            dispatch_release(done);
            if (blocked) {
                fprintf(stderr, "FAIL: UI snapshot or readiness check blocked waiting for a status reply\n");
                return 1;
            }
            assert(cached.bridge_pid == n - 1 && online == (n > 1));
            assert(readySnapshot == (n == 2 ? 1 : 0));
            sdVHIDGetStatusSnapshot(&cached, &online);
            assert(online && cached.bridge_pid == n && cached.connected == (n == 1));
            assert(sdVHIDIsReady() == (n == 1 ? 1 : 0));
        }
        // Multi-device VHID registry ID matching
        int64_t mouseIds[2] = { 0x100053e28LL, 0x100099999LL };
        int64_t kbdIds[2]   = { 0x100053e1cLL, 0x100088888LL };
        vhidStoreDevIDSet(&gVHIDMouseDevID, gVHIDMouseDevIDs, &gVHIDMouseDevIDCount, mouseIds, 2);
        vhidStoreDevIDSet(&gVHIDKbdDevID,   gVHIDKbdDevIDs,   &gVHIDKbdDevIDCount,   kbdIds,   2);
        assert(sdVHIDHasMouseDevID() == 1 && sdVHIDHasKbdDevID() == 1);
        assert(sdVHIDMatchesMouseDevID(0x100053e28LL) == 1);
        assert(sdVHIDMatchesMouseDevID(0x100099999LL) == 1);
        assert(sdVHIDMatchesMouseDevID(0x100053e1cLL) == 0);
        assert(sdVHIDMatchesMouseDevID(0) == 0);
        assert(sdVHIDMatchesKbdDevID(0x100053e1cLL) == 1);
        assert(sdVHIDMatchesKbdDevID(0x100088888LL) == 1);
        assert(sdVHIDMatchesKbdDevID(0x100053e28LL) == 0);
        vhidStoreDevIDSet(&gVHIDMouseDevID, gVHIDMouseDevIDs, &gVHIDMouseDevIDCount, NULL, 0);
        assert(sdVHIDHasMouseDevID() == 0 && sdVHIDMatchesMouseDevID(0x100053e28LL) == 0);

        vhidMarkOffline();
        SDBridgeReply offline;
        int online;
        sdVHIDGetStatusSnapshot(&offline, &online);
        assert(!online && offline.bridge_pid == 0 && sdVHIDIsReady() == 0);
        close(pair[0]);
        close(pair[1]);
        dispatch_release(worker);
        dispatch_release(reader);
        puts("[PASS] UI status snapshots & multi-device VHID registry matching");
    }
}

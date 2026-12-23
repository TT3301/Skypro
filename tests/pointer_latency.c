// Passive probe. Binary timing data only, with no coordinates, identifiers or button events.
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

// Native UInt64s shared with pointer_latency.py. Only the serial writer can block
// on stdout. If it falls behind by two seconds, fail instead of timing our own I/O.
enum { slots = 8, capacity = 16384 };
typedef struct {
    uint64_t end, count, invalid;
    struct { uint64_t stamp, age; } samples[capacity];
} Batch;
static Batch ring[slots], *active;
static atomic_uint pending;
static int interrupted;

static void sendBatch(void *ctx) {
    Batch *batch = ctx;
    size_t bytes = offsetof(Batch, samples) + batch->count * sizeof(batch->samples[0]);
    const char *p = ctx;
    while (bytes) {
        ssize_t n = write(STDOUT_FILENO, p, bytes);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) _Exit(2);
        p += n;
        bytes -= (size_t)n;
    }
    atomic_fetch_sub(&pending, 1);
}

static CGEventRef timed(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *ctx) {
    (void)proxy;
    (void)ctx;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (type != kCGEventMouseMoved || active->count == capacity) {
        interrupted = 1;
        return event;
    }
    uint64_t stamp = CGEventGetTimestamp(event);
    if (stamp && stamp <= now) {
        active->samples[active->count].stamp = stamp;
        active->samples[active->count++].age = now - stamp;
    } else {
        active->invalid++;
    }
    return event;
}

int main(void) {
    if (!CGPreflightListenEventAccess()) {
        fprintf(stderr, "No existing Input Monitoring permission. Skipping sample.\n");
        return 2;
    }
    CFMachPortRef port = CGEventTapCreate(kCGAnnotatedSessionEventTap, kCGTailAppendEventTap,
        kCGEventTapOptionListenOnly, CGEventMaskBit(kCGEventMouseMoved), timed, NULL);
    CFRunLoopSourceRef src = port ? CFMachPortCreateRunLoopSource(NULL, port, 0) : NULL;
    if (!src) {
        fprintf(stderr, "Cannot install the passive pointer listener.\n");
        if (port) CFRelease(port);
        return 2;
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopDefaultMode);
    dispatch_queue_t writer = dispatch_queue_create("pointer.timing", DISPATCH_QUEUE_SERIAL);
    for (unsigned i = 0; atomic_load(&pending) < slots; i = (i + 1) % slots) {
        active = &ring[i];
        active->count = active->invalid = 0;
        SInt32 result = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
        active->end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (result != kCFRunLoopRunTimedOut || interrupted || !CGEventTapIsEnabled(port)) break;
        atomic_fetch_add(&pending, 1);
        dispatch_async_f(writer, active, sendBatch);
    }
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, kCFRunLoopDefaultMode);
    CFMachPortInvalidate(port);
    CFRelease(src);
    CFRelease(port);
    fprintf(stderr, "Pointer sampling interrupted or timing buffer full.\n");
    return 2;
}

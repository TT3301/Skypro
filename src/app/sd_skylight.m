// sd_skylight.m — Thread-safe SkyLight private API dynamic loader

#import "sd_skylight.h"
#import "sd_macos_compat.h"
#import "sd_state.h"

#include <dlfcn.h>
#include <pthread.h>

typedef void (*SLSCaptureToRectFn)(uint32_t, uint64_t *, bool, uint32_t, CGImageRef *, CGRect);
typedef uint32_t (*SLSMainConnFn)(void);
typedef int32_t (*SLSOrderWindowFn)(uint32_t cid, uint32_t wid, int32_t mode, uint32_t relativeToWid);
typedef int32_t (*SLSGetSharingStateFn)(uint32_t cid, uint32_t wid, int32_t *outState);

static pthread_mutex_t      gSLSLock            = PTHREAD_MUTEX_INITIALIZER;
static SLSCaptureToRectFn   gSLSCapture         = NULL;
static SLSMainConnFn        gSLSMainConn        = NULL;
static SLSOrderWindowFn     gSLSOrderWindow     = NULL;
static SLSGetSharingStateFn gSLSGetSharingState = NULL;
static uint32_t             gSLSCid             = 0;

int sdInitSkyLight(void) {
    if (atomic_load_explicit(&gSLSOk, memory_order_acquire)) return 1;

    pthread_mutex_lock(&gSLSLock);
    if (atomic_load_explicit(&gSLSOk, memory_order_relaxed)) {
        pthread_mutex_unlock(&gSLSLock);
        return 1;
    }

    void *h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
    if (!h) h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW);
    if (!h) {
        sdLog("SkyLight dlopen FAILED: %s", dlerror());
        pthread_mutex_unlock(&gSLSLock);
        return 0;
    }

    SLSCaptureToRectFn   capFn   = (SLSCaptureToRectFn)dlsym(h, "SLSCaptureWindowsContentsToRectWithOptions");
    SLSMainConnFn        connFn  = (SLSMainConnFn)dlsym(h, "SLSMainConnectionID");
    SLSOrderWindowFn     ordFn   = (SLSOrderWindowFn)dlsym(h, "SLSOrderWindow");
    SLSGetSharingStateFn shareFn = (SLSGetSharingStateFn)dlsym(h, "SLSGetWindowSharingState");
    if (!capFn || !connFn) {
        sdLog("SkyLight symbols missing capture=%p mainConn=%p order=%p", capFn, connFn, ordFn);
        pthread_mutex_unlock(&gSLSLock);
        return 0;
    }

    gSLSCapture         = capFn;
    gSLSMainConn        = connFn;
    gSLSOrderWindow     = ordFn;
    gSLSGetSharingState = shareFn;
    gSLSCid             = connFn();
    atomic_store_explicit(&gSLSOk, 1, memory_order_release);

    sdLog("SkyLight ready cid=%u orderFn=%p sharingFn=%p", gSLSCid, gSLSOrderWindow, gSLSGetSharingState);
    pthread_mutex_unlock(&gSLSLock);
    return 1;
}

CGImageRef sdSLSCaptureWindow(CGWindowID wid, CGRect bounds) {
    if (!atomic_load_explicit(&gSLSOk, memory_order_acquire)) {
        if (!sdInitSkyLight()) return NULL;
    }
    uint64_t w = wid;
    CGImageRef img = NULL;
    if (gSLSCapture && gSLSCid) {
        const uint32_t opts = sdMacOSSLSWindowCaptureOptions();
        gSLSCapture(gSLSCid, &w, true, opts, &img, bounds);
    }
    return img;
}

void sdSLSOrderWindow(uint32_t wid, int32_t mode, uint32_t relativeToWid) {
    if (!atomic_load_explicit(&gSLSOk, memory_order_acquire)) return;
    if (gSLSOrderWindow && gSLSCid && wid > 0) {
        gSLSOrderWindow(gSLSCid, wid, mode, relativeToWid);
    }
}

int32_t sdSLSGetWindowSharingState(uint32_t wid, int32_t *outState) {
    if (!atomic_load_explicit(&gSLSOk, memory_order_acquire)) return -1;
    if (!gSLSGetSharingState || !gSLSCid || !outState) return -1;
    return gSLSGetSharingState(gSLSCid, wid, outState);
}

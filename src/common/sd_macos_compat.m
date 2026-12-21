// sd_macos_compat.m — Centralized macOS version detection & compatibility policy registry

#import "sd_macos_compat.h"
#import <Foundation/Foundation.h>
#include <stdio.h>

static SDMacOSVersion gCachedVersion = {0, 0, 0};
static char gCompatSummary[160] = {0};

static void sdInitMacOSCompatOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSOperatingSystemVersion v = [NSProcessInfo processInfo].operatingSystemVersion;
        gCachedVersion.major = (int32_t)v.majorVersion;
        gCachedVersion.minor = (int32_t)v.minorVersion;
        gCachedVersion.patch = (int32_t)v.patchVersion;

        uint32_t slsOpts = sdMacOSSLSWindowCaptureOptions();
        bool excludeSysDef = sdMacOSExcludeSystemDefinedFromAnnotatedTap();
        snprintf(gCompatSummary, sizeof(gCompatSummary),
                 "macOS %d.%d.%d (slsCaptureOpts=0x%x, sysDefSessionTap=%d)",
                 gCachedVersion.major, gCachedVersion.minor, gCachedVersion.patch,
                 slsOpts, excludeSysDef ? 1 : 0);
    });
}

SDMacOSVersion sdMacOSRuntimeVersion(void) {
    sdInitMacOSCompatOnce();
    return gCachedVersion;
}

bool sdMacOSIsAtLeast(int32_t major, int32_t minor) {
    SDMacOSVersion v = sdMacOSRuntimeVersion();
    if (v.major != major) return v.major > major;
    return v.minor >= minor;
}

uint32_t sdMacOSSLSWindowCaptureOptions(void) {
    // macOS 15.0+ (verified on 15.8 & 26.x): 0x4 alone produces transparent/empty frames;
    // adding bit 0 (0x5) restores full pixel capture for sharingType=none windows.
    // macOS 13/14 keep 0x4.
    if (@available(macOS 15.0, *)) {
        return 0x5;
    }
    return 0x4;
}

bool sdMacOSExcludeSystemDefinedFromAnnotatedTap(void) {
    // Applies across supported macOS 13+ (explicitly verified on macOS 15 & 26.5.1):
    // never block built-in volume/brightness media keys.
    return true;
}

const char *sdMacOSCompatSummary(void) {
    sdInitMacOSCompatOnce();
    return gCompatSummary;
}

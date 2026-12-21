// sd_macos_compat.h — Centralized macOS version detection & compatibility policy registry
//
// All OS-version-specific behavior differences MUST live here (never scattered ad-hoc across
// engine files) and be documented in docs/COMPATIBILITY.md.

#ifndef SD_MACOS_COMPAT_H
#define SD_MACOS_COMPAT_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int32_t major;
    int32_t minor;
    int32_t patch;
} SDMacOSVersion;

// Returns the cached runtime macOS version (e.g. 15.8.0, 26.5.1).
SDMacOSVersion sdMacOSRuntimeVersion(void);

// True if runtime macOS >= major.minor.0.
bool sdMacOSIsAtLeast(int32_t major, int32_t minor);

// SkyLight SLSCaptureWindowsContentsToRectWithOptions flags:
//   - macOS 13.x / 14.x: 0x4
//   - macOS 15.0+ (verified on 15.8 / 26.x): 0x5 (0x4 alone returns empty/transparent images)
uint32_t sdMacOSSLSWindowCaptureOptions(void);

// EventTap SystemDefined (type 14) policy:
//   Active kCGAnnotatedSessionEventTap subscriptions on kCGEventSystemDefined can block macOS
//   volume & brightness keys even when returning the original event unmodified. Exclude type 14
//   from the annotated tap and normalize synthetic SystemDefined events at the Session tap instead.
bool sdMacOSExcludeSystemDefinedFromAnnotatedTap(void);

// Human-readable one-line summary for startup diagnostics.
const char *sdMacOSCompatSummary(void);

#ifdef __cplusplus
}
#endif

#endif // SD_MACOS_COMPAT_H

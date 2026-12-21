// sd_human_mouse.h — Zero-allocation humanized mouse trajectory generator
//
// Generates natural wrist-arc cubic Bézier trajectories with Flash-Hogan minimum-jerk
// velocity profiles, Fitts's Law duration, 125-155 Hz variable cadence, correlated AR(1)
// physiological micro-jitter (tapering to 0 at endpoints), and probabilistic overshoot
// with a curved corrective pullback.

#ifndef SD_HUMAN_MOUSE_H
#define SD_HUMAN_MOUSE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SD_HUMAN_MAX_STEPS 48

typedef struct {
    double   x;
    double   y;
    uint32_t delayUsec; // Randomized inter-step interval before next waypoint
} SDHumanWaypoint;

typedef struct {
    SDHumanWaypoint pts[SD_HUMAN_MAX_STEPS];
    int             count;            // 0 means skip trajectory (e.g. dist <= 4px double-click)
    bool            hasOvershoot;     // true when trajectory includes overshoot + pullback
    double          overshootX;
    double          overshootY;
    double          overshootDistPx;  // distance of overshoot apex past target
    uint32_t        totalDurationMs;  // approximate planned duration
} SDHumanPath;

// Generate a humanized trajectory using cryptographic system entropy (arc4random_buf).
void sdHumanMouseBuildPath(double sx, double sy, double tx, double ty, SDHumanPath *out);

// Deterministic variant for reproducible unit & statistical testing (seed != 0).
void sdHumanMouseBuildPathSeeded(double sx, double sy, double tx, double ty,
                                 uint64_t seed, SDHumanPath *out);

// Natural randomized click dwell (mouse-down -> mouse-up) in microseconds (18ms..36ms).
uint32_t sdHumanMouseClickDwellUsec(void);

#ifdef __cplusplus
}
#endif

#endif // SD_HUMAN_MOUSE_H

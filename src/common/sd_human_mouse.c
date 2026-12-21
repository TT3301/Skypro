// sd_human_mouse.c — Humanized mouse trajectory generator (Bézier + AR(1) tremor + overshoot)

#include "sd_human_mouse.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

// Fast splitmix64/xorshift64* PRNG (stack-local, zero global lock)
typedef struct {
    uint64_t s;
} SDRng;

static uint64_t rngNextU64(SDRng *r) {
    uint64_t x = r->s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    r->s = x;
    return x * 2685821657736338717ULL;
}

// Uniform double in [0, 1)
static double rngUnit(SDRng *r) {
    return (double)(rngNextU64(r) >> 11) * (1.0 / 9007199254740992.0);
}

// Uniform double in [lo, hi]
static double rngRange(SDRng *r, double lo, double hi) {
    return lo + (hi - lo) * rngUnit(r);
}

// Approximate standard normal via Irwin-Hall (sum of 4 uniforms - 2, range [-2, 2], sigma ~ 0.58)
static double rngBell(SDRng *r) {
    return (rngUnit(r) + rngUnit(r) + rngUnit(r) + rngUnit(r)) - 2.0;
}

static double clampD(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

// Flash & Hogan (1985) minimum-jerk S-curve: 10u^3 - 15u^4 + 6u^5
static double minJerk(double u) {
    double u2 = u * u;
    double u3 = u2 * u;
    return u3 * (10.0 + u * (-15.0 + 6.0 * u));
}

// Cubic Bézier evaluation at parameter s in [0, 1]
static void evalCubicBezier(double x0, double y0,
                            double x1, double y1,
                            double x2, double y2,
                            double x3, double y3,
                            double s,
                            double *ox, double *oy) {
    double u = 1.0 - s;
    double u2 = u * u;
    double u3 = u2 * u;
    double s2 = s * s;
    double s3 = s2 * s;
    *ox = u3 * x0 + 3.0 * u2 * s * x1 + 3.0 * u * s2 * x2 + s3 * x3;
    *oy = u3 * y0 + 3.0 * u2 * s * y1 + 3.0 * u * s2 * y2 + s3 * y3;
}

void sdHumanMouseBuildPathSeeded(double sx, double sy, double tx, double ty,
                                 uint64_t seed, SDHumanPath *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));

    double dx = tx - sx;
    double dy = ty - sy;
    double dist = hypot(dx, dy);

    // Double-clicks / tiny <= 4px refinements: zero trajectory delay so clickCount=2 stays native.
    if (!isfinite(dist) || dist <= 4.0) {
        out->count = 0;
        return;
    }

    SDRng rng;
    rng.s = (seed != 0) ? seed : 0x9E3779B97F4A7C15ULL;
    // Warm up PRNG state
    (void)rngNextU64(&rng);
    (void)rngNextU64(&rng);

    // Unit chord vector & perpendicular normal
    double ux = dx / dist;
    double uy = dy / dist;
    double nx = -uy;
    double ny = ux;

    // Fitts's Law duration: snappy for AI Computer Use, clearly human in velocity & timing profiles
    double baseMs;
    if (dist <= 40.0) {
        baseMs = 34.0 + 0.65 * dist; // ~37..60 ms
    } else {
        baseMs = 52.0 + 40.0 * log2(1.0 + dist / 35.0); // ~100..220 ms
    }
    double totalMs = clampD(baseMs * rngRange(&rng, 0.86, 1.16), 34.0, 230.0);

    // Choose total steps around ~125-150 Hz mouse polling cadence (~6.5-8.5 ms/step)
    double meanStepMs = rngRange(&rng, 6.4, 8.2);
    int totalSteps = (int)lround(totalMs / meanStepMs);
    if (dist <= 40.0) {
        if (totalSteps < 5) totalSteps = 5;
        if (totalSteps > 9) totalSteps = 9;
    } else {
        if (totalSteps < 9) totalSteps = 9;
        if (totalSteps > SD_HUMAN_MAX_STEPS - 2) totalSteps = SD_HUMAN_MAX_STEPS - 2;
    }

    // Decide probabilistic overshoot on medium/long moves (>= 75 px, ~62% probability)
    bool doOvershoot = (dist >= 75.0) && (rngUnit(&rng) < 0.62);
    int mainSteps = totalSteps;
    int corrSteps = 0;
    double apexX = tx;
    double apexY = ty;

    if (doOvershoot) {
        corrSteps = (int)lround(totalSteps * rngRange(&rng, 0.22, 0.30));
        if (corrSteps < 3) corrSteps = 3;
        if (corrSteps > 8) corrSteps = 8;
        mainSteps = totalSteps - corrSteps;
        if (mainSteps < 7) mainSteps = 7;
        totalSteps = mainSteps + corrSteps;
        if (totalSteps > SD_HUMAN_MAX_STEPS) {
            mainSteps = SD_HUMAN_MAX_STEPS - corrSteps;
            totalSteps = SD_HUMAN_MAX_STEPS;
        }

        // Overshoot past target along approach direction + subtle lateral drift
        double overAlong = clampD(dist * rngRange(&rng, 0.028, 0.072), 4.5, 18.0);
        double overSide  = rngBell(&rng) * clampD(overAlong * 0.32, 1.2, 5.2);
        apexX = tx + ux * overAlong + nx * overSide;
        apexY = ty + uy * overAlong + ny * overSide;

        out->hasOvershoot    = true;
        out->overshootX      = apexX;
        out->overshootY      = apexY;
        out->overshootDistPx = hypot(apexX - tx, apexY - ty);
    }

    // Main cubic Bézier control points (natural asymmetrical wrist arc)
    double sideSign = (rngUnit(&rng) < 0.5) ? 1.0 : -1.0;
    double bowFrac  = (dist <= 40.0) ? rngRange(&rng, 0.03, 0.10) : rngRange(&rng, 0.05, 0.15);
    double bowMag   = clampD(dist * bowFrac, 1.2, 72.0) * sideSign;
    double t1       = rngRange(&rng, 0.24, 0.38);
    double t2       = rngRange(&rng, 0.62, 0.82);
    double bow2     = bowMag * rngRange(&rng, 0.40, 1.15);

    double mainDx = apexX - sx;
    double mainDy = apexY - sy;
    double c1x = sx + mainDx * t1 + nx * bowMag;
    double c1y = sy + mainDy * t1 + ny * bowMag;
    double c2x = sx + mainDx * t2 + nx * bow2;
    double c2y = sy + mainDy * t2 + ny * bow2;

    // Slight velocity asymmetry exponent
    double gamma = rngRange(&rng, 0.86, 1.14);

    // Correlated AR(1) physiological hand micro-jitter (smooth tremor, NOT jagged white noise)
    double jx = 0.0, jy = 0.0;
    double jitterAmp = clampD(0.55 + dist * 0.0022, 0.55, 1.85);
    uint64_t totalDelayUsec = 0;
    int idx = 0;

    // Phase 1: Main arc (start -> apex [either target or overshoot point])
    for (int i = 1; i <= mainSteps; i++) {
        double p = (double)i / (double)mainSteps;
        double warped = pow(p, gamma);
        double s = minJerk(warped);

        double bx, by;
        evalCubicBezier(sx, sy, c1x, c1y, c2x, c2y, apexX, apexY, s, &bx, &by);

        // Smooth tremor envelope: 0 at start & 0 at exact target (tiny residual allowed at overshoot apex)
        double env = sin(M_PI * p);
        jx = 0.62 * jx + rngBell(&rng) * jitterAmp;
        jy = 0.62 * jy + rngBell(&rng) * jitterAmp;
        double px = bx + jx * env;
        double py = by + jy * env;

        if (i == mainSteps && !doOvershoot) {
            px = tx;
            py = ty;
        }

        // Slightly slower cadence near deceleration tail (natural human settling)
        double cadenceWeight = (p > 0.78) ? rngRange(&rng, 1.02, 1.24) : rngRange(&rng, 0.78, 1.18);
        uint32_t stepUsec = (uint32_t)clampD(meanStepMs * 1000.0 * cadenceWeight, 4200.0, 14500.0);

        out->pts[idx].x = px;
        out->pts[idx].y = py;
        out->pts[idx].delayUsec = stepUsec;
        totalDelayUsec += stepUsec;
        idx++;
    }

    // Phase 2: Curved corrective pullback (overshoot apex -> exact target)
    if (doOvershoot) {
        double cdx = tx - apexX;
        double cdy = ty - apexY;
        double cdist = hypot(cdx, cdy);
        double cnx = (cdist > 0.1) ? (-cdy / cdist) : nx;
        double cny = (cdist > 0.1) ? ( cdx / cdist) : ny;
        // Gentle corrective hook arc continuing natural wrist curvature
        double hookBow = clampD(cdist * rngRange(&rng, 0.12, 0.28), 0.8, 4.5) * sideSign;
        double q1x = apexX + cdx * 0.35 + cnx * hookBow;
        double q1y = apexY + cdy * 0.35 + cny * hookBow;
        double q2x = apexX + cdx * 0.72 + cnx * (hookBow * 0.45);
        double q2y = apexY + cdy * 0.72 + cny * (hookBow * 0.45);

        for (int i = 1; i <= corrSteps; i++) {
            double p = (double)i / (double)corrSteps;
            // Ease-out deceleration into exact landing point
            double s = 1.0 - pow(1.0 - p, 2.2);

            double bx, by;
            evalCubicBezier(apexX, apexY, q1x, q1y, q2x, q2y, tx, ty, s, &bx, &by);

            double env = sin(M_PI * p) * 0.55;
            jx = 0.58 * jx + rngBell(&rng) * (jitterAmp * 0.55);
            jy = 0.58 * jy + rngBell(&rng) * (jitterAmp * 0.55);

            double px = (i == corrSteps) ? tx : (bx + jx * env);
            double py = (i == corrSteps) ? ty : (by + jy * env);

            uint32_t stepUsec = (uint32_t)clampD(meanStepMs * 1000.0 * rngRange(&rng, 0.85, 1.25), 4800.0, 14500.0);
            out->pts[idx].x = px;
            out->pts[idx].y = py;
            out->pts[idx].delayUsec = stepUsec;
            totalDelayUsec += stepUsec;
            idx++;
        }
    }

    // Guarantee exact landing point on the final waypoint
    if (idx > 0) {
        if (totalDelayUsec >= out->pts[idx - 1].delayUsec) {
            totalDelayUsec -= out->pts[idx - 1].delayUsec;
        }
        out->pts[idx - 1].x = tx;
        out->pts[idx - 1].y = ty;
        out->pts[idx - 1].delayUsec = 0;
    }

    out->count = idx;
    out->totalDurationMs = (uint32_t)((totalDelayUsec + 500ULL) / 1000ULL);
}

void sdHumanMouseBuildPath(double sx, double sy, double tx, double ty, SDHumanPath *out) {
    uint64_t seed = 0;
    arc4random_buf(&seed, sizeof(seed));
    if (seed == 0) seed = 0x517CC1B727220A95ULL;
    sdHumanMouseBuildPathSeeded(sx, sy, tx, ty, seed, out);
}

uint32_t sdHumanMouseClickDwellUsec(void) {
    uint32_t r = arc4random_uniform(18001); // 0..18000 us
    return 18000U + r; // 18ms .. 36ms natural human click press dwell
}

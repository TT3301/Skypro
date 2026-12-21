// test_human_mouse.c — Deterministic biomechanical & statistical verification of sd_human_mouse

#include "sd_human_mouse.h"

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdint.h>

static double perpDistToSegmentLine(double sx, double sy, double tx, double ty, double px, double py) {
    double dx = tx - sx, dy = ty - sy;
    double len = hypot(dx, dy);
    if (len < 1e-9) return hypot(px - sx, py - sy);
    return ((px - sx) * (-dy) + (py - sy) * dx) / len;
}

static double projAlongChord(double sx, double sy, double tx, double ty, double px, double py) {
    double dx = tx - sx, dy = ty - sy;
    double len = hypot(dx, dy);
    if (len < 1e-9) return 0.0;
    return ((px - sx) * dx + (py - sy) * dy) / len;
}

int main(void) {
    // 1) Double-click / micro-distance bypass (dist <= 4px -> count == 0)
    SDHumanPath p;
    sdHumanMouseBuildPathSeeded(300.0, 400.0, 300.0, 400.0, 1, &p);
    assert(p.count == 0);
    sdHumanMouseBuildPathSeeded(300.0, 400.0, 302.5, 402.0, 2, &p);
    assert(p.count == 0);
    printf("[PASS] Test 1: Double-click <= 4px zero-delay bypass\n");

    // 2) Short move (22px): smooth arc, no overshoot, exact endpoint
    for (uint64_t seed = 10; seed < 60; seed++) {
        sdHumanMouseBuildPathSeeded(200.0, 200.0, 222.0, 204.0, seed, &p);
        assert(p.count >= 5 && p.count <= 9);
        assert(!p.hasOvershoot);
        assert(fabs(p.pts[p.count - 1].x - 222.0) < 1e-6);
        assert(fabs(p.pts[p.count - 1].y - 204.0) < 1e-6);
    }
    printf("[PASS] Test 2: Short move (22px) smooth no-overshoot & exact endpoint\n");

    // 3) Statistical audit over 500 medium/long trajectories (450px diagonal)
    int overshootCount = 0;
    int curvedCount = 0;
    int posArcCount = 0;
    int negArcCount = 0;
    int jitteredCadenceCount = 0;

    const double sx = 120.0, sy = 150.0, tx = 510.0, ty = 375.0;
    const double chord = hypot(tx - sx, ty - sy); // ~450.3 px

    for (uint64_t seed = 1000; seed < 1500; seed++) {
        sdHumanMouseBuildPathSeeded(sx, sy, tx, ty, seed, &p);
        assert(p.count >= 9 && p.count <= SD_HUMAN_MAX_STEPS);
        assert(p.totalDurationMs >= 50 && p.totalDurationMs <= 280);
        // Exact landing point guaranteed
        assert(fabs(p.pts[p.count - 1].x - tx) < 1e-6);
        assert(fabs(p.pts[p.count - 1].y - ty) < 1e-6);

        double maxAbsPerp = 0.0;
        double signedPeakPerp = 0.0;
        double maxProj = -1e9;
        uint32_t minD = 0xFFFFFFFFU, maxD = 0;

        for (int i = 0; i < p.count; i++) {
            assert(isfinite(p.pts[i].x) && isfinite(p.pts[i].y));
            double perp = perpDistToSegmentLine(sx, sy, tx, ty, p.pts[i].x, p.pts[i].y);
            if (fabs(perp) > maxAbsPerp) {
                maxAbsPerp = fabs(perp);
                signedPeakPerp = perp;
            }
            double proj = projAlongChord(sx, sy, tx, ty, p.pts[i].x, p.pts[i].y);
            if (proj > maxProj) maxProj = proj;

            if (i < p.count - 1) {
                uint32_t d = p.pts[i].delayUsec;
                assert(d >= 4200 && d <= 14500);
                if (d < minD) minD = d;
                if (d > maxD) maxD = d;
            }
        }

        if (maxAbsPerp > 6.0) curvedCount++;
        if (signedPeakPerp > 0.0) posArcCount++; else negArcCount++;
        if (maxD - minD >= 500) jitteredCadenceCount++;

        if (p.hasOvershoot) {
            overshootCount++;
            // Must actually overshoot past target chord and then pull back to exact target
            assert(maxProj > chord + 3.5);
            assert(p.overshootDistPx >= 4.0 && p.overshootDistPx <= 22.0);
        }
    }

    assert(curvedCount >= 470);
    assert(posArcCount >= 180 && negArcCount >= 180);
    assert(overshootCount >= 240 && overshootCount <= 370); // ~62% of 500
    assert(jitteredCadenceCount >= 490);
    printf("[PASS] Test 3: 500 long trajectories (curved=%d/500, arc+/-=%d/%d, overshoot=%d/500, variableCadence=%d/500)\n",
           curvedCount, posArcCount, negArcCount, overshootCount, jitteredCadenceCount);

    // 4) Randomized click dwell range [18ms, 36ms] with real spread
    uint32_t minDw = 0xFFFFFFFFU, maxDw = 0;
    for (int i = 0; i < 200; i++) {
        uint32_t dw = sdHumanMouseClickDwellUsec();
        assert(dw >= 18000U && dw <= 36000U);
        if (dw < minDw) minDw = dw;
        if (dw > maxDw) maxDw = dw;
    }
    assert(maxDw - minDw >= 8000U);
    printf("[PASS] Test 4: Humanized click dwell range [%u..%u us]\n", minDw, maxDw);
    printf("ALL HUMANIZED MOUSE TRAJECTORY TESTS PASSED!\n");
    return 0;
}

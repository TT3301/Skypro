// sd_cursor_step.h — Pure display-safe 1-px micro-step selector for VHID MouseMoved delivery

#ifndef SD_CURSOR_STEP_H
#define SD_CURSOR_STEP_H

#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdint.h>

// Choose a 1-count HID delta (outStepX, outStepY) so that pre-positioning at
// (tx - outStepX, ty - outStepY) stays strictly inside `bounds`, allowing a
// single real Kernel Virtual HID pointing report to land cleanly on (tx, ty)
// even at display corners, edges, and negative multi-monitor coordinates.
static inline void sdChooseMicroStepInBounds(double tx, double ty,
                                             double curX, double curY,
                                             CGRect bounds,
                                             int8_t *outStepX, int8_t *outStepY) {
    int8_t sx = 0, sy = 0;
    double dx = tx - curX;
    double dy = ty - curY;
    if (hypot(dx, dy) > 1.5) {
        if (fabs(dx) >= fabs(dy)) {
            sx = (dx >= 0.0) ? 1 : -1;
        } else {
            sy = (dy >= 0.0) ? 1 : -1;
        }
    } else {
        sx = 1;
    }

    if (bounds.size.width >= 2.0 && bounds.size.height >= 2.0) {
        const int8_t cand[4][2] = {
            { sx, sy },
            { (int8_t)(-sx), (int8_t)(-sy) },
            { sy, sx },
            { (int8_t)(-sy), (int8_t)(-sx) },
        };
        for (int i = 0; i < 4; i++) {
            double px = tx - (double)cand[i][0];
            double py = ty - (double)cand[i][1];
            if (px >= bounds.origin.x && px < bounds.origin.x + bounds.size.width &&
                py >= bounds.origin.y && py < bounds.origin.y + bounds.size.height) {
                sx = cand[i][0];
                sy = cand[i][1];
                break;
            }
        }
    } else if (tx <= 1.0 && sx > 0) {
        sx = -1;
    }

    if (outStepX) *outStepX = sx;
    if (outStepY) *outStepY = sy;
}

#endif // SD_CURSOR_STEP_H

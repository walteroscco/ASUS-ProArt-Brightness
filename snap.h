// Chooses where a dragged widget should land: lined up with its neighbors, never on top of them.
#include <math.h>
#include <stdbool.h>
#define SNAP_GAP 16.0    // space macOS leaves between widgets
#define SNAP_PULL 28.0   // how close an edge must be before it lines up
#define SNAP_MAX 32
#define SNAP_CELL 180.0   // a small widget plus its gap: every widget starts on a multiple of this
#define SNAP_NEAR 200.0   // closer than this to another widget, use the grid
typedef struct { double x, y, w, h; } SnapBox;

static inline bool snap_clear(SnapBox a, const SnapBox *others, int count, double gap) {
    for (int i = 0; i < count; i++)
        if (a.x < others[i].x + others[i].w + gap && others[i].x < a.x + a.w + gap &&
            a.y < others[i].y + others[i].h + gap && others[i].y < a.y + a.h + gap) return false;
    return true;
}

// Distance from a to the nearest grid line through b.
static inline double snap_off(double a, double b) { return a - b - SNAP_CELL * round((a - b) / SNAP_CELL); }

// Near other widgets, only spots on the grid that most of them share are used, so one widget that is
// out of line cannot pull this one out of line too.
static bool snap_grid(SnapBox dropped, const SnapBox *others, int count, SnapBox screen, SnapBox *result) {
    int anchor = -1, most = 0;
    double nearest = INFINITY;
    bool close = false;
    for (int i = 0; i < count; i++) {
        SnapBox o = others[i];
        double dx = fmax(0, fmax(o.x - dropped.x - dropped.w, dropped.x - o.x - o.w));
        double dy = fmax(0, fmax(o.y - dropped.y - dropped.h, dropped.y - o.y - o.h));
        double away = hypot(dx, dy);
        if (away < SNAP_NEAR) close = true;
        int sharing = 0;
        for (int j = 0; j < count; j++)
            // Tops are compared, because heights of 164 and 344 both keep them on the grid.
            if (fabs(snap_off(others[j].x, o.x)) < 3 && fabs(snap_off(others[j].y + others[j].h, o.y + o.h)) < 3) sharing++;
        if (sharing > most || (sharing == most && away < nearest)) { anchor = i; most = sharing; nearest = away; }
    }
    if (!close) return false;
    double gridX = others[anchor].x, gridTop = others[anchor].y + others[anchor].h, best = INFINITY;
    int column = (int)round((dropped.x - gridX) / SNAP_CELL), row = (int)round((dropped.y + dropped.h - gridTop) / SNAP_CELL);
    for (int i = column - 4; i <= column + 4; i++) for (int j = row - 4; j <= row + 4; j++) {
        SnapBox spot = { gridX + i * SNAP_CELL, gridTop + j * SNAP_CELL - dropped.h, dropped.w, dropped.h };
        if (spot.x < screen.x - 0.5 || spot.y < screen.y - 0.5 || spot.x + spot.w > screen.x + screen.w + 0.5 ||
            spot.y + spot.h > screen.y + screen.h + 0.5 || !snap_clear(spot, others, count, 6)) continue;
        double dx = spot.x - dropped.x, dy = spot.y - dropped.y, cost = dx * dx + dy * dy;
        if (cost < best) { best = cost; *result = spot; }
    }
    return best < INFINITY;
}

// Returns false, leaving *result as it was dropped, only when the screen has no free spot.
static bool snap_find(SnapBox dropped, const SnapBox *others, int count, SnapBox screen, SnapBox *result) {
    if (count > SNAP_MAX) count = SNAP_MAX;
    if (count > 0 && snap_grid(dropped, others, count, screen, result)) return true;
    double xs[4 * SNAP_MAX + 3], ys[4 * SNAP_MAX + 3];
    int n = 0;
    // The first candidate is "leave this direction alone", kept on the screen.
    const SnapBox original = dropped;
    dropped.x = xs[0] = fmax(screen.x, fmin(dropped.x, screen.x + screen.w - dropped.w));
    dropped.y = ys[0] = fmax(screen.y, fmin(dropped.y, screen.y + screen.h - dropped.h));
    xs[1] = screen.x + SNAP_GAP; xs[2] = screen.x + screen.w - dropped.w - SNAP_GAP;
    ys[1] = screen.y + SNAP_GAP; ys[2] = screen.y + screen.h - dropped.h - SNAP_GAP;
    n = 3;
    for (int i = 0; i < count; i++, n += 4) {
        SnapBox o = others[i];
        xs[n] = o.x; xs[n + 1] = o.x + o.w - dropped.w; xs[n + 2] = o.x + o.w + SNAP_GAP; xs[n + 3] = o.x - SNAP_GAP - dropped.w;
        ys[n] = o.y; ys[n + 1] = o.y + o.h - dropped.h; ys[n + 2] = o.y + o.h + SNAP_GAP; ys[n + 3] = o.y - SNAP_GAP - dropped.h;
    }
    double best = INFINITY;
    *result = original;
    for (int i = 0; i < n; i++) for (int j = 0; j < n; j++) {
        SnapBox spot = { xs[i], ys[j], dropped.w, dropped.h };
        if (spot.x < screen.x - 0.5 || spot.y < screen.y - 0.5 || spot.x + spot.w > screen.x + screen.w + 0.5 ||
            spot.y + spot.h > screen.y + screen.h + 0.5 || !snap_clear(spot, others, count, SNAP_GAP - 1.5)) continue;
        double dx = spot.x - dropped.x, dy = spot.y - dropped.y;
        double cost = dx * dx + dy * dy + (i ? 0 : SNAP_PULL * SNAP_PULL) + (j ? 0 : SNAP_PULL * SNAP_PULL);
        if (i == 1 || i == 2) cost += 50;  // a neighbor's edge wins over the screen's when they nearly agree
        if (j == 1 || j == 2) cost += 50;
        if (cost < best) { best = cost; *result = spot; }
    }
    return best < INFINITY;
}

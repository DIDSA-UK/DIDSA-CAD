// Two sums about circles, in place of two in Kiri's geo/base.js that were copied from a site whose licence is not one for this app.
import { base } from 'kiri/geo/base.js';

/// The circle through three points, with its radius when asked for. Undefined when they are on a line.
export function center2d(a, b, c, rad) {
    const center = base.util.circleCenter(a, b, c);
    if (center && rad) center.r = Math.hypot(center.x - a.x, center.y - a.y);
    return center;
}

/// The middle of a circle of radius r through a and b: of the two there are, the one on the left of the way from a to b when clockwise.
export function center2pr(a, b, r, clockwise) {
    const dx = b.x - a.x, dy = b.y - a.y, half = Math.hypot(dx, dy) / 2;
    // From the middle of the chord, straight away from it.
    const away = Math.sqrt(Math.max(0, r * r - half * half)) / (2 * half) * (clockwise ? 1 : -1);
    return { x: a.x + dx / 2 - dy * away, y: a.y + dy / 2 + dx * away };
}

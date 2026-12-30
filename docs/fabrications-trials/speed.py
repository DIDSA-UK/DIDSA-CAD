"""How fast the backend builds a fabrication: the three speeds of brief A in docs/fabrications-worker-briefs.md. In a running server's container:

    docker compose exec -T cad-backend python - < docs/fabrications-trials/speed.py

Without a server: PYTHONPATH=backend python docs/fabrications-trials/speed.py. Each number is the best of three with nothing remembered."""

import math
import random
import time
from dataclasses import replace

from app.fabrication import build, joints
from app.fabrication.build import build_frame
from app.fabrication.layout import JointChoice
from app.fabrication.placement import MemberLine
from app.fabrication.section_shape import outline

SECTIONS = {
    "SHS 50x3": outline("tube_rect", {"h": 50, "b": 50, "t": 3, "ro": 6, "ri": 3}),
    "CHS 48.3x3": outline("tube_round", {"d": 48.3, "t": 3}),
    "IPE 100": outline("beam", {"h": 100, "b": 55, "tw": 4.1, "tf": 5.7, "r": 7, "slope": 0}),
    "L 50x5": outline("angle", {"h": 50, "b": 50, "t": 5, "r1": 7, "r2": 3.5}),
}
POST = outline("tube_rect", {"h": 60, "b": 60, "t": 3, "ro": 6, "ri": 3})
ROUND_POST = outline("tube_round", {"d": 60.3, "t": 3})  # rails of round tube are coped onto it


def forget():
    for cache in (build._pieces, build._ways, build._distances, joints._settled):
        cache.clear()


def best(work, before=forget):
    times = []
    for _ in range(3):
        before()
        start = time.perf_counter()
        done = work()
        times.append(time.perf_counter() - start)
    return min(times), done


def racks(section, count=20):
    """`count` racks of ten members: two posts and eight rails between them, of ten different pieces in all with those that slope."""
    lines, post = [], ROUND_POST if section.is_round else POST
    for k in range(count):
        z = 1000.0 * k
        at = lambda name, a, b, s=section: lines.append(MemberLine(f"{name}{k}", (*a, z), (*b, z), s, 7.85))
        at("p", (0.0, 0.0), (0.0, 2000.0), post)
        at("q", (900.0, 0.0), (900.0, 2100.0), post)
        for i in range(8):
            at(f"r{i}_", (0.0, 150.0 + 220 * i), (900.0, 150.0 + 220 * i + 12 * i))
    return lines


def corner(section, count=8, seed=1):
    r, ways = random.Random(seed), []
    while len(ways) < count:
        v = [r.gauss(0, 1) for _ in range(3)]
        size = math.hypot(*v)
        v = tuple(c / size for c in v)
        if all(sum(a * b for a, b in zip(v, w)) < math.cos(math.radians(40)) for w in ways):
            ways.append(v)
    return [MemberLine(f"m{i}", (0.0, 0.0, 0.0), tuple(600 * c for c in v), section, 7.85) for i, v in enumerate(ways)]


def main():
    build_frame(racks(SECTIONS["SHS 50x3"], 1))  # the kernel's first use is slower
    print(f"{'':12}{'200 members':>14}{'pieces':>8}{'one joint':>11}{'8 at a corner':>15}")
    for name, section in SECTIONS.items():
        lines = racks(section)
        frame_time, frame = best(lambda: build_frame(lines))
        assert len(frame.members) == 200 and not frame.notes, frame.notes
        pieces = len({id(m.piece) for m in frame.members})
        # One end moves off its post by a gap that no other has: every time one that was not built before.
        ends = ("r3_0:a", "p0:on")

        def other(turn=iter(range(1, 99))):
            return build_frame(lines, [JointChoice(ends, "cope" if section.is_round else "flat", gap=0.5 * next(turn))])

        joint_time, _ = best(other, before=lambda: None)
        eight = corner(section)
        choice = [JointChoice(tuple(f"{m.id}:a" for m in eight), "through")]
        corner_time, done = best(lambda: build_frame(eight, choice))
        assert len(done.members) == 8
        print(f"{name:12}{frame_time:12.2f} s{pieces:8}{joint_time:9.2f} s{corner_time:13.2f} s", flush=True)


main()

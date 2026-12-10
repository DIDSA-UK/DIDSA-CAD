import math
from abc import ABC, abstractmethod
from dataclasses import dataclass, field
from typing import Literal, Protocol

from app.sketch.dimension_geometry import angle_between_degrees, arc_length, horizontal_angle_rays, point_circle_distance, circle_circle_distance, line_circle_distance


class SolverBuilder(Protocol):
    """What a Constraint needs from the solver-integration layer (solver.py)
    to express itself in py-slvs terms.

    Constraint subtypes call back into this rather than importing py_slvs
    directly, so this module stays a plain domain model with no solver
    library dependency - mirroring how models.py stays free of OCCT/FastAPI
    specifics.
    """

    def point2d(self, point_id: str) -> int:
        """Return the py-slvs entity handle for a Sketch Point, creating it
        (from that Point's current x/y as the initial guess) on first use."""
        ...

    def ephemeral_point2d(self, seed_from_point_id: str) -> int:
        """Return a fresh py-slvs point handle, seeded at seed_from_point_id's
        own current (x, y) as its initial guess - purely solver-internal
        auxiliary geometry with no meaning of its own, scoped to this one
        solve call only. Unlike point2d, never persisted to any Sketch
        Point and never written back after solving - a fresh one is created
        every solve, the same "rebuilt fresh every call, nothing persistent"
        convention line_segment/cubic already follow for virtual geometry,
        just for a Point rather than a Line/Cubic entity.
        PointOnEllipseConstraint's own trammel construction (see its own
        doc comment) is the first, and so far only, user - its two
        auxiliary "trammel" points have no independent existence a user
        could ever select or drag, so giving them a real, persisted Sketch
        Point id (with all the deletion-cascade/hiding/serialization
        machinery that would require) would be pure overhead for something
        nothing else ever needs to reference."""
        ...

    def distance(self, point_a_handle: int, point_b_handle: int, value: float) -> int:
        """Add a distance constraint between two py-slvs point handles,
        returning the resulting py-slvs constraint handle."""
        ...

    def horizontal_distance(self, point_a_id: str, point_b_id: str, value: float) -> int:
        """Pin only the X (workplane U) separation between two Points to
        `value` (a non-negative magnitude), leaving their Y separation
        free. Takes Point ids rather than already-resolved handles (unlike
        `distance` above) because the underlying py-slvs primitive is
        sign-sensitive - see solver.py's `_PySlvsBuilder.horizontal_
        distance` for why the sign is chosen from each Point's *current*
        position rather than being a fixed convention."""
        ...

    def vertical_distance(self, point_a_id: str, point_b_id: str, value: float) -> int:
        """Same as `horizontal_distance`, but pins the Y (workplane V)
        separation instead, leaving X free."""
        ...

    def vertical(self, point_a_handle: int, point_b_handle: int) -> int:
        """Add a py-slvs constraint forcing two point handles to share the
        same X (workplane U) coordinate, returning the resulting py-slvs
        constraint handle."""
        ...

    def horizontal(self, point_a_handle: int, point_b_handle: int) -> int:
        """Same as `vertical`, but for the Y (workplane V) coordinate."""
        ...

    def line_segment(self, point_a_handle: int, point_b_handle: int) -> int:
        """Return a py-slvs line-segment entity handle spanning two point
        handles, creating it on first use. Needed by AngleConstraint, whose
        underlying py-slvs primitive (addAngle) takes line entities rather
        than points directly."""
        ...

    def angle(
        self,
        line_a_handle: int,
        line_b_handle: int,
        degrees: float,
        line_a_start_id: str,
        line_a_end_id: str,
        line_b_start_id: str,
        line_b_end_id: str,
        quadrant: int | None = None,
    ) -> int:
        """Add a py-slvs angle constraint between two line-segment entity
        handles (target angle in degrees), returning the resulting py-slvs
        constraint handle. Also takes each Line's endpoint Point ids (unlike
        every other handle-only method here) because py-slvs's addAngle has
        a `supplement` flag choosing between an angle and its supplement
        (180 - degrees) - a genuine, confirmed-by-experiment ambiguity
        distinct from the ordinary +/- mirror-root case (which Newton's
        method already resolves correctly from any seed on its own, see
        solver.py's `_PySlvsBuilder.angle`). The Point ids let the
        implementation pick whichever of the two matches the Lines'
        *current* live angle, the same "preserve what's already true rather
        than snap to an arbitrary convention" principle `_project_distance`
        already uses for horizontal_distance/vertical_distance."""
        ...

    def coincident(self, point_a_handle: int, point_b_handle: int) -> int:
        """Add a py-slvs constraint forcing two point handles to the same
        position, returning the resulting py-slvs constraint handle."""
        ...

    def parallel(self, line_a_handle: int, line_b_handle: int) -> int:
        """Add a py-slvs constraint forcing two line-segment entity handles
        to be parallel, returning the resulting py-slvs constraint handle."""
        ...

    def perpendicular(self, line_a_handle: int, line_b_handle: int) -> int:
        """Add a py-slvs constraint forcing two line-segment entity handles
        to be perpendicular, returning the resulting py-slvs constraint
        handle."""
        ...

    def equal_length(self, line_a_handle: int, line_b_handle: int) -> int:
        """Add a py-slvs constraint forcing two line-segment entity handles
        to share the same length, returning the resulting py-slvs constraint
        handle."""
        ...

    def equal_length_point_line_distance(
        self, point_handle: int, radius_line_handle: int, tangent_line_handle: int
    ) -> int:
        """Add a py-slvs constraint (addEqualLengthPointLineDistance,
        SLVS_C_EQ_LEN_PT_LINE_D) forcing `radius_line_handle`'s own length to
        equal the perpendicular distance from `point_handle` to
        `tangent_line_handle`, returning the resulting py-slvs constraint
        handle. Verified empirically against the installed py-slvs (no
        usable documentation exists for this primitive in the upstream
        SolveSpace header either): a virtual centre-to-rim line segment
        (length = radius) and a free line, constrained this way with
        `point_handle` = that same centre point, converged to the free line
        sitting exactly at perpendicular distance = radius from centre -
        i.e. genuine circle/arc-to-line tangency, expressed with zero new
        py-slvs entity types (no arc-of-circle entity needed - see
        TangentConstraint's own doc comment for why that path was avoided)."""
        ...

    def point_on_line(self, point_handle: int, line_handle: int) -> int:
        """Add a py-slvs constraint forcing a point handle onto a
        line-segment entity handle (the point may lie anywhere along the
        line, not just between its endpoints), returning the resulting
        py-slvs constraint handle. CollinearConstraint calls this twice
        (once per endpoint of the second Line) since py-slvs has no single
        "two lines collinear" primitive - constraining both of one line's
        endpoints onto the other line is the standard SolveSpace
        equivalent."""
        ...

    def point_line_distance(self, point_handle: int, line_handle: int, value: float) -> int:
        """Add a py-slvs constraint pinning the perpendicular distance from
        a point handle to a line-segment entity handle (py-slvs's
        addPointLineDistance - the SLVS_C_PT_LINE_DISTANCE primitive),
        returning the resulting py-slvs constraint handle. LineDistanceConstraint
        uses this - rather than DistanceConstraint's addPointsDistance
        between two materialized midpoint Points - so a line-to-line
        dimension moves the lines themselves and creates no new Points."""
        ...

    def at_midpoint(self, point_handle: int, line_handle: int) -> int:
        """Add a py-slvs constraint pinning a point handle to the geometric
        midpoint of a line-segment entity handle (py-slvs's addMidPoint -
        the SLVS_C_AT_MIDPOINT primitive), returning the resulting py-slvs
        constraint handle. AtMidpointConstraint uses this in place of the
        Stage 21 PointLineDistanceConstraint+DistanceConstraint pair, since
        py-slvs has a native primitive for this exact relationship."""
        ...

    def cubic(
        self, p0_handle: int, p1_handle: int, p2_handle: int, p3_handle: int
    ) -> int:
        """Return a py-slvs cubic Bezier curve entity handle (py-slvs's
        addCubic, SLVS_E_CUBIC) spanning 4 point handles - `p0`/`p3` are the
        curve's own on-curve endpoints, `p1`/`p2` the two control handles
        (standard cubic Bezier convention, confirmed against the installed
        py-slvs by direct empirical test - see SplineTangentConstraint's
        own doc comment). Creating it (rather than skipping straight to
        plain Point/DistanceConstraint decomposition, as every other curved
        entity in this codebase does) is a deliberate choice for Spline
        specifically: py-slvs has no equivalent of "these 4 points trace a
        smooth curve" expressible any other way, and Spline's whole point
        is the tangent-continuity SplineTangentConstraint below builds on
        top of this."""
        ...

    def curves_tangent(
        self, at_end1: bool, at_end2: bool, curve1_handle: int, curve2_handle: int
    ) -> int:
        """Add a py-slvs constraint (addCurvesTangent, SLVS_C_CURVE_CURVE_
        TANGENT) forcing curve1's tangent direction at one of its own ends
        to match curve2's tangent direction at one of its own ends,
        returning the resulting py-slvs constraint handle. `at_end1`/
        `at_end2` select *which* end of each curve - True for a curve's own
        end (its 4th/`p3` point), False for its own start (`p0`) - verified
        empirically against the installed py-slvs (no usable documentation
        exists for these two booleans in the wrapped C library's docs): a
        two-segment test cubic chain sharing an endpoint, with mismatched
        initial control-handle directions, converged to a perfectly
        tangent-continuous join (measured tangent-direction dot product of
        1.0000) only with `at_end1=True, at_end2=False` - i.e. "curve1's
        end meets curve2's start" - every other boolean combination left a
        visible kink (dot product well under 1). SplineTangentConstraint
        always calls this with the earlier segment as curve1 (at its own
        end) and the later segment as curve2 (at its own start), matching
        that verified combination."""
        ...

    def arc_of_circle(self, center_handle: int, start_handle: int, end_handle: int) -> int:
        """A py-slvs ArcOfCircle entity (counter-clockwise from start to end, the sketch Arc's own convention) on three point handles,
        cached per point triple. The entity itself carries the equation "end on start's circle", so an Arc given one must not also send
        its own end-radius EqualRadiusConstraint (the solver leaves that out, see `solver.arc_entity_replaced_constraint_ids`)."""
        ...

    def horizontal_angle(self, line_start_id: str, line_end_id: str, degrees: float, quadrant: int | None) -> int:
        """Pins the angle between a Line (start to end) and the fixed horizontal reference line of the workplane (`addAngle` against
        `_horizontal_ref_line_handle`), choosing the value or its supplement by the quadrant (see `HorizontalAngleConstraint`) or, with
        none, by whichever is nearer the current shape - the two-line angle's rules."""
        ...

    def point_angle(self, vertex_id: str, point1_id: str, point2_id: str, degrees: float, quadrant: int | None) -> int:
        """Pins the angle at `vertex_id` between the rays to `point1_id` and `point2_id` (`addAngle` between two solver-only line
        segments on those existing Points: no new unknowns), value or supplement by the quadrant or, with none, the nearer one."""
        ...

    def point_circle_distance(self, point_id: str, center_id: str, radius_point_id: str, value: float, side: str) -> int:
        """Pins the nearest ("min") or farthest ("max") distance from a Point to a circle. One solver-only helper point H on the line
        through the Point and the centre (`point_on_line`) at the radius from the centre (`equal_length` with the centre-to-rim
        segment), seeded on the Point's side for "min" and the far side for "max"; then `distance(Point, H) = value`. H's two unknowns
        are taken by its two equations, so the net is the one equation of the value."""
        ...

    def circle_circle_distance(
        self, center1_id: str, radius1_id: str, center2_id: str, radius2_id: str, value: float, side: str
    ) -> int:
        """Pins the gap ("min") or the overall size ("max") of two circles along their centre line: a helper point on each circle on
        that line (as `point_circle_distance`'s, seeded facing the other circle for "min", facing away for "max"), then
        `distance(H1, H2) = value`. Each helper's two unknowns are taken by its two equations."""
        ...

    def line_circle_distance(
        self, line_start_id: str, line_end_id: str, center_id: str, radius_point_id: str, value: float, side: str
    ) -> int:
        """Pins the distance from a Line to a circle's tangent side ("min") or far side ("max"), square to the line. One helper point
        H on the circle where its radius is square to the line (`perpendicular` of centre-to-H with the line, `equal_length` with the
        centre-to-rim segment: two equations for H's two unknowns), seeded towards the line for "min" and away for "max"; then the
        signed `point_line_distance(H, line)` = value on the centre's side of the line."""
        ...

    def equal_line_arc_length(self, arc_handle: int, length: float) -> int:
        """Pins an ArcOfCircle's length to `length` (py-slvs addEqualLineArcLength against a helper line between two points of the
        fixed group, which is never solved, so the helper adds no unknowns)."""
        ...

    def where_dragged(self, point_handle: int) -> int:
        """Add a py-slvs constraint (addWhereDragged, SLVS_C_WHERE_DRAGGED)
        pinning a point handle to whatever (u, v) it was already seeded with
        this solve, returning the resulting py-slvs constraint handle.
        FixedConstraint uses this - confirmed empirically (this codebase's
        installed py-slvs exposes it directly, unlike the native arc/circle
        entities TangentConstraint's own doc comment found unreliable here):
        a SOLVE-group point given only this constraint converges with
        Dof == 0 and stays exactly at its seeded position; paired with a
        further Constraint tying it to a second, free point, the free point
        alone moves to satisfy that tie while the dragged point stays put;
        and a deliberately conflicting pair (e.g. also Coincident with the
        fixed origin at a different position) reports a genuine solve
        failure with *this* constraint's own real handle in `system.Failed`
        - not silent immobility. That last property is what makes this a
        strictly better fit for FixedConstraint than the fixed-group
        placement `origin`/`external_references`/`anchor_point_ids` use
        (see `_PySlvsBuilder.point2d`'s own doc comment): a real py-slvs
        constraint handle needs no special-casing in `_solve_sketch_once`'s
        `constraint_id_by_handle` bookkeeping, and a Fixed point that
        conflicts with another Constraint is diagnosed instead of just
        never converging. Left origin/external_references/anchor_point_ids
        on their existing, already-proven mechanism rather than migrating
        all four to this one for a single PR - a defensible follow-up, not
        bundled in here to avoid regression risk on that foundational,
        heavily-exercised path for a purely mechanism-level (not
        behavioural) gain."""
        ...

    def fix_point(self, point_id: str) -> int | None:
        """Pin a Sketch Point where it is with `where_dragged`, once: None (nothing added) when the Point is already held, by the
        solver's fixed group (the origin, a drag anchor, an external reference) or by an earlier `fix_point` in this system. Pinning
        a held Point again adds equations with no unknown left, which py-slvs reports as redundant (plan
        docs/bug-report-2026-12-03-sketch-dof-plan.md, 4e)."""
        ...


class Constraint(ABC):
    """Base type for anything that can live in a Sketch's constraint
    collection.

    Constraints are independent objects that reference Point ids directly -
    Line and other SketchEntity subclasses have no knowledge of constraints
    that reference their points. DistanceConstraint is the only concrete
    type today; future types (Angle, Coincident, Parallel, ...) subclass
    this without requiring changes to Sketch or solver.py.
    """

    id: str

    @property
    @abstractmethod
    def type(self) -> str:
        ...

    @abstractmethod
    def point_ids(self) -> tuple[str, ...]:
        """Every Point id this constraint references."""
        ...

    @abstractmethod
    def add_to_solver(self, builder: SolverBuilder) -> int:
        """Express this constraint via the given SolverBuilder, returning
        the resulting py-slvs constraint handle."""
        ...


@dataclass
class DistanceConstraint(Constraint):
    """Pins the distance between two Points to a fixed value.

    `orientation` selects what "distance" means: "linear" (default) is the
    plain Euclidean distance; "horizontal"/"vertical" pin only the X or Y
    separation respectively, leaving the other axis free - the solver-level
    counterpart of the sketcher's horizontal/vertical dimension tools (see
    SolverBuilder.horizontal_distance/vertical_distance).
    """

    id: str
    point_a_id: str
    point_b_id: str
    distance: float
    orientation: Literal["linear", "horizontal", "vertical"] = field(default="linear")
    # True for a size-defining DistanceConstraint auto-created by a shape
    # tool (Circle/Arc/Ellipse/Slot/Polygon radius etc.) purely to pin the
    # geometry rigid at placement time, before the user has actually chosen
    # a size - not because the user asked for a dimension. A provisional
    # constraint is skipped entirely by the solver (see solver.py's main
    # constraint loop) so it removes zero DOF and the shape correctly
    # reports as under-constrained until either a real value is confirmed
    # (see update_constraint_value, which clears this flag) or the user
    # adds their own dimension. Always False for constraints the user
    # created or confirmed themselves.
    provisional: bool = field(default=False)

    @property
    def type(self) -> str:
        return "distance"

    def point_ids(self) -> tuple[str, str]:
        return (self.point_a_id, self.point_b_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        if self.orientation == "horizontal":
            return builder.horizontal_distance(self.point_a_id, self.point_b_id, self.distance)
        if self.orientation == "vertical":
            return builder.vertical_distance(self.point_a_id, self.point_b_id, self.distance)
        point_a = builder.point2d(self.point_a_id)
        point_b = builder.point2d(self.point_b_id)
        return builder.distance(point_a, point_b, self.distance)


@dataclass
class VerticalConstraint(Constraint):
    """Forces a Line's two endpoint Points to share the same X-coordinate
    (the line runs vertically in the sketch plane).

    References the Line's id for display/API purposes, but - like
    DistanceConstraint - solves against Point ids directly: `point_a_id`/
    `point_b_id` are captured from the Line's start/end Point ids at
    creation time (see Sketch.add_vertical_constraint). This is safe
    because a Line's start/end Point ids never change after creation, only
    their coordinates do.
    """

    id: str
    line_id: str
    point_a_id: str
    point_b_id: str

    @property
    def type(self) -> str:
        return "vertical"

    def point_ids(self) -> tuple[str, str]:
        return (self.point_a_id, self.point_b_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        point_a = builder.point2d(self.point_a_id)
        point_b = builder.point2d(self.point_b_id)
        return builder.vertical(point_a, point_b)


@dataclass
class HorizontalConstraint(Constraint):
    """Same pattern as VerticalConstraint, but forces the shared coordinate
    to be Y instead of X (the line runs horizontally in the sketch plane)."""

    id: str
    line_id: str
    point_a_id: str
    point_b_id: str

    @property
    def type(self) -> str:
        return "horizontal"

    def point_ids(self) -> tuple[str, str]:
        return (self.point_a_id, self.point_b_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        point_a = builder.point2d(self.point_a_id)
        point_b = builder.point2d(self.point_b_id)
        return builder.horizontal(point_a, point_b)


@dataclass
class AngleConstraint(Constraint):
    """Pins the angle between two Lines to a fixed value in degrees.

    References both Lines' ids for display/API purposes; each Line's
    endpoint Point ids are captured at creation time (see
    Sketch.add_angle_constraint), same rationale as VerticalConstraint/
    HorizontalConstraint above.
    """

    id: str
    line1_id: str
    line2_id: str
    angle_degrees: float
    line1_start_id: str
    line1_end_id: str
    line2_start_id: str
    line2_end_id: str
    # Which of the four angles at the vertex `angle_degrees` is (bug report 2026-11-17 item 4). Take each Line's outward ray from the
    # vertex (where their infinite extensions meet, towards the Line's own segment - the ray a dimension is drawn on); bit 0 flips the
    # first ray, bit 1 the second, and the angle is the one between the two resulting rays. 0 and 3 are the same angle (the sector and
    # its opposite), as are 1 and 2; the client draws the arc in the sector named. None (every file saved before this field) keeps
    # the older rule: whichever of the value and its supplement is nearer the current shape (`_angle_needs_supplement`).
    quadrant: int | None = None

    @property
    def type(self) -> str:
        return "angle"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.line1_start_id, self.line1_end_id, self.line2_start_id, self.line2_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        line1 = builder.line_segment(
            builder.point2d(self.line1_start_id), builder.point2d(self.line1_end_id)
        )
        line2 = builder.line_segment(
            builder.point2d(self.line2_start_id), builder.point2d(self.line2_end_id)
        )
        return builder.angle(
            line1,
            line2,
            self.angle_degrees,
            self.line1_start_id,
            self.line1_end_id,
            self.line2_start_id,
            self.line2_end_id,
            self.quadrant,
        )


@dataclass
class CoincidentConstraint(Constraint):
    """Forces two Points to occupy the same position."""

    id: str
    point_a_id: str
    point_b_id: str

    @property
    def type(self) -> str:
        return "coincident"

    def point_ids(self) -> tuple[str, str]:
        return (self.point_a_id, self.point_b_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        point_a = builder.point2d(self.point_a_id)
        point_b = builder.point2d(self.point_b_id)
        return builder.coincident(point_a, point_b)


@dataclass
class ParallelConstraint(Constraint):
    """Forces two Lines to be parallel.

    References both Lines' ids for display/API purposes; each Line's
    endpoint Point ids are captured at creation time, same rationale as
    AngleConstraint above.
    """

    id: str
    line1_id: str
    line2_id: str
    line1_start_id: str
    line1_end_id: str
    line2_start_id: str
    line2_end_id: str

    @property
    def type(self) -> str:
        return "parallel"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.line1_start_id, self.line1_end_id, self.line2_start_id, self.line2_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        line1 = builder.line_segment(
            builder.point2d(self.line1_start_id), builder.point2d(self.line1_end_id)
        )
        line2 = builder.line_segment(
            builder.point2d(self.line2_start_id), builder.point2d(self.line2_end_id)
        )
        return builder.parallel(line1, line2)


@dataclass
class PerpendicularConstraint(Constraint):
    """Forces two Lines to be perpendicular. Same shape as ParallelConstraint."""

    id: str
    line1_id: str
    line2_id: str
    line1_start_id: str
    line1_end_id: str
    line2_start_id: str
    line2_end_id: str

    @property
    def type(self) -> str:
        return "perpendicular"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.line1_start_id, self.line1_end_id, self.line2_start_id, self.line2_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        line1 = builder.line_segment(
            builder.point2d(self.line1_start_id), builder.point2d(self.line1_end_id)
        )
        line2 = builder.line_segment(
            builder.point2d(self.line2_start_id), builder.point2d(self.line2_end_id)
        )
        return builder.perpendicular(line1, line2)


@dataclass
class EqualLengthConstraint(Constraint):
    """Forces two Lines to share the same length. Same shape as
    ParallelConstraint."""

    id: str
    line1_id: str
    line2_id: str
    line1_start_id: str
    line1_end_id: str
    line2_start_id: str
    line2_end_id: str

    @property
    def type(self) -> str:
        return "equal_length"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.line1_start_id, self.line1_end_id, self.line2_start_id, self.line2_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        line1 = builder.line_segment(
            builder.point2d(self.line1_start_id), builder.point2d(self.line1_end_id)
        )
        line2 = builder.line_segment(
            builder.point2d(self.line2_start_id), builder.point2d(self.line2_end_id)
        )
        return builder.equal_length(line1, line2)


@dataclass
class TangentConstraint(Constraint):
    """Forces a Circle or Arc to be tangent to a Line - the perpendicular
    distance from the Circle/Arc's own centre to the Line equals its
    radius.

    Expressed via SolverBuilder.equal_length_point_line_distance rather
    than py-slvs's native arc-of-circle entity/addArcLineTangent (the more
    "obvious"-looking primitive): this codebase's own Arc model already
    avoids the native arc entity entirely (see Arc's own docstring - "zero
    new solver primitives"), and empirically (see
    equal_length_point_line_distance's own doc comment) the native arc
    entity is unreliable in the installed py-slvs build in this
    environment, while this point-line-distance approach converges
    cleanly. `center_point_id`/`radius_point_id` define a virtual
    centre-to-rim line segment whose length *is* the Circle/Arc's own
    radius (the same real, solver-tracked radius its own
    DistanceConstraint(s) already maintain) - this constraint introduces no
    new numeric value, it only ties an existing radius to an existing
    Line's distance from that same centre.
    """

    id: str
    center_point_id: str
    radius_point_id: str
    line_id: str
    line_start_id: str
    line_end_id: str

    @property
    def type(self) -> str:
        return "tangent"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.center_point_id, self.radius_point_id, self.line_start_id, self.line_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        center = builder.point2d(self.center_point_id)
        radius_line = builder.line_segment(center, builder.point2d(self.radius_point_id))
        tangent_line = builder.line_segment(
            builder.point2d(self.line_start_id), builder.point2d(self.line_end_id)
        )
        if self.radius_point_id in (self.line_start_id, self.line_end_id):
            # The Line ends on the curve's own rim Point (`Sketch.add_tangent_constraint` picks it): tangent there is the radius to
            # that Point perpendicular to the Line. The distance form below is a double root at a touch point the two share (its
            # Jacobian row is zero), which py-slvs reports as redundant.
            return builder.perpendicular(radius_line, tangent_line)
        return builder.equal_length_point_line_distance(center, radius_line, tangent_line)


@dataclass
class CurveTangentConstraint(Constraint):
    """Forces two Arcs that already share an endpoint Point (drawn as a
    connected chain, e.g. an S-curve, or a Slot-style corner - see
    Sketch.add_curve_tangent_constraint's own validation) to meet smoothly
    there, rather than merely touching at an arbitrary angle.

    Only Arcs can use this - a Circle has no endpoint Point to share (see
    TangentConstraint above for the Circle/Arc-vs-Line case, which needs no
    shared point at all: it pins the perpendicular centre-to-line distance
    regardless of whether the two entities touch).

    Two circles/arcs are tangent at a shared point P exactly when P and
    both centres are collinear (P sits where the two curves' tangent lines
    - each perpendicular to its own centre-to-P radius - coincide, which
    only happens when both radii point the same direction from P, i.e.
    along the same line). Expressed via SolverBuilder.point_on_line against
    a virtual line through both centres - no new solver primitive, same
    "avoid the native arc entity" reasoning TangentConstraint's own doc
    comment already gives, and no radius-equality term needed: whatever
    each Arc's own already-solved radius is, collinearity alone is the
    complete tangency condition.
    """

    id: str
    entity1_id: str
    entity2_id: str
    center1_point_id: str
    center2_point_id: str
    shared_point_id: str

    @property
    def type(self) -> str:
        return "curve_tangent"

    def point_ids(self) -> tuple[str, str, str]:
        return (self.center1_point_id, self.center2_point_id, self.shared_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        center1 = builder.point2d(self.center1_point_id)
        center2 = builder.point2d(self.center2_point_id)
        centers_line = builder.line_segment(center1, center2)
        shared = builder.point2d(self.shared_point_id)
        return builder.point_on_line(shared, centers_line)


@dataclass
class EqualRadiusConstraint(Constraint):
    """Forces two Circles/Arcs to share the same radius - e.g. a Slot's two
    end-cap Arcs.

    Expressed via SolverBuilder.equal_length on each one's own virtual
    centre-to-rim line segment (the same real, solver-tracked radius each
    Circle's/Arc's own DistanceConstraint(s) already maintain) - no native
    py-slvs "equal radius" entity-level primitive needed, mirroring
    TangentConstraint's own reasoning for avoiding the native arc entity.
    """

    id: str
    center1_point_id: str
    radius1_point_id: str
    center2_point_id: str
    radius2_point_id: str

    @property
    def type(self) -> str:
        return "equal_radius"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.center1_point_id, self.radius1_point_id, self.center2_point_id, self.radius2_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        line1 = builder.line_segment(
            builder.point2d(self.center1_point_id), builder.point2d(self.radius1_point_id)
        )
        line2 = builder.line_segment(
            builder.point2d(self.center2_point_id), builder.point2d(self.radius2_point_id)
        )
        return builder.equal_length(line1, line2)


@dataclass
class ConcentricConstraint(Constraint):
    """Forces two Circles'/Arcs' centres to occupy the same position - the
    curved-entity counterpart of CoincidentConstraint.

    References both entities' ids for display purposes; each one's centre
    Point id is captured at creation time (see Sketch.add_concentric_
    constraint), same rationale as EqualRadiusConstraint above. Expressed
    via SolverBuilder.coincident directly on the two centre Points - no
    virtual construction needed, unlike EqualRadius/Tangent's centre-to-rim
    trick, since "same centre" is exactly what the native coincident
    primitive already asserts.
    """

    id: str
    entity1_id: str
    entity2_id: str
    center1_point_id: str
    center2_point_id: str

    @property
    def type(self) -> str:
        return "concentric"

    def point_ids(self) -> tuple[str, str]:
        return (self.center1_point_id, self.center2_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        center1 = builder.point2d(self.center1_point_id)
        center2 = builder.point2d(self.center2_point_id)
        return builder.coincident(center1, center2)


@dataclass
class LineDistanceConstraint(Constraint):
    """Pins the perpendicular distance between two Lines to a fixed value,
    via SolverBuilder.point_line_distance (py-slvs's SLVS_C_PT_LINE_DISTANCE
    equivalent) - anchored at Line 2's start Point against Line 1's
    segment, rather than DistanceConstraint's addPointsDistance between two
    separately-materialized midpoint Points. This is the fix for Stage 16
    item 9: dragging the dimension now moves the Lines themselves (no new
    Points are created), the same way every other line-to-line constraint
    here (Parallel, Perpendicular, ...) works directly against the Lines'
    own endpoints.

    On-device feedback ("a dimension between two parallel lines should be
    line to line, not point to point - their parallelism should be part of
    the dimension"): this constraint is only ever offered for a pair of
    Lines the client has already confirmed are parallel (see the client's
    own `_linesAreParallel` gate), but `point_line_distance` alone never
    actually *enforces* that on its own - it only pins Line 2's start
    Point's distance from Line 1, leaving Line 2 free to rotate about that
    Point. A first attempt at closing that gap baked a real Parallel call
    directly into this class's own `add_to_solver` unconditionally - reverted
    (on-device feedback: "adding a dimension between two parallel edges of
    a rectangle makes it over constrained") once that turned out to stack a
    now-redundant Parallel equation on top of a pair of Lines *already*
    forced parallel some other way (opposite sides of a rectangle, both
    already Horizontal/Vertical - a rectangle's own diagonal-tying
    AtMidpointConstraint is deliberately excluded from both `solve_sketch`
    redundancy overrides, so nothing rescues that particular stacked-
    redundancy shape the way the Polygon-across-flats case above is
    rescued). The client now decides whether a *separate* ParallelConstraint
    is actually needed (and rolls it back if adding one turns out to be
    redundant after all) - see `SketchController.confirmGhostValue`'s own
    `lineDistance` branch - rather than this class unconditionally assuming
    it always is.

    References both Lines' ids for display/API purposes; each Line's
    endpoint Point ids are captured at creation time, same rationale as
    ParallelConstraint above.
    """

    id: str
    line1_id: str
    line2_id: str
    distance: float
    line1_start_id: str
    line1_end_id: str
    line2_start_id: str
    line2_end_id: str

    @property
    def type(self) -> str:
        return "line_distance"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.line1_start_id, self.line1_end_id, self.line2_start_id, self.line2_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        line1 = builder.line_segment(
            builder.point2d(self.line1_start_id), builder.point2d(self.line1_end_id)
        )
        point2_start = builder.point2d(self.line2_start_id)
        return builder.point_line_distance(point2_start, line1, self.distance)


@dataclass
class CollinearConstraint(Constraint):
    """Forces two Lines onto a single shared line, by pinning both of
    Line 2's endpoints onto Line 1 (see SolverBuilder.point_on_line). Same
    id/point-id capture shape as ParallelConstraint."""

    id: str
    line1_id: str
    line2_id: str
    line1_start_id: str
    line1_end_id: str
    line2_start_id: str
    line2_end_id: str

    @property
    def type(self) -> str:
        return "collinear"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.line1_start_id, self.line1_end_id, self.line2_start_id, self.line2_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        line1 = builder.line_segment(
            builder.point2d(self.line1_start_id), builder.point2d(self.line1_end_id)
        )
        point2_start = builder.point2d(self.line2_start_id)
        point2_end = builder.point2d(self.line2_end_id)
        handle = builder.point_on_line(point2_start, line1)
        builder.point_on_line(point2_end, line1)
        return handle


@dataclass
class PointLineDistanceConstraint(Constraint):
    """Pins the perpendicular distance from an arbitrary Point to a Line to
    a fixed value, via SolverBuilder.point_line_distance - generalizes
    LineDistanceConstraint's shape (which is anchored at a second Line's
    own start Point) to any Point id. Stage 21 item 3's midpoint fix uses
    this at distance 0 to pin a Point onto a Line's infinite extension
    (a "point-on-line" constraint), paired with a DistanceConstraint to the
    Line's own endpoint to fix the Point's position along it - together
    the correct, solver-stable definition of a midpoint, unlike a pair of
    plain point-to-point DistanceConstraints (which only pin distance from
    each endpoint and let the Point swing off the Line in an arc).

    References the Line's id for display/API purposes; its endpoint Point
    ids are captured at creation time, same rationale as
    LineDistanceConstraint above.
    """

    id: str
    point_id: str
    line_id: str
    distance: float
    line_start_id: str
    line_end_id: str

    @property
    def type(self) -> str:
        return "point_line_distance"

    def point_ids(self) -> tuple[str, str, str]:
        return (self.point_id, self.line_start_id, self.line_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        point = builder.point2d(self.point_id)
        line = builder.line_segment(
            builder.point2d(self.line_start_id), builder.point2d(self.line_end_id)
        )
        return builder.point_line_distance(point, line, self.distance)


@dataclass
class AtMidpointConstraint(Constraint):
    """Pins a Point to the geometric midpoint of a Line, via
    SolverBuilder.at_midpoint (py-slvs's native SLVS_C_AT_MIDPOINT
    primitive). Replaces the Stage 21 PointLineDistanceConstraint(distance=0)
    + DistanceConstraint(half-length) pair with a single solver-native
    constraint - same geometric result, but the Point's position along the
    Line is no longer pinned by a separate fixed half-length value, so it
    tracks the midpoint correctly as the Line's own length changes.

    No numeric value field - this is a pure geometric constraint, like
    Coincident/Parallel/Perpendicular/EqualLength/Collinear.

    References the Line's id for display/API purposes; its endpoint Point
    ids are captured at creation time, same rationale as
    PointLineDistanceConstraint above.
    """

    id: str
    point_id: str
    line_id: str
    line_start_id: str
    line_end_id: str

    @property
    def type(self) -> str:
        return "at_midpoint"

    def point_ids(self) -> tuple[str, str, str]:
        return (self.point_id, self.line_start_id, self.line_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        point = builder.point2d(self.point_id)
        line = builder.line_segment(
            builder.point2d(self.line_start_id), builder.point2d(self.line_end_id)
        )
        return builder.at_midpoint(point, line)


@dataclass
class SplineTangentConstraint(Constraint):
    """Pins two adjacent cubic Bezier segments of a Spline to meet
    tangent-continuously (no visible kink) at their shared through-point -
    `add_spline`'s own internal implementation detail, one of these per
    interior through-point of a Spline with 3+ through-points, auto-created
    alongside it and auto-cascaded by `delete_spline`, exactly like Arc's
    own pair of radius DistanceConstraints.

    Each segment is defined by 4 Points (start, control 1, control 2, end -
    see SolverBuilder.cubic's own doc comment); `segment_a_*` is the
    earlier segment (its own end, `segment_a_p3`, is the shared
    through-point) and `segment_b_*` is the later one (its own start,
    `segment_b_p0`, is that same shared through-point - always equal to
    `segment_a_p3`, captured separately only so this dataclass doesn't need
    special-case field access). Cubic entities are rebuilt fresh from their
    4 Points on every solve (see SolverBuilder.cubic), the same "no
    persistent solver-side entity, rebuilt every call" convention every
    other curved entity here already follows for Line segments.
    """

    id: str
    spline_id: str
    segment_a_p0: str
    segment_a_p1: str
    segment_a_p2: str
    segment_a_p3: str
    segment_b_p0: str
    segment_b_p1: str
    segment_b_p2: str
    segment_b_p3: str

    @property
    def type(self) -> str:
        return "spline_tangent"

    def point_ids(self) -> tuple[str, ...]:
        return (
            self.segment_a_p0,
            self.segment_a_p1,
            self.segment_a_p2,
            self.segment_a_p3,
            self.segment_b_p1,
            self.segment_b_p2,
            self.segment_b_p3,
        )

    def add_to_solver(self, builder: SolverBuilder) -> int:
        segment_a = builder.cubic(
            builder.point2d(self.segment_a_p0),
            builder.point2d(self.segment_a_p1),
            builder.point2d(self.segment_a_p2),
            builder.point2d(self.segment_a_p3),
        )
        segment_b = builder.cubic(
            builder.point2d(self.segment_b_p0),
            builder.point2d(self.segment_b_p1),
            builder.point2d(self.segment_b_p2),
            builder.point2d(self.segment_b_p3),
        )
        return builder.curves_tangent(True, False, segment_a, segment_b)


@dataclass
class PointOnLineConstraint(Constraint):
    """Forces a Point to lie somewhere on a Line's own infinite extension -
    the same "point coincident with a line" relationship CollinearConstraint
    already builds from two of these (see SolverBuilder.point_on_line's own
    doc comment - the point may sit anywhere along the line, not just
    between its endpoints, exactly like the standard SolveSpace primitive
    Collinear itself relies on), exposed here as its own first-class,
    single-Point constraint rather than only ever appearing as half of a
    Collinear pair. This is the "Line" half of the sketcher's context-menu
    "point coincident to line/curve" feature; PointOnCircleConstraint below
    is the curved-entity half.

    References the Line's id for display/API purposes; its endpoint Point
    ids are captured at creation time, same rationale as
    PointLineDistanceConstraint above.
    """

    id: str
    point_id: str
    line_id: str
    line_start_id: str
    line_end_id: str

    @property
    def type(self) -> str:
        return "point_on_line"

    def point_ids(self) -> tuple[str, str, str]:
        return (self.point_id, self.line_start_id, self.line_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        point = builder.point2d(self.point_id)
        line = builder.line_segment(
            builder.point2d(self.line_start_id), builder.point2d(self.line_end_id)
        )
        return builder.point_on_line(point, line)


@dataclass
class PointOnCircleConstraint(Constraint):
    """Forces a Point onto a Circle's or Arc's own circular locus -
    `|point - centre| = radius` - the curved-entity half of the sketcher's
    "point coincident to line/curve" feature (PointOnLineConstraint above is
    the straight-line half).

    Expressed via SolverBuilder.equal_length between a virtual centre->point
    line and the entity's own existing centre->radius-point line, the exact
    same trick EqualRadiusConstraint uses to tie two Circles/Arcs to one
    radius (see that class's own doc comment) - no native py-slvs
    point-on-circle primitive needed (confirmed empirically that this
    installed py-slvs *does* expose one, addPointOnCircle, but it requires a
    real py-slvs circle entity built from a centre/normal/radius param,
    which this codebase deliberately never creates anywhere else - see
    TangentConstraint's own doc comment for why the native arc/circle
    entities are avoided throughout. The equal_length approach was verified
    directly against the installed py-slvs instead: a free Point pulled
    exactly onto a radius-5 circle, converged, Dof == 1 - one remaining
    degree of freedom being the Point's own angular position around the
    circle, exactly as expected).

    References the Circle/Arc's id for display/API purposes; its centre and
    radius-defining Point ids are captured at creation time, same rationale
    as TangentConstraint above.
    """

    id: str
    point_id: str
    circle_or_arc_id: str
    center_point_id: str
    radius_point_id: str

    @property
    def type(self) -> str:
        return "point_on_circle"

    def point_ids(self) -> tuple[str, str, str]:
        return (self.point_id, self.center_point_id, self.radius_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        point = builder.point2d(self.point_id)
        center = builder.point2d(self.center_point_id)
        radius_point = builder.point2d(self.radius_point_id)
        point_line = builder.line_segment(center, point)
        radius_line = builder.line_segment(center, radius_point)
        return builder.equal_length(point_line, radius_line)


@dataclass
class FixedConstraint(Constraint):
    """Pins one or more Points to their own current (x, y), removing them
    from the solver's free unknowns - the sketcher's "Fix" constraint,
    deployable to any entity (a Point directly, or a Line/Circle/Arc/
    Ellipse/Polygon/Slot/Rectangle/Spline/Text, fixed by fixing every Point
    that defines it - see Sketch.add_fixed_constraint, which resolves an
    entity id to its own constituent Point ids via the same
    `_entity_defining_point_ids` helper the deletion-cascade path already
    uses).

    Deliberately the *single* mechanism for "this Point is user-fixed" -
    replaces the earlier `Sketch.pinned_point_ids` bare set, which achieved
    the same effect but bypassed the constraint list, DOF accounting,
    redundancy checking, and needed its own hand-written serialization in
    native_format.py. A real Constraint gets all of that for free, and -
    unlike a bare set entry - is deletable (Unfix) the same way any other
    Constraint already is.

    `add_to_solver` uses SolverBuilder.where_dragged (py-slvs's native
    addWhereDragged) rather than the fixed-group placement `origin`/
    `external_references`/the old `pinned_point_ids` all use - see
    `where_dragged`'s own doc comment for why this is a better fit for a
    *persisted, user-authored, deletable* fix specifically: it's a real
    py-slvs constraint with a real handle (no `constraint_id_by_handle`
    special-casing needed, unlike a group-placement trick would require),
    it participates in ordinary DOF accounting like every other Constraint
    here, and a Fixed Point that conflicts with another Constraint reports
    a genuine solve failure instead of silently never converging. Each of
    `point_ids` gets its own `where_dragged` call - one real py-slvs
    constraint per fixed Point, since py-slvs's own primitive only ever
    pins a single point handle at a time - but only the *first* call's
    handle is returned/registered for `_solve_sketch_once`'s own
    `constraint_id_by_handle` blame-tracking, same as
    CollinearConstraint's own two `point_on_line` calls above (see that
    class's own doc comment: "second constraint created, handle
    discarded"). Every Point still gets genuinely pinned regardless - this
    only affects which single py-slvs handle a solve failure on one of
    this Constraint's *other* Points gets attributed back to.

    A Point something already holds (the origin, a drag anchor, an external
    reference, or another FixedConstraint: two Fixed Lines sharing a corner)
    is not pinned again (`SolverBuilder.fix_point`): its second pair of
    equations would have no unknown left, a redundancy py-slvs reports as
    result_code 5 (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, 4e).
    """

    id: str
    # list, not tuple, like SketchPatternInstance.source_entity_ids -
    # app.document.native_format's own `_constraint_to_dict`/`_constraint_
    # from_dict` round-trip every Constraint through plain JSON (via
    # dataclasses.asdict + `cls(**kwargs)`), which has no tuple type of its
    # own; a tuple field here would silently become a list after a single
    # save/load cycle - this avoids that quiet type drift by just being a
    # list from the start.
    fixed_point_ids: list[str]

    @property
    def type(self) -> str:
        return "fixed"

    def point_ids(self) -> tuple[str, ...]:
        return tuple(self.fixed_point_ids)

    def add_to_solver(self, builder: SolverBuilder) -> int | None:
        # `fix_point` skips a Point something already holds (the origin, an anchor, another Fix), so the handle is that of the first
        # Point this constraint really pinned, or None when it pinned none (nothing of it reaches the solver).
        handles = [builder.fix_point(point_id) for point_id in self.fixed_point_ids]
        return next((handle for handle in handles if handle is not None), None)


@dataclass
class PointOnEllipseConstraint(Constraint):
    """Forces a Point onto an Ellipse's own curve - the ellipse half of
    "point coincident to line/curve" (PointOnLineConstraint/
    PointOnCircleConstraint cover Line/Circle/Arc).

    Unlike Circle ("`|point - centre| = radius`", a single scalar
    equation), an ellipse's own curve membership - `(u/a)^2 + (v/b)^2 = 1`
    in its own axis-aligned frame - isn't expressible as any single
    py-slvs primitive, and this installed py-slvs has no native ellipse
    entity at all (confirmed directly against the exact vendored commit's
    own `slvs.h`, and against canonical upstream SolveSpace too - genuinely
    absent everywhere, not an under-exposed wrapper). Expressed instead via
    the **Trammel of Archimedes** - the same mechanical linkage real
    ellipsographs use to physically draw an ellipse - built entirely from
    primitives already trusted elsewhere in this module:

    Two auxiliary points M (constrained onto the line through centre and
    major_point) and N (constrained onto the line through centre and
    minor_point), with `|M - target| = minor_radius`, `|N - target| =
    major_radius` (both tied to the *live* radius via equal_length, same
    "never bake in a snapshot value" convention EqualRadiusConstraint
    already uses - not a stored float, so this keeps tracking correctly if
    the Ellipse's own radius is edited later), and M/target/N collinear
    (target on the virtual line through M and N). Standard trammel algebra:
    with L = |MN| = major_radius + minor_radius fixed by the two
    equal_length ties above, and target dividing segment M-N at the fixed
    ratio |M-target| = minor_radius from M, this traces exactly
    `(major_radius*cos(t), minor_radius*sin(t))` in the ellipse's own frame
    as M/N slide - confirmed empirically against the installed py-slvs
    (not just derived on paper): 6 configurations (different a/b, rotated
    and axis-aligned, multiple initial guesses/quadrants) all converged
    with Dof == 1 (one remaining degree of freedom - the Point's own
    position along the curve, exactly as expected) and the ellipse
    equation held to floating-point precision every time.

    M and N have no meaning of their own a user could ever select or
    drag - purely solver-internal linkage geometry - so they're created via
    SolverBuilder.ephemeral_point2d (see its own doc comment) rather than
    as real Sketch Points: recreated fresh every solve, never persisted,
    never exposed to the client at all. This sidesteps what would otherwise
    be a substantial new problem this module has never had to solve before
    (a Constraint that creates its own hidden Points needs deletion-cascade
    protection, hiding from selection/rendering/drag-targeting, and
    serialization - none of which apply to solver-scratch geometry that
    never outlives one solve call).

    References the Ellipse's id for display/API purposes; its centre and
    both axis-tip Point ids are captured at creation time, same rationale
    as TangentConstraint above.
    """

    id: str
    point_id: str
    ellipse_id: str
    center_point_id: str
    major_point_id: str
    minor_point_id: str

    @property
    def type(self) -> str:
        return "point_on_ellipse"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.point_id, self.center_point_id, self.major_point_id, self.minor_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        target = builder.point2d(self.point_id)
        center = builder.point2d(self.center_point_id)
        major_point = builder.point2d(self.major_point_id)
        minor_point = builder.point2d(self.minor_point_id)

        major_line = builder.line_segment(center, major_point)
        minor_line = builder.line_segment(center, minor_point)

        # M/N seeded at their own true trammel-rod position - on the major/
        # minor axis respectively, at distance major_radius+minor_radius
        # from centre (the rod's own fixed length L - see this class's own
        # doc comment for the algebra), at whichever parametric angle
        # `target`'s own *current* position is nearest. Bug fix (on-device
        # feedback: "the elliptical arc is not as the user draws it...
        # solver changes the shape after drawing"): the previous seed
        # (major_point's/minor_point's own literal position, at distance
        # major_radius/minor_radius - the WRONG distance for M/N) started
        # every solve with a nonzero residual on the equal_length ties
        # below, even when `target` was already placed exactly on the
        # curve by `Sketch.add_ellipse_arc` - and since nothing else pins a
        # freshly-drawn EllipseArc's own centre/rotation, Newton absorbed
        # that residual as a visible rigid shift of the whole arc on its
        # very first solve. This seed makes every constraint here already
        # exactly satisfied whenever `target` starts exactly on the curve,
        # so that first solve now moves nothing; it also gives the
        # general "arbitrary Point being dragged onto the curve" case (this
        # constraint's own original use case) a genuinely closer initial
        # guess than blindly reusing major_point's/minor_point's position,
        # rather than a worse one.
        cx, cy = builder.seed_xy(self.center_point_id)
        major_x, major_y = builder.seed_xy(self.major_point_id)
        minor_x, minor_y = builder.seed_xy(self.minor_point_id)
        target_x, target_y = builder.seed_xy(self.point_id)
        major_radius = math.hypot(major_x - cx, major_y - cy)
        minor_radius = math.hypot(minor_x - cx, minor_y - cy)
        if major_radius > 1e-9 and minor_radius > 1e-9:
            major_dir = ((major_x - cx) / major_radius, (major_y - cy) / major_radius)
            minor_dir = ((minor_x - cx) / minor_radius, (minor_y - cy) / minor_radius)
            u = (target_x - cx) * major_dir[0] + (target_y - cy) * major_dir[1]
            v = (target_x - cx) * minor_dir[0] + (target_y - cy) * minor_dir[1]
            angle = math.atan2(v / minor_radius, u / major_radius)
            rod_length = major_radius + minor_radius
            major_seed_dist = rod_length * math.cos(angle)
            minor_seed_dist = rod_length * math.sin(angle)
            trammel_major = builder.ephemeral_point2d_at(
                cx + major_seed_dist * major_dir[0], cy + major_seed_dist * major_dir[1]
            )
            trammel_minor = builder.ephemeral_point2d_at(
                cx + minor_seed_dist * minor_dir[0], cy + minor_seed_dist * minor_dir[1]
            )
        else:
            # Degenerate (zero-radius) axis, only ever transient mid-drag -
            # falls back to the old seed rather than dividing by zero.
            trammel_major = builder.ephemeral_point2d(self.major_point_id)
            trammel_minor = builder.ephemeral_point2d(self.minor_point_id)
        builder.point_on_line(trammel_major, major_line)
        builder.point_on_line(trammel_minor, minor_line)

        major_side_line = builder.line_segment(trammel_minor, target)
        minor_side_line = builder.line_segment(trammel_major, target)
        # |N - target| = major_radius, |M - target| = minor_radius - see
        # this class's own doc comment for why these two are swapped
        # relative to which axis each auxiliary point slides on.
        # major_line/minor_line (center->major_point/center->minor_point,
        # already built above) are reused as-is rather than rebuilt - the
        # exact same point pair, and SolverBuilder's own line_segment is
        # cached by point-pair, so a second builder.line_segment(center,
        # major_point) call here would just resolve to the identical
        # handle anyway.
        handle = builder.equal_length(major_side_line, major_line)
        builder.equal_length(minor_side_line, minor_line)

        trammel_line = builder.line_segment(trammel_major, trammel_minor)
        builder.point_on_line(target, trammel_line)
        return handle


class MeasuredDimension(Constraint):
    """A part D dimension (bug report 2026-11-18): its value can be measured on the solved Points. The solver checks every one after a
    solve it would call converged (`solver._measured_dimensions_hold`): a helper point that settled on the wrong side, or a redundancy
    override that trusted a result code, still has to produce the asked value on the sketch's own Points."""

    @abstractmethod
    def value(self) -> float:
        ...

    @abstractmethod
    def measured_value(self, points) -> float | None:
        """The value on `points` (id -> object with x, y); None where the geometry has none."""
        ...

    def angular(self) -> bool:
        return False


@dataclass
class ArcLengthConstraint(MeasuredDimension):
    """Pins the length of an Arc (bug report 2026-11-18, part D): radius times the counter-clockwise sweep from start to end.

    Solved with py-slvs's own ArcOfCircle entity on the Arc's three Points and `addEqualLineArcLength` against a helper line whose two
    points are in the fixed group (so the helper has no unknowns). The ArcOfCircle entity already keeps the end on the start's circle,
    which is exactly the equation the Arc's own end-radius EqualRadiusConstraint states, so the solver leaves that one out for an Arc
    carrying an arc length (`solver.arc_entity_replaced_constraint_ids`): the net change is the one equation of the length. Probed against
    the installed py-slvs: a fixed-centre Arc with a confirmed radius goes from 2 DOF to 1 and meets the length exactly; keeping the
    EqualRadius as well gives result 5 (redundant).

    `point_ids` are the Arc's centre, start and end (the delete cascade and Point Merge find it by them); the helper line is not a Sketch
    Point. The Arc's id is kept for display and API purposes, the Point ids are captured at creation, as for TangentConstraint."""

    id: str
    arc_id: str
    center_point_id: str
    start_point_id: str
    end_point_id: str
    length: float

    @property
    def type(self) -> str:
        return "arc_length"

    def point_ids(self) -> tuple[str, str, str]:
        return (self.center_point_id, self.start_point_id, self.end_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        arc = builder.arc_of_circle(
            builder.point2d(self.center_point_id),
            builder.point2d(self.start_point_id),
            builder.point2d(self.end_point_id),
        )
        return builder.equal_line_arc_length(arc, self.length)

    def value(self) -> float:
        return self.length

    def measured_value(self, points) -> float | None:
        c, a, b = points[self.center_point_id], points[self.start_point_id], points[self.end_point_id]
        return arc_length((c.x, c.y), (a.x, a.y), (b.x, b.y))



@dataclass
class HorizontalAngleConstraint(MeasuredDimension):
    """The angle between one Line and the sketch's horizontal (bug report 2026-11-18, part D, "angle to horizontal").

    Solved as py-slvs `addAngle` between the Line and the fixed horizontal reference line the horizontal distances already use (never
    solved, so it adds no unknowns): one equation. Which of the four angles it is follows the two-line angle's quadrant idea, with the
    vertex on the Line itself (`dimension_geometry.horizontal_angle_rays`): bit 0 picks the end the angle is drawn at (clear: the start,
    the ray running to the end; set: the end, the ray running back to the start), bit 1 the horizontal ray (+x or -x). The value is the
    angle between those two rays, 0-180. No quadrant: the value or its supplement, whichever is nearer the current shape.

    `point_ids` are the Line's two Points."""

    id: str
    line_id: str
    line_start_id: str
    line_end_id: str
    angle_degrees: float
    quadrant: int | None = None

    @property
    def type(self) -> str:
        return "horizontal_angle"

    def point_ids(self) -> tuple[str, str]:
        return (self.line_start_id, self.line_end_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        return builder.horizontal_angle(self.line_start_id, self.line_end_id, self.angle_degrees, self.quadrant)

    def value(self) -> float:
        return self.angle_degrees

    def angular(self) -> bool:
        return True

    def measured_value(self, points) -> float | None:
        a, b = points[self.line_start_id], points[self.line_end_id]
        _, ray, horizontal = horizontal_angle_rays((a.x, a.y), (b.x, b.y), self.quadrant)
        measured = angle_between_degrees(ray, horizontal)
        if measured is None or self.quadrant is not None:
            return measured
        # No quadrant: either side is the dimension (the nearer one was solved for).
        return measured if abs(measured - self.angle_degrees) <= abs(180.0 - measured - self.angle_degrees) else 180.0 - measured



@dataclass
class PointAngleConstraint(MeasuredDimension):
    """The angle at a vertex Point between the rays to two other Points (bug report 2026-11-18, part D, "three-point angle").

    Solved as py-slvs `addAngle` between two solver-only line segments, vertex to each Point, on the existing Points: no helper Points,
    one equation. `quadrant` as for the two-line angle, with the rays given: bit 0 flips the ray to `point1_id`, bit 1 the ray to
    `point2_id`, and the value is the angle between the resulting rays (0 and 3 the angle itself, 1 and 2 its supplement). No quadrant:
    the value or its supplement, whichever is nearer the current shape.

    `point_ids` are the three Points."""

    id: str
    vertex_point_id: str
    point1_id: str
    point2_id: str
    angle_degrees: float
    quadrant: int | None = None

    @property
    def type(self) -> str:
        return "point_angle"

    def point_ids(self) -> tuple[str, str, str]:
        return (self.vertex_point_id, self.point1_id, self.point2_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        return builder.point_angle(self.vertex_point_id, self.point1_id, self.point2_id, self.angle_degrees, self.quadrant)

    def value(self) -> float:
        return self.angle_degrees

    def angular(self) -> bool:
        return True

    def measured_value(self, points) -> float | None:
        v, a, b = points[self.vertex_point_id], points[self.point1_id], points[self.point2_id]
        q = self.quadrant or 0
        s1 = -1.0 if q & 1 else 1.0
        s2 = -1.0 if q & 2 else 1.0
        measured = angle_between_degrees((s1 * (a.x - v.x), s1 * (a.y - v.y)), (s2 * (b.x - v.x), s2 * (b.y - v.y)))
        if measured is None or self.quadrant is not None:
            return measured
        return measured if abs(measured - self.angle_degrees) <= abs(180.0 - measured - self.angle_degrees) else 180.0 - measured



@dataclass
class PointCircleDistanceConstraint(MeasuredDimension):
    """The minimum or maximum distance from a Point to a Circle or Arc (bug report 2026-11-18, part D).

    `side` is "min" (to the nearest point of the circle) or "max" (to the farthest). Solved with one solver-only helper point (see
    `SolverBuilder.point_circle_distance`): zero net DOF from the helper, one equation for the value. An Arc is measured as its whole
    circle. After a solve the value is measured on the sketch's own Points (`MeasuredDimension`), so a helper that settled on the other
    side reads as not converged.

    `point_ids` are the Point, the centre and the rim Point that carries the radius (a Circle's radius Point, an Arc's start)."""

    id: str
    point_id: str
    circle_or_arc_id: str
    center_point_id: str
    radius_point_id: str
    distance: float
    side: Literal["min", "max"] = "min"

    @property
    def type(self) -> str:
        return "point_circle_distance"

    def point_ids(self) -> tuple[str, str, str]:
        return (self.point_id, self.center_point_id, self.radius_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        return builder.point_circle_distance(self.point_id, self.center_point_id, self.radius_point_id, self.distance, self.side)

    def value(self) -> float:
        return self.distance

    def measured_value(self, points) -> float | None:
        p, c, r = points[self.point_id], points[self.center_point_id], points[self.radius_point_id]
        return point_circle_distance((p.x, p.y), (c.x, c.y), (r.x, r.y), self.side)



@dataclass
class CircleCircleDistanceConstraint(MeasuredDimension):
    """The minimum or maximum distance between two Circles / Arcs (bug report 2026-11-18, part D), measured along their centre line:
    "min" the gap between them, "max" from the far side of one to the far side of the other. Arcs are measured as their circles.

    One solver-only helper point per circle (see `SolverBuilder.circle_circle_distance`): zero net DOF from the helpers, one equation for
    the value. The re-measure after a solve (`MeasuredDimension`) catches a helper on the wrong side, and circles that overlap where a
    gap was asked for (the gap reads negative).

    `point_ids` are both centres and both rim Points carrying the radii."""

    id: str
    entity1_id: str
    center1_point_id: str
    radius1_point_id: str
    entity2_id: str
    center2_point_id: str
    radius2_point_id: str
    distance: float
    side: Literal["min", "max"] = "min"

    @property
    def type(self) -> str:
        return "circle_distance"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.center1_point_id, self.radius1_point_id, self.center2_point_id, self.radius2_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        return builder.circle_circle_distance(
            self.center1_point_id, self.radius1_point_id, self.center2_point_id, self.radius2_point_id, self.distance, self.side
        )

    def value(self) -> float:
        return self.distance

    def measured_value(self, points) -> float | None:
        c1, r1, c2, r2 = (points[i] for i in self.point_ids())
        return circle_circle_distance((c1.x, c1.y), (r1.x, r1.y), (c2.x, c2.y), (r2.x, r2.y), self.side)



@dataclass
class LineCircleDistanceConstraint(MeasuredDimension):
    """The distance from a Line to a Circle / Arc, square to the line (bug report 2026-11-18, part D): "min" to the tangent side (the
    circle's nearest point), "max" to the far side. The Line is measured as its infinite extension, an Arc as its circle.

    One solver-only helper point (see `SolverBuilder.line_circle_distance`): zero net DOF from it, one equation for the value. The plan
    sketched a foot point on the line as well; one point on the circle with its radius square to the line says the same with one helper
    fewer, and it has no zero-length segment when the centre lies on the line. The re-measure after a solve (`MeasuredDimension`)
    catches the helper on the wrong side and a line that has come to cut the circle where the tangent side was asked for.

    `point_ids` are the Line's two Points, the centre and the rim Point carrying the radius."""

    id: str
    line_id: str
    line_start_id: str
    line_end_id: str
    circle_or_arc_id: str
    center_point_id: str
    radius_point_id: str
    distance: float
    side: Literal["min", "max"] = "min"

    @property
    def type(self) -> str:
        return "line_circle_distance"

    def point_ids(self) -> tuple[str, str, str, str]:
        return (self.line_start_id, self.line_end_id, self.center_point_id, self.radius_point_id)

    def add_to_solver(self, builder: SolverBuilder) -> int:
        return builder.line_circle_distance(
            self.line_start_id, self.line_end_id, self.center_point_id, self.radius_point_id, self.distance, self.side
        )

    def value(self) -> float:
        return self.distance

    def measured_value(self, points) -> float | None:
        a, b, c, r = (points[i] for i in self.point_ids())
        return line_circle_distance((a.x, a.y), (b.x, b.y), (c.x, c.y), (r.x, r.y), self.side)

"""The kernel's 2D offset of a wire (`BRepOffsetAPI_MakeOffset`), run in a small helper process.

With sharp corners (`GeomAbs_Intersection`, which walls need) it does not only fail on some wires, it crashes the process it runs in: about
one closed profile with an arc in 55, one open chain with an arc in 300, and straight chains with two very sharp corners in a row or
that cross themselves (random shapes, OCCT 8.0.1, December 2026). Nothing about a wire tells which. In the server that would end every
user's work, so a crash here only ends the helper: the offset counts as failed, and the next one starts a new helper.

The helper starts at the first offset (about 0.4 s and 80 MB on x86-64), stays for the next ones and ends with the server. It imports
only the kernel, nothing of the app."""

import logging
import multiprocessing
import signal
import threading

from OCC.Core.BRep import BRep_Builder
from OCC.Core.BRepOffsetAPI import BRepOffsetAPI_MakeOffset
from OCC.Core.GeomAbs import GeomAbs_Intersection
from OCC.Core.TopAbs import TopAbs_WIRE
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopoDS import TopoDS_Compound, TopoDS_Wire, topods

from app.document.occt_process_utils import shape_from_brep_bytes, shape_to_brep_bytes

logger = logging.getLogger(__name__)

_TIMEOUT_SECONDS = 60.0  # an offset takes milliseconds; the helper's own start is in this too
_CRASHES = {-signal.SIGSEGV, -signal.SIGABRT, -signal.SIGFPE, -signal.SIGBUS, -signal.SIGILL}

_lock = threading.Lock()
_helper: tuple[multiprocessing.process.BaseProcess, object] | None = None


class OffsetCrashed(Exception):
    """The kernel crashed on this wire, or no helper could be had."""


def _wires_in(shape) -> list[TopoDS_Wire]:
    wires = []
    explorer = TopExp_Explorer(shape, TopAbs_WIRE)
    while explorer.More():
        wires.append(topods.Wire(explorer.Current()))
        explorer.Next()
    return wires


def _offset(data: bytes, distance: float, open_result: bool) -> bytes | None:
    maker = BRepOffsetAPI_MakeOffset()
    maker.Init(GeomAbs_Intersection, open_result)
    maker.AddWire(_wires_in(shape_from_brep_bytes(data))[0])
    try:
        maker.Perform(distance)
        wires = _wires_in(maker.Shape()) if maker.IsDone() else []
    except (RuntimeError, ValueError):
        return None
    if not wires:
        return None
    compound, builder = TopoDS_Compound(), BRep_Builder()
    builder.MakeCompound(compound)
    for wire in wires:
        builder.Add(compound, wire)
    return shape_to_brep_bytes(compound)


def _serve(connection) -> None:
    while True:
        try:
            request = connection.recv()
        except (EOFError, KeyboardInterrupt):  # the server has gone
            return
        connection.send(_offset(*request))


def _started():
    global _helper
    if _helper is None or not _helper[0].is_alive():
        context = multiprocessing.get_context("spawn")
        ours, theirs = context.Pipe()
        process = context.Process(target=_serve, args=(theirs,), daemon=True, name="wire-offset")
        process.start()
        theirs.close()
        _helper = (process, ours)
    return _helper


def _stop() -> int | None:
    """Ends the helper, if there is one, and gives its exit code."""
    global _helper
    if _helper is None:
        return None
    (process, connection), _helper = _helper, None
    if process.is_alive():
        process.kill()
    process.join()
    connection.close()
    return process.exitcode


def _ask(request: tuple) -> bytes | None:
    """The helper's answer. A crash of the kernel is an answer too: `OffsetCrashed`. A helper that could not start, was killed from outside
    (a machine short of memory) or took too long says nothing about the wire, so it is tried once more."""
    for attempt in (1, 2):
        try:
            _, connection = _started()
            connection.send(request)
            if not connection.poll(_TIMEOUT_SECONDS):
                raise TimeoutError
            return connection.recv()
        except (OSError, EOFError) as error:  # TimeoutError is an OSError
            if _helper is not None and isinstance(error, (EOFError, ConnectionError)):
                _helper[0].join(1.0)  # it is ending by itself: its own exit code says why
            exit_code = _stop()
            logger.warning("The offset helper stopped (%s, exit code %s)", type(error).__name__, exit_code)
            if exit_code in _CRASHES:
                break
    raise OffsetCrashed


def offset_wires(wire: TopoDS_Wire, distance: float, open_result: bool) -> list[TopoDS_Wire]:
    """The offset wire(s), none when the kernel could not make one. Raises `OffsetCrashed`."""
    data = shape_to_brep_bytes(wire)
    with _lock:
        answer = _ask((data, distance, open_result))
    return [] if answer is None else _wires_in(shape_from_brep_bytes(answer))

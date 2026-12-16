"""`tools/origin_convert/convert.py`: the one-off converter of the owner's own version-1 native files (docs/backend-setup.md, "Upgrading to
native format 2"). Not a loader path: the backend still refuses version 1 (the first test checks that this is still so).

The inputs are version-1 files from before the origin (O1), `git show 8184422:backend/tests/data/...`, in `tests/data/origin_convert_v1/`:
`table_top_frame/` (an assembly of assemblies: `Top_and_frame.didsa` places `Frame.didsa` and `Table_Top.didsa`, and `Frame.didsa` places `Frame_A.didsa` and
`Frame_B.didsa`, all by relative path; `Frame_A.didsa` has face sketches whose frame is not at the part origin) and `loose/SHORT_RAIL_001.DIDSAprt` (a part
with the older `reference_planes_hidden` flag).
"""

import importlib.util
import json
import shutil
import sys
import uuid
from pathlib import Path

import pytest

from app.document.file_lookup import find_file
from app.document.native_format import SCHEMA_VERSION, import_native

DATA = Path(__file__).parent / "data" / "origin_convert_v1"
CONVERTER = Path(__file__).resolve().parents[2] / "tools" / "origin_convert" / "convert.py"
FRAME_A = "table_top_frame/Frame_A.didsa"

_spec = importlib.util.spec_from_file_location("origin_convert", CONVERTER)
convert = importlib.util.module_from_spec(_spec)
sys.modules["origin_convert"] = convert  # `@dataclass` looks its module up here
_spec.loader.exec_module(convert)


@pytest.fixture
def project(tmp_path):
    """A copy of the version-1 project folder, where a test may convert in place."""
    folder = tmp_path / "Project"
    shutil.copytree(DATA, folder)
    return folder


def _load(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def _by_status(results) -> dict[str, list[str]]:
    out: dict[str, list[str]] = {}
    for result in results:
        out.setdefault(result.status, []).append(result.source.name)
    return {status: sorted(names) for status, names in out.items()}


def _convert_folder(project: Path, tmp_path: Path) -> Path:
    """`project` converted to `tmp_path/out`; the converted project folder."""
    results = convert.run([project], tmp_path / "out", in_place=False)
    assert [r for r in results if r.status == "failed"] == []
    return tmp_path / "out" / project.name


def test_the_inputs_are_version_1_and_the_backend_still_refuses_them():
    for path in DATA.rglob("*"):
        if path.is_file():
            assert _load(path)["schema_version"] == 1
    with pytest.raises(Exception):
        import_native(_load(DATA / FRAME_A))


def test_each_converted_file_is_version_2_and_imports(project, tmp_path):
    out = _convert_folder(project, tmp_path)
    files = sorted(p for p in out.rglob("*") if p.is_file())
    assert [p.relative_to(out) for p in files] == sorted(p.relative_to(project) for p in project.rglob("*") if p.is_file())
    for path in files:
        data = _load(path)
        assert data["schema_version"] == SCHEMA_VERSION == 2
        document, sketches = import_native(data)  # the backend reads it
        assert document.parts
        # O2's pass ran: every sketch carries its axis lines, as the backend exports them
        assert all("world_axis_lines" in sketch for sketch in data["sketches"]), path


def test_the_old_hidden_planes_flag_becomes_hidden_origin_items(project, tmp_path):
    out = _convert_folder(project, tmp_path)
    part = _load(out / "loose" / "SHORT_RAIL_001.DIDSAprt")["document"]["parts"][0]
    assert part["hidden_origin_items"] == ["XY", "XZ", "YZ"]
    assert "reference_planes_hidden" not in part


def test_the_originals_are_not_touched_by_out(project, tmp_path):
    before = {p: p.read_bytes() for p in project.rglob("*") if p.is_file()}
    _convert_folder(project, tmp_path)
    assert {p: p.read_bytes() for p in project.rglob("*") if p.is_file()} == before
    assert not list(project.rglob("*.v1"))


def test_a_converted_assembly_opens_its_parts(project, tmp_path):
    """The clients' open rule (`file_lookup.find_file`: the path, then the part id) finds every part each assembly of the folder places, in the converted
    folder, by its relative path: the layout is kept and the root Part ids are carried. The two assemblies place five parts between them."""
    root = _convert_folder(project, tmp_path) / "table_top_frame"
    index = [
        {"path": path.relative_to(root).as_posix(), "part_id": _load(path)["document"]["root_part_id"]}
        for path in sorted(root.glob("*.didsa"))
    ]
    by_path = {entry["path"]: entry for entry in index}
    placed = []
    for name in ("Top_and_frame.didsa", "Frame.didsa"):
        document = _load(root / name)["document"]
        for part in document["parts"]:
            for occurrence in part.get("occurrences") or []:
                if not occurrence.get("external_ref"):
                    continue
                reference = {"external_ref": occurrence["external_ref"], "ref_part_id": occurrence.get("ref_part_id")}
                answer = find_file(reference, by_path.get(occurrence["external_ref"]), index)
                assert (answer["result"], answer["via"], answer["path_mismatch"]) == ("found", "path", False), occurrence["external_ref"]
                assert answer["path"] == occurrence["external_ref"]
                part_document, _ = import_native(_load(root / answer["path"]))  # and the part itself reads
                if occurrence.get("ref_part_id"):
                    assert part_document.root_part_id == occurrence["ref_part_id"]
                placed.append(answer["path"])
    assert sorted(set(placed)) == ["Frame.didsa", "Frame_A.didsa", "Frame_B.didsa", "Table_Top.didsa"]


def test_the_layout_keeps_a_folders_name_and_files_by_their_parent(project, tmp_path):
    frame_a, loose = project / FRAME_A, project / "loose"
    # a folder keeps its own name under the common parent of the paths; a file lands at its place relative to that parent
    results = convert.run([frame_a, loose], tmp_path / "out", in_place=False)
    assert {r.destination.relative_to(tmp_path / "out").as_posix() for r in results} == {"table_top_frame/Frame_A.didsa", "loose/SHORT_RAIL_001.DIDSAprt"}
    results = convert.run([project / "table_top_frame"], tmp_path / "out2", in_place=False)
    assert {r.destination.relative_to(tmp_path / "out2").as_posix() for r in results} == {
        f"table_top_frame/{p.name}" for p in (project / "table_top_frame").iterdir()
    }
    results = convert.run([project / "table_top_frame", project / "loose"], tmp_path / "out3", in_place=False)
    assert {r.destination.relative_to(tmp_path / "out3").as_posix() for r in results} == {
        *{f"table_top_frame/{p.name}" for p in (project / "table_top_frame").iterdir()},
        "loose/SHORT_RAIL_001.DIDSAprt",
    }
    results = convert.run([frame_a], tmp_path / "out4", in_place=False)
    assert [r.destination.relative_to(tmp_path / "out4").as_posix() for r in results] == ["Frame_A.didsa"]


def test_in_place_keeps_a_v1_copy_beside_each_file(project):
    original = {p: p.read_bytes() for p in project.rglob("*") if p.is_file()}
    results = convert.run([project], None, in_place=True)
    assert _by_status(results) == {"converted": sorted(p.name for p in original)}
    for path, old_bytes in original.items():
        assert path.with_name(path.name + ".v1").read_bytes() == old_bytes  # the copy is the original, byte for byte
        assert _load(path)["schema_version"] == 2
        import_native(_load(path))
    assert not list(project.rglob("*.converting"))
    # a second run finds nothing to do and leaves the .v1 copies and the files as they are
    after = {p: p.read_bytes() for p in project.rglob("*") if p.is_file()}
    assert _by_status(convert.run([project], None, in_place=True)) == {"unchanged": sorted(p.name for p in original)}
    assert {p: p.read_bytes() for p in project.rglob("*") if p.is_file()} == after


def test_in_place_does_not_overwrite_an_existing_v1_copy(project):
    target = project / FRAME_A
    precious = b"an earlier backup"
    target.with_name("Frame_A.didsa.v1").write_bytes(precious)
    original = target.read_bytes()
    results = convert.run([target], None, in_place=True)
    assert [r.status for r in results] == ["failed"]
    assert "already exists" in results[0].detail
    assert target.read_bytes() == original  # left as it was
    assert target.with_name("Frame_A.didsa.v1").read_bytes() == precious


def test_a_version_2_file_is_left_alone(project, tmp_path):
    out = _convert_folder(project, tmp_path)
    converted = {p: p.read_bytes() for p in out.rglob("*") if p.is_file()}
    # in place, on the converted copy: nothing changes, no .v1 appears
    results = convert.run([out], None, in_place=True)
    assert {r.status for r in results} == {"unchanged"}
    assert {r.detail for r in results} == {"already version 2"}
    assert {p: p.read_bytes() for p in out.rglob("*") if p.is_file()} == converted
    # to another folder: copied across byte for byte
    again = convert.run([out], tmp_path / "again", in_place=False)
    assert {r.status for r in again} == {"unchanged"}
    for result in again:
        assert result.destination.read_bytes() == result.source.read_bytes()


def test_a_version_2_file_without_axis_lines_gets_the_sketch_pass_only(project, tmp_path):
    """A file written between O1 and O2 is version 2 and has no `world_axis_lines`: only the sketch pass runs on it. One is made here from the
    version 1 file with the key rewrite alone."""
    path = _convert_folder(project, tmp_path) / FRAME_A
    full = {sketch["id"]: sketch for sketch in _load(path)["sketches"]}
    assert any(sketch["world_axis_lines"] for sketch in full.values())
    between = tmp_path / "between" / "Frame_A.didsa"
    between.parent.mkdir()
    between.write_text(json.dumps(convert.to_version_2(_load(project / FRAME_A)), separators=(",", ":"), ensure_ascii=False), encoding="utf-8")
    assert _load(between)["schema_version"] == 2 and not any("world_axis_lines" in s for s in _load(between)["sketches"])

    results = convert.run([between], tmp_path / "fixed", in_place=False)

    assert [(r.status, r.detail) for r in results] == [("converted", "version 2, axis lines added")]
    fixed = _load(results[0].destination)
    assert fixed["schema_version"] == 2
    assert all("world_axis_lines" in sketch for sketch in fixed["sketches"])
    # the same sketches the full conversion made (the axis lines' ids are new each run, so those are compared by axis and count)
    for sketch in fixed["sketches"]:
        other = full[sketch["id"]]
        assert set(sketch["world_axis_lines"]) == set(other["world_axis_lines"])
        assert [len(sketch[key]) for key in ("points", "entities", "constraints")] == [len(other[key]) for key in ("points", "entities", "constraints")]
        assert [(p["x"], p["y"]) for p in sketch["points"] if p["id"] == sketch["origin_point_id"]] == [
            (p["x"], p["y"]) for p in other["points"] if p["id"] == other["origin_point_id"]
        ]
    import_native(fixed)


def test_a_malformed_file_is_reported_and_the_rest_go_on(project, tmp_path, capsys):
    (project / "a_not_json.didsa").write_text("{ this is not json", encoding="utf-8")
    (project / "b_empty.DIDSAprt").write_text("", encoding="utf-8")
    (project / "c_no_document.didsa").write_text('{"schema_version": 1}', encoding="utf-8")
    (project / "d_future.didsa").write_text('{"schema_version": 3, "document": {}}', encoding="utf-8")
    broken = _load(project / FRAME_A)
    broken["document"]["parts"][0]["features"][0]["type"] = "no_such_feature"
    (project / "e_unreadable.didsa").write_text(json.dumps(broken), encoding="utf-8")
    (project / "f_binary.didsa").write_bytes(b"\xff\xfe\x00\x01")
    originals = {p: p.read_bytes() for p in project.rglob("*") if p.is_file()}

    code = convert.main([str(project), "--out", str(tmp_path / "out")])

    assert code == 1  # reported, and the exit status says so, but the run went to the end
    printed = capsys.readouterr().out
    results = convert.run([project], tmp_path / "out2", in_place=False)
    failed = {r.source.name: r.detail for r in results if r.status == "failed"}
    assert set(failed) == {"a_not_json.didsa", "b_empty.DIDSAprt", "c_no_document.didsa", "d_future.didsa", "e_unreadable.didsa", "f_binary.didsa"}
    assert failed["a_not_json.didsa"].startswith("not JSON")
    assert "no schema_version and document" in failed["c_no_document.didsa"]
    assert "schema_version 3" in failed["d_future.didsa"]
    assert failed["e_unreadable.didsa"]  # the backend's own reason
    assert "6 failed" in printed and "6 converted" in printed  # the good files were converted (the six that are valid)
    assert (tmp_path / "out" / "Project" / FRAME_A).exists()
    assert not (tmp_path / "out" / "Project" / "a_not_json.didsa").exists()  # nothing written for a failure
    assert {p: p.read_bytes() for p in project.rglob("*") if p.is_file()} == originals


def test_out_never_overwrites_what_is_there(project, tmp_path):
    out = tmp_path / "out"
    assert {r.status for r in convert.run([project / FRAME_A], out, in_place=False)} == {"converted"}
    first = (out / "Frame_A.didsa").read_bytes()
    (out / "Frame_A.didsa").write_bytes(b"edited by hand")
    again = convert.run([project / FRAME_A], out, in_place=False)
    assert [r.status for r in again] == ["failed"] and "already exists" in again[0].detail
    assert (out / "Frame_A.didsa").read_bytes() == b"edited by hand" != first


def test_dry_run_writes_nothing(project, tmp_path):
    before = {p: p.read_bytes() for p in project.rglob("*") if p.is_file()}
    assert {r.status for r in convert.run([project], tmp_path / "out", in_place=False, dry_run=True)} == {"converted"}
    assert not (tmp_path / "out").exists()
    assert {r.status for r in convert.run([project], None, in_place=True, dry_run=True)} == {"converted"}
    assert {p: p.read_bytes() for p in project.rglob("*") if p.is_file()} == before


def test_dot_folders_and_other_files_are_skipped(project, tmp_path):
    (project / ".didsa-store").mkdir()
    (project / ".didsa-store" / "hidden.didsa").write_text("{}", encoding="utf-8")
    (project / "notes.txt").write_text("hello", encoding="utf-8")
    (project / "Frame_A.didsa.v1").write_text("an old copy", encoding="utf-8")
    names = {p.name for p in convert.find_files([project])}
    assert "hidden.didsa" not in names and "notes.txt" not in names and "Frame_A.didsa.v1" not in names
    assert "Frame_A.didsa" in names


def test_a_file_named_on_the_command_line_must_have_a_native_name(tmp_path):
    odd = tmp_path / "Frame_A.txt"
    odd.write_text("{}", encoding="utf-8")
    results = convert.run([odd], tmp_path / "out", in_place=False)
    assert [r.status for r in results] == ["failed"] and "not a native file name" in results[0].detail


def test_a_file_with_windows_line_ends_keeps_them(project, tmp_path):
    source = project / "loose" / "SHORT_RAIL_001.DIDSAprt"
    text = json.dumps(_load(source), indent=2, ensure_ascii=False)
    source.write_bytes(text.replace("\n", "\r\n").encode("utf-8"))
    results = convert.run([source], tmp_path / "out", in_place=False)
    assert [r.status for r in results] == ["converted"]
    written = results[0].destination.read_bytes()
    assert b"\r\n" in written and b"\n" not in written.replace(b"\r\n", b"")  # every line end is still CRLF
    assert import_native(json.loads(written))


def test_a_source_that_resolves_outside_the_given_folders_is_reported_and_the_run_goes_on(project, tmp_path, tmp_path_factory):
    elsewhere = tmp_path_factory.mktemp("elsewhere")  # (not under the common parent of what is given: `relative_to` cannot place it)
    shutil.copy2(project / "loose" / "SHORT_RAIL_001.DIDSAprt", elsewhere / "Linked.DIDSAprt")
    (project / "loose" / "Linked.DIDSAprt").symlink_to(elsewhere / "Linked.DIDSAprt")
    results = convert.run([project], tmp_path / "out", in_place=False)
    by_name = {r.source.name: r for r in results}
    assert by_name["Linked.DIDSAprt"].status == "failed"
    assert by_name["Linked.DIDSAprt"].detail  # a reason is given
    assert sorted(r.status for r in results if r.source.name != "Linked.DIDSAprt") == ["converted"] * 6  # the rest were converted


def test_a_failed_in_place_write_leaves_no_backup_to_stop_a_rerun(project, monkeypatch):
    target = project / "loose" / "SHORT_RAIL_001.DIDSAprt"
    before = target.read_bytes()

    def broken_replace(*_args, **_kwargs):
        raise OSError("disk full")

    monkeypatch.setattr(convert.os, "replace", broken_replace)
    results = convert.run([target], None, in_place=True)
    assert [r.status for r in results] == ["failed"]
    assert target.read_bytes() == before
    assert not target.with_name(target.name + ".v1").exists()
    assert not target.with_name(target.name + ".converting").exists()
    monkeypatch.undo()
    assert [r.status for r in convert.run([target], None, in_place=True)] == ["converted"]  # the rerun is not stopped


def test_a_backup_copy_that_fails_half_way_leaves_nothing_behind(project, monkeypatch):
    target = project / "loose" / "SHORT_RAIL_001.DIDSAprt"
    before = target.read_bytes()

    def half_copy(source, destination, **_kwargs):
        Path(destination).write_bytes(Path(source).read_bytes()[:10])  # a disk that fills up part-way
        raise OSError("disk full")

    monkeypatch.setattr(convert.shutil, "copy2", half_copy)
    results = convert.run([target], None, in_place=True)
    assert [r.status for r in results] == ["failed"]
    assert target.read_bytes() == before
    assert not target.with_name(target.name + ".v1").exists()
    monkeypatch.undo()
    assert [r.status for r in convert.run([target], None, in_place=True)] == ["converted"]


def test_keep_the_shape(project, tmp_path):
    """Section 12: a constraint naming the old origin Point of a sketch whose part origin projects elsewhere is moved to a new Fixed Point at the
    old place, so the sketch keeps its shape. In `Frame_A.didsa` the part origin projects to (30, 0) in one sketch and nothing names the old
    origin, so the constraint is added here."""
    path = project / FRAME_A
    data = _load(path)
    sketch = next(s for s in data["sketches"] if s["id"].startswith("b9f081b9"))
    origin = sketch["origin_point_id"]
    other = next(p["id"] for p in sketch["points"] if p["id"] != origin and (p["x"], p["y"]) == (0.0, 0.0))
    constraint_id = str(uuid.uuid4())
    sketch["constraints"].append({"id": constraint_id, "type": "coincident", "point_a_id": origin, "point_b_id": other})
    path.write_text(json.dumps(data, separators=(",", ":")), encoding="utf-8")

    results = convert.run([path], tmp_path / "out", in_place=False)

    assert [r.status for r in results] == ["converted"]
    assert len(results[0].kept) == 1 and "1 constraint CoincidentConstraint" in results[0].kept[0]
    assert "1 sketch kept its shape" in results[0].detail
    fresh = next(s for s in _load(results[0].destination)["sketches"] if s["id"] == sketch["id"])
    moved = next(c for c in fresh["constraints"] if c["id"] == constraint_id)
    assert moved["point_a_id"] != origin and moved["point_b_id"] == other  # the constraint now names a new Point
    anchor = next(p for p in fresh["points"] if p["id"] == moved["point_a_id"])
    assert (anchor["x"], anchor["y"]) == (0.0, 0.0)  # at the old origin's place
    assert any(c["type"] == "fixed" and c["fixed_point_ids"] == [anchor["id"]] for c in fresh["constraints"])
    origin_point = next(p for p in fresh["points"] if p["id"] == origin)
    assert (round(origin_point["x"], 6), round(origin_point["y"], 6)) == (30.0, 0.0)  # the origin Point moved to the projected part origin
    import_native(_load(results[0].destination))


def test_the_version_2_key_rewrite():
    """`to_version_2` on the keys no committed v1 file carries: a Revolve's `axis_ref`, a Pattern's direction, a Move Body's axis, and the hidden planes."""
    data = {
        "schema_version": 1,
        "document": {"parts": [{
            "id": "p", "hidden_reference_planes": ["XZ", "nope"],
            "features": [
                {"type": "revolve", "id": "r", "sketch_feature_id": "s", "axis_ref": "line-1", "angle_degrees": 360},
                {"type": "revolve_surface", "id": "rs", "sketch_feature_id": "s", "axis_ref": "line-2"},
                {"type": "pattern", "id": "pt", "direction_1": {"edge_ref": {"e": 1}}, "direction_2": None, "axis": {"sketch_line_ref": "l"}},
                {"type": "move_body", "id": "mb", "rotation_axis": {"edge_ref": {"e": 2}}},
            ]}, {"id": "q", "reference_planes_hidden": True, "features": []}]},
    }
    out = convert.to_version_2(data)
    revolve, surface, pattern, move = out["document"]["parts"][0]["features"]
    assert out["schema_version"] == 2
    assert revolve["axis"] == {"fixed_axis": None, "edge_ref": None, "face_ref": None, "sketch_line_ref": "line-1"} and "axis_ref" not in revolve
    assert list(revolve) == ["type", "id", "sketch_feature_id", "axis", "angle_degrees"]  # `axis` where `axis_ref` was
    assert surface["axis"]["sketch_line_ref"] == "line-2"
    assert pattern["direction_1"] == {"fixed_axis": None, "edge_ref": {"e": 1}, "face_ref": None, "sketch_line_ref": None}
    assert pattern["direction_2"] is None and pattern["axis"]["sketch_line_ref"] == "l" and pattern["axis"]["face_ref"] is None
    assert move["rotation_axis"]["edge_ref"] == {"e": 2}
    assert out["document"]["parts"][0]["hidden_origin_items"] == ["XZ"] and "hidden_reference_planes" not in out["document"]["parts"][0]
    assert out["document"]["parts"][1]["hidden_origin_items"] == ["XY", "XZ", "YZ"]  # the older all-hidden bool

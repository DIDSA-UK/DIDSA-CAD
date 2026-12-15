"""Tests of the assembly tree's reference implementation and its vectors (DIDSA-CAD `docs/assembly-tree/spec.md`).

    python -m unittest discover -s tools/assembly_tree_vectors -v      (standard library only; CI: .github/workflows/assembly-tree-vectors.yml)

The spot checks are written by hand from the spec, not read back from the generator, so a change to a rule in
reference.py that the spec does not say fails here. `test_checked_in_vectors_are_what_the_generator_writes` keeps
docs/assembly-tree/vectors.json generated: an edit by hand, or a rule change without regenerating, fails it."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import generate  # noqa: E402
import reference as ref  # noqa: E402

VECTORS = json.loads(generate.OUT.read_text())


def node(id_, part_id="p", **fields):
    out = {
        "occurrence_id": id_,
        "path": [id_],
        "external_ref": f"parts/{part_id}.didsa" if part_id else None,
        "resolved_part_id": part_id,
        "part_name": "Bolt" if part_id else None,
        "name_override": None,
        "kind": "part" if part_id else "missing",
        "fixed": False,
        "hidden": False,
        "suppressed": False,
        "constraint": None,
        "feature_count": 1,
        "cycle": False,
        "problems": None,
        "children": [],
    }
    out.update(fields)
    return out


def constraint(status, broken=0, near=0):
    return {"status": status, "dof": 0, "rigid_set": None, "broken_mates": broken, "near_mates": near}


def case(name):
    return next(c for c in VECTORS["cases"] if c["name"] == name)


class CheckedIn(unittest.TestCase):
    def test_checked_in_vectors_are_what_the_generator_writes(self):
        for path, text in generate.outputs().items():
            self.assertEqual(path.read_text(), text, f"{path} is stale or was edited by hand: run python tools/assembly_tree_vectors/generate.py")

    def test_vectors_are_self_contained(self):
        """DIDSA-VR copies the file as-is: no machine paths, every case's tree is in the file."""
        text = generate.OUT.read_text()
        for needle in ("/home/", "/tmp/", "C:\\", "backend/"):
            self.assertNotIn(needle, text)
        for c in VECTORS["cases"]:
            if c["kind"] in ("mate_names", "pattern_names"):  # their input is a listing, not a tree
                self.assertNotIn("tree", c, c["name"])
                continue
            self.assertIn(c["tree"], VECTORS["trees"], c["name"])


class Arguments(unittest.TestCase):
    """C1-3, C1-6: the generator takes only its three forms; anything else is a usage error that writes nothing."""

    def _run(self, argv):
        import contextlib
        import io
        from unittest import mock

        err = io.StringIO()
        with mock.patch.object(generate, "outputs", side_effect=AssertionError("wrote the files")), contextlib.redirect_stderr(err):
            code = generate.main(argv)
        return code, err.getvalue()

    def test_unknown_flags_and_a_bare_changed_print_the_usage(self):
        for argv in (["--help"], ["--chek"], ["--changed"], ["--check", "--changed"], ["--changed", "--check"], ["x"]):
            code, err = self._run(argv)
            self.assertEqual(code, 2, argv)
            self.assertIn("usage: generate.py", err, argv)

    def test_changed_with_a_file_lists_names(self):
        import contextlib
        import io

        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(generate.main(["--changed", str(generate.OUT)]), 0)
        self.assertEqual(out.getvalue(), "")  # the committed file against itself: nothing changed


class DisplayNames(unittest.TestCase):
    def test_order_override_part_file_ordinal(self):
        self.assertEqual(ref.base_name(node("a", name_override="Left"), 0), ("Left", "override"))
        self.assertEqual(ref.base_name(node("a", name_override="  "), 0), ("p (Bolt)", "file"))  # version 6: the file first
        self.assertEqual(ref.base_name(node("a", part_name="part-0123456789abcdef"), 0), ("p", "file"))
        self.assertEqual(ref.base_name(node("a", part_name=" P "), 0), ("p", "file"))  # the same name (trimmed, ignoring case): once
        self.assertEqual(ref.base_name(node("a", external_ref="parts/0f8e2a1c-9b7d-4e3f-8a6b-5c4d3e2f1a0b.didsa"), 0), ("Bolt", "part"))
        uuid_ref = "parts/0f8e2a1c-9b7d-4e3f-8a6b-5c4d3e2f1a0b.didsa"
        self.assertEqual(ref.base_name(node("a", part_name="", external_ref=uuid_ref), 4), ("Component 5", "ordinal"))

    def test_generated_names(self):
        for name in ("", "  ", "3f2a9c1d-7e6b-4a5c-9d8e-1f2a3b4c5d6e", "3f2a9c1d7e6b4a5c9d8e1f2a3b4c5d6e", "part-0123456789abcdef", "occ_0123456789ABCDEF00"):
            self.assertTrue(ref.looks_generated(name), name)
        for name in ("Bolt", "bolt-2", "deadbeef", "Gear (40 teeth)", "toolong-0123456789abcdef"):
            self.assertFalse(ref.looks_generated(name), name)

    def test_file_names(self):
        self.assertEqual(ref.file_base_name("parts/bolt.didsa"), "bolt")
        self.assertEqual(ref.file_base_name("lib/v1.2/clip.step.didsa"), "clip.step")
        self.assertEqual(ref.file_base_name("parts/.washer"), ".washer")
        self.assertIsNone(ref.file_base_name(None))

    def test_one_part_through_different_files_takes_the_first_name(self):
        rows = {r["key"]: r["label"] for r in case("names_one_part_through_different_files")["expected"]}
        self.assertEqual([rows[k] for k in ("r1", "r2", "r3", "r4", "r5")], ["left_arm <1>", "left_arm <2>", "left_arm <3>", "left_arm <4>", "Spare"])
        grouped = {r["key"]: r["label"] for r in case("names_one_part_through_different_files_grouped")["expected"]}
        self.assertEqual(grouped["#group:r1"], "left_arm x4")

    def test_instance_numbers(self):
        """Owner, 11 and 20 Nov: `Bolt <2>`. Numbered per Part among unnamed siblings; a renamed placement is not counted."""
        names = ref.sibling_names([node("a"), node("b", name_override="Lid"), node("c"), node("d", "q", part_name="Nut")])
        self.assertEqual([n["name"] for n in names], ["p (Bolt) <1>", "Lid", "p (Bolt) <2>", "q (Nut)"])  # version 6: the number after the bracket
        self.assertEqual([n["name"] for n in ref.sibling_names([node("a")])], ["p (Bolt)"])

    def test_file_first_with_the_part_name_in_round_brackets(self):
        """Version 6 (scope 15, answer 1): the file name, then the Part's name in round brackets when it differs."""
        self.assertEqual(ref.with_part_name("bracket", "Mount plate"), "bracket (Mount plate)")
        self.assertEqual(ref.with_part_name("bracket", " Mount plate "), "bracket (Mount plate)")  # trimmed
        self.assertEqual(ref.with_part_name("Bracket", "bracket"), "Bracket")  # differs only in case: one name
        self.assertEqual(ref.with_part_name("bracket", "part-0123456789abcdef0123"), "bracket")  # generated: left out
        self.assertEqual(ref.with_part_name("bracket", None), "bracket")  # a missing file has no Part name
        bracket = dict(external_ref="parts/bracket.didsa", part_name="Mount plate")
        twice = ref.sibling_names([node("a", "br", **bracket), node("b", "br", **bracket)])
        self.assertEqual([n["name"] for n in twice], ["bracket (Mount plate) <1>", "bracket (Mount plate) <2>"])
        # Plain Rename on a Part placed more than once names the placement (the override shows alone, unnumbered); the other keeps its name.
        renamed = ref.sibling_names([node("a", "br", **bracket), node("b", "br", name_override="Left plate", **bracket)])
        self.assertEqual([n["name"] for n in renamed], ["bracket (Mount plate)", "Left plate"])
        # One Part through a generated file name then a usable one: the first usable file names the group, the Part's name after it.
        gen = "parts/0f8e2a1c-9b7d-4e3f-8a6b-5c4d3e2f1a0b.didsa"
        shim = ref.sibling_names([node("a", "s", external_ref=gen, part_name="Shim"), node("b", "s", external_ref="parts/shim_b.didsa", part_name="Shim")])
        self.assertEqual([n["name"] for n in shim], ["shim_b (Shim) <1>", "shim_b (Shim) <2>"])
        # No usable file name in the group: the Part's name.
        self.assertEqual([n["name"] for n in ref.sibling_names([node("a", "s", external_ref=gen, part_name="Shim"), node("b", "s", external_ref=gen, part_name="Shim")])], ["Shim <1>", "Shim <2>"])

    def test_file_first_cases(self):
        rows = {r["key"]: r["label"] for r in case("file_first_names")["expected"]}
        self.assertEqual([rows[k] for k in ("m1", "m2", "m3", "c1", "g1", "#group:w1", "x1", "x2", "n1", "sub", "gone")], [
            "bracket (Mount plate) <1>", "bracket (Mount plate) <2>", "Left plate", "Cover", "Gusset", "washer (Spacer washer) x4",
            "shim_b (Shim) <1>", "shim_b (Shim) <2>", "Part 2", "frame_asm (Frame)", "spacer"])
        off = {r["key"]: r["label"] for r in case("file_first_names_grouping_off")["expected"]}
        self.assertEqual(off["w4"], "washer (Spacer washer) <4>")
        self.assertEqual(case("root_name_round_brackets")["expected"][0]["label"], "Rover (Part 1)")


class Grouping(unittest.TestCase):
    def test_more_than_three_group(self):
        four = [node(x) for x in "abcd"]
        three = [node(x) for x in "abc"]
        self.assertEqual(len(ref.sibling_items(four, True)), 1)
        self.assertEqual(len(ref.sibling_items(three, True)), 3)
        self.assertEqual(len(ref.sibling_items(four, False)), 4)

    def test_vectors_cover_grouping_on_and_off_with_four_identical_siblings(self):
        rows = [c for c in VECTORS["cases"] if c["kind"] == "rows"]
        self.assertTrue(any(c["grouping"] for c in rows) and any(not c["grouping"] for c in rows))
        self.assertTrue(any(r["kind"] == "group" and r["count"] > 3 for c in rows for r in c["expected"]))
        off = case("rover_grouping_off")["expected"]
        self.assertFalse(any(r["kind"] == "group" for r in off))
        self.assertIn("bolt (Bolt M4) <4>", [r["label"] for r in off])

    def test_group_row(self):
        rows = case("rover_wheel_group_open")["expected"]
        group = next(r for r in rows if r["kind"] == "group")
        self.assertEqual((group["label"], group["key"], group["count"]), ("bolt (Bolt M4) x4", "wheel_l/#group:b1", 4))
        members = rows[rows.index(group) + 1 : rows.index(group) + 5]
        self.assertEqual([m["label"] for m in members], ["bolt (Bolt M4) <1>", "bolt (Bolt M4) <2>", "bolt (Bolt M4) <3>", "bolt (Bolt M4) <4>"])
        self.assertTrue(all(m["depth"] == group["depth"] + 1 for m in members))


class StateSlot(unittest.TestCase):
    def test_severity_order(self):
        """Scope 9.2: missing > broken > over-constrained > unsaved > under-constrained > fixed (cycle, near and
        fully_constrained placed by this spec)."""
        self.assertEqual(ref.STATES, ["missing", "cycle", "broken", "over_constrained", "near", "unsaved", "under_constrained", "fixed", "fully_constrained", "none"])
        none = frozenset()
        unsaved = frozenset({"p"})
        self.assertEqual(ref.state_slot(node("a", None, fixed=True), unsaved), "missing")
        self.assertEqual(ref.state_slot(node("a", constraint=constraint("fully_constrained", broken=1)), unsaved), "broken")
        self.assertEqual(ref.state_slot(node("a", constraint=constraint("over_constrained")), unsaved), "over_constrained")
        self.assertEqual(ref.state_slot(node("a", constraint=constraint("over_constrained", near=1)), none), "near")
        self.assertEqual(ref.state_slot(node("a", constraint=constraint("under_constrained")), unsaved), "unsaved")
        self.assertEqual(ref.state_slot(node("a", constraint=constraint("under_constrained")), none), "under_constrained")
        self.assertEqual(ref.state_slot(node("a", fixed=True), none), "fixed")
        self.assertEqual(ref.state_slot(node("a", constraint=constraint("fully_constrained")), none), "fully_constrained")
        self.assertEqual(ref.state_slot(node("a"), none), "none")

    def test_every_state_is_in_the_vectors(self):
        seen = {r["state"] for c in VECTORS["cases"] if c["kind"] == "rows" for r in c["expected"]}
        self.assertEqual(seen, set(ref.STATES))


class Bubbles(unittest.TestCase):
    def test_collapsed_rows_count_below_open_rows_count_their_own_mates(self):
        collapsed = {r["key"]: r for r in case("rover_collapsed")["expected"]}
        self.assertEqual(collapsed["mast"]["bubble"], {"level": "error", "count": 1})  # the missing cable, three levels down
        opened = {r["key"]: r for r in case("rover_four_deep_with_features")["expected"]}
        self.assertIsNone(opened["mast"]["bubble"])
        self.assertEqual(collapsed["#mates"]["bubble"], {"level": "error", "count": 1})

    def test_error_beats_warning_beats_unsaved(self):
        self.assertEqual(ref.bubble({"error": 1, "warning": 3, "unsaved": 2}), {"level": "error", "count": 1})
        self.assertEqual(ref.bubble({"error": 0, "warning": 3, "unsaved": 2}), {"level": "warning", "count": 3})
        self.assertEqual(ref.bubble({"error": 0, "warning": 0, "unsaved": 2}), {"level": "unsaved", "count": 2})
        self.assertIsNone(ref.bubble({"error": 0, "warning": 0, "unsaved": 0}))

    def test_suppressed_subtrees_add_nothing_above(self):
        tree = VECTORS["trees"]["suppressed"]
        self.assertEqual(tree["problems"]["missing"], 0)
        self.assertEqual(tree["children"][0]["problems"]["missing"], 1)


class KeysAndRows(unittest.TestCase):
    def test_two_placements_have_distinct_keys(self):
        keys = [r["key"] for r in case("rover_both_wheels_open")["expected"]]
        self.assertIn("wheel_l/hub", keys)
        self.assertIn("wheel_r/hub", keys)
        self.assertEqual(len(keys), len(set(keys)))

    def test_every_case_has_unique_keys_and_every_row_kind_appears(self):
        kinds = set()
        for c in VECTORS["cases"]:
            if c["kind"] != "rows":
                continue
            keys = [r["key"] for r in c["expected"]]
            self.assertEqual(len(keys), len(set(keys)), c["name"])
            self.assertEqual(c["expected"][0]["kind"], "root")
            kinds |= {r["kind"] for r in c["expected"]}
        self.assertEqual(kinds, {"root", "assembly", "part", "missing", "group", "feature", "mates_folder", "patterns_folder", "origin_folder"})  # Origin under an open part row: version 6

    def test_key_formats(self):
        self.assertEqual(ref.occurrence_key(["a", "b"]), "a/b")
        self.assertEqual(ref.group_key("", "s1"), "#group:s1")
        self.assertEqual(ref.group_key("a/b", "s1"), "a/b/#group:s1")
        self.assertEqual(ref.feature_key("a/b", "f1"), "a/b#feature:f1")
        self.assertEqual(ref.feature_key("", "f1"), "#feature:f1")
        self.assertEqual(ref.folder_key("", "mates"), "#mates")

    def test_reveal_lists_the_row(self):
        for c in (c for c in VECTORS["cases"] if c["kind"] == "reveal"):
            tree = VECTORS["trees"][c["tree"]]
            rows = ref.visible_rows(tree, set(c["expected"]), c["grouping"])
            self.assertIn("/".join(c["path"]), [r["key"] for r in rows], c["name"])
        self.assertEqual(case("reveal_four_deep")["expected"], ["mast", "mast/arm", "mast/arm/head"])


class BuildTree(unittest.TestCase):
    def test_root_problems_add_up(self):
        tree = VECTORS["trees"]["rover"]
        # near: the root's 2, and the wheel's 1 once per placement (two wheels)
        self.assertEqual(tree["problems"], {"missing": 2, "cycles": 0, "broken": 1, "over_constrained": 0, "near": 4})
        self.assertEqual(VECTORS["trees"]["rover_no_status"]["problems"], {"missing": 2, "cycles": 0, "broken": None, "over_constrained": None, "near": None})

    def test_caps_and_cycles(self):
        self.assertTrue(VECTORS["trees"]["deep_capped"]["truncated_depth"])
        self.assertTrue(VECTORS["trees"]["wide_capped"]["truncated_nodes"])
        self.assertEqual(VECTORS["trees"]["wide_capped"]["node_count"], 3)
        self.assertEqual(VECTORS["trees"]["cycle"]["problems"]["cycles"], 2)

    def test_placements_count_the_whole_tree(self):
        wheel = VECTORS["trees"]["rover"]["children"][1]
        self.assertEqual(wheel["placements"], 2)
        self.assertEqual(wheel["children"][2]["placements"], 8)  # four bolts in each of two wheels


def cases_of(*kinds):
    return [c for c in VECTORS["cases"] if c["kind"] in kinds]


def rows_of(case_):
    expected = case_["expected"]
    return expected["rows"] if isinstance(expected, dict) else expected


def keys_of(name):
    return [r["key"] for r in rows_of(case(name))]


class VersionTwo(unittest.TestCase):
    """Spec sections 11 to 13 (B1). Hand-written from the spec, like the rest."""

    def test_version_and_the_36_version_1_cases_come_first(self):
        self.assertEqual(VECTORS["version"], 7)
        first = VECTORS["cases"][:36]
        self.assertTrue(all(c["kind"] in ("rows", "reveal") for c in first))
        self.assertEqual(sum(c["kind"] == "reveal" for c in first), 6)
        self.assertEqual(first[0]["name"], "rover_collapsed")
        self.assertEqual(first[-1]["name"], "reveal_inside_group_member")
        self.assertFalse(any(c["kind"] in ("rows", "reveal") for c in VECTORS["cases"][36:]))
        self.assertEqual(
            {c["kind"] for c in VECTORS["cases"]},
            {"rows", "reveal", "filter", "restore", "live_part", "live_part_filter", "live_part_restore", "level_folders", "level_folders_filter", "level_folders_restore", "mate_names", "pattern_names", "root_name", "user_folders", "user_folders_filter", "user_folders_restore", "user_folders_reveal"},
        )

    def test_the_backend_file_moved_only_with_version_5(self):
        self.assertEqual(json.loads(generate.BACKEND_OUT.read_text())["version"], 2)  # 2 (D1): `folders` on every node, one model with folders

    # --- section 11
    def test_parse_query(self):
        self.assertEqual(ref.parse_query("  Bolt   :ERRORS <2> :foo :Foo :hidden"), (["bolt", "<2>"], [":errors", ":hidden"], [":foo"]))
        self.assertEqual(ref.parse_query(""), ([], [], []))
        self.assertEqual(ref.parse_query(":"), ([], [], [":"]))

    def test_tokens_one_by_one(self):
        def row(**f):
            return {"state": "none", "hidden": False, "suppressed": False, "kind": "part", **f}

        t = ref.TOKENS
        self.assertTrue(t[":missing"](row(state="missing"), False) and not t[":missing"](row(state="cycle"), False))
        for state in ("missing", "cycle", "broken", "over_constrained", "lost_reference"):
            self.assertTrue(t[":errors"](row(state=state), False), state)
        for state in ("near", "unsaved", "moved_reference", "under_constrained", "none"):
            self.assertFalse(t[":errors"](row(state=state), False), state)
        self.assertTrue(t[":warnings"](row(state="near"), False) and t[":warnings"](row(state="moved_reference"), False))
        self.assertFalse(t[":warnings"](row(state="broken"), False))
        self.assertTrue(t[":unsaved"](row(state="unsaved"), False) and not t[":unsaved"](row(state="broken"), False))
        self.assertTrue(t[":fixed"](row(state="fully_constrained"), True) and not t[":fixed"](row(state="fixed"), False))
        self.assertTrue(t[":hidden"](row(hidden=True, state="lost_reference"), False))
        self.assertTrue(t[":suppressed"](row(suppressed=True), False))
        self.assertTrue(t[":parts"](row(kind="part"), False) and not t[":parts"](row(kind="missing"), False))
        self.assertTrue(t[":assemblies"](row(kind="assembly"), False) and not t[":assemblies"](row(kind="group"), False))
        self.assertTrue(t[":features"](row(kind="feature"), False) and not t[":features"](row(kind="part"), False))
        self.assertTrue(t[":sketches"](row(kind="feature", type="sketch"), False) and not t[":sketches"](row(kind="feature"), False))
        self.assertTrue(t[":mates"](row(kind="mate"), False) and not t[":mates"](row(kind="mates_folder"), False) and not t[":mates"](row(kind="pattern"), False))
        for state in ("lost", "broken"):
            self.assertTrue(t[":errors"](row(kind="mate", state=state), False), state)
        for state in ("near", "held"):
            self.assertTrue(t[":warnings"](row(kind="mate", state=state), False), state)
        self.assertFalse(t[":errors"](row(kind="mate", state="held"), False) or t[":warnings"](row(kind="mate", state="suppressed"), False))

    def test_deep_match_lists_ancestors_open_and_nothing_else(self):
        rows = rows_of(case("filter_deep_collapsed"))
        self.assertEqual([r["key"] for r in rows], ["", "mast", "mast/arm", "mast/arm/head", "mast/arm/head/lens"])
        self.assertEqual([r["match"] for r in rows], [False, False, False, False, True])
        self.assertEqual([r["open"] for r in rows], [True, True, True, True, False])
        self.assertTrue(rows[-1]["expandable"])  # a match with nothing below it listed: open false, expandable as usual
        self.assertEqual(keys_of("filter_ignores_open_keys"), keys_of("filter_deep_collapsed"))

    def test_a_match_in_a_group_lists_the_group_and_only_the_matching_members(self):
        rows = rows_of(case("filter_in_group"))
        self.assertEqual([r["key"] for r in rows], ["", "wheel_l", "wheel_l/#group:b1", "wheel_l/b3", "wheel_r", "wheel_r/#group:b1", "wheel_r/b3"])
        group = rows[2]
        self.assertEqual((group["kind"], group["open"], group["match"], group["bubble"], group["count"]), ("group", True, False, None, 4))
        self.assertEqual([r["depth"] for r in rows], [0, 1, 2, 3, 1, 2, 3])
        self.assertNotIn("#group", " ".join(keys_of("filter_grouping_off")))

    def test_two_terms_and_instance_numbers(self):
        self.assertEqual([r["label"] for r in rows_of(case("filter_two_terms")) if r["match"]], ["screw (Screw M3) <2>"])
        labels = [r["label"] for r in rows_of(case("filter_instance_number")) if r["match"]]
        self.assertEqual(labels, ["bolt (Bolt M4) <2>", "wheel <2>", "bolt (Bolt M4) <2>", "screw (Screw M3) <2>"])

    def test_group_and_root_labels_never_match(self):
        self.assertEqual(keys_of("filter_group_and_own_label"), [""])

    def test_only_unknown_tokens_match_nothing_and_are_listed(self):
        c = case("filter_only_unknown_token")
        self.assertEqual((c["expected"]["unknown"], [r["key"] for r in c["expected"]["rows"]]), ([":foo"], [""]))
        self.assertEqual(case("filter_unknown_token")["expected"]["unknown"], [":foo", ":bar"])
        self.assertEqual([r["key"] for r in rows_of(case("filter_unknown_token")) if r["match"]], ["mast/arm/head/lens"])

    def test_an_empty_query_is_section_7(self):
        for name, open_keys in (("filter_empty_query", {"wheel_l"}), ("filter_spaces_only", {"mast"})):
            rows = rows_of(case(name))
            self.assertTrue(all(r["match"] is False for r in rows))
            self.assertEqual([{k: v for k, v in r.items() if k != "match"} for r in rows], ref.visible_rows(VECTORS["trees"]["rover"], open_keys))

    def test_without_status_errors_finds_only_what_section_5_lists(self):
        with_status = [r["key"] for r in rows_of(case("filter_errors")) if r["match"]]
        without = [r["key"] for r in rows_of(case("filter_errors_no_status")) if r["match"]]
        self.assertEqual(without, ["mast/arm/head/cable", "batt"])
        self.assertEqual(with_status, ["mast", "mast/arm/head/cable", "batt"])

    def test_features_match_only_where_fetched(self):
        rows = rows_of(case("filter_fetched_and_unfetched_features"))
        self.assertEqual([r["key"] for r in rows if r["match"]], ["chassis#feature:g1", "mast/arm/head/lens#feature:f1"])

    def test_folders_are_listed_under_a_filter_only_with_a_matching_item(self):
        """Version 2 cases pass no items, so no Mates or Patterns folder is listed by their filters (section 14)."""
        for c in cases_of("filter", "live_part_filter", "level_folders_filter"):
            if not c["query"].strip():
                continue
            rows = rows_of(c)
            for i, r in enumerate(rows):
                if r["kind"] in ("mates_folder", "patterns_folder"):
                    self.assertTrue(i + 1 < len(rows) and rows[i + 1]["key"].startswith(r["key"] + "#item:") and rows[i + 1]["match"], f"{c['name']} {r['key']}")

    def test_listed_rows_are_open_when_something_below_is_listed(self):
        for c in cases_of("filter", "live_part_filter", "level_folders_filter"):
            rows = rows_of(c)
            if not c["query"].strip():
                continue
            for i, r in enumerate(rows):
                below = i + 1 < len(rows) and rows[i + 1]["depth"] > r["depth"]
                self.assertEqual(r["open"], below if r["key"] != "" else True, f"{c['name']} {r['key']}")
            self.assertTrue(all(r["match"] for r in rows if not r["open"] and r["key"] != ""), c["name"])

    # --- section 12
    def test_restore(self):
        kept = case("restore_keeps_what_still_exists")["expected"]
        self.assertEqual(kept, ["chassis", "wheel_l", "wheel_l/#group:b1", "mast", "#group:s1", "#mates", "#patterns"])
        self.assertEqual(case("restore_group_key_with_grouping_off")["expected"], ["wheel_l", "wheel_l/#group:b1", "#group:s1"])
        self.assertEqual(case("restore_group_that_no_longer_forms")["expected"], ["b1"])
        self.assertEqual(case("restore_row_that_can_no_longer_open")["expected"], ["l1", "l1/l2"])
        self.assertEqual(case("restore_root_is_not_stored")["expected"], ["mast"])
        self.assertEqual(case("restore_limit")["expected"], ["chassis", "wheel_l", "wheel_r"])

    def test_restore_does_not_depend_on_grouping(self):
        for c in cases_of("restore"):
            tree = VECTORS["trees"][c["tree"]]
            self.assertEqual(ref.restore(tree, c["stored"], None, c["limit"]), c["expected"], c["name"])

    # --- section 13
    def test_feature_state_most_severe_wins(self):
        self.assertEqual(ref.FEATURE_STATES, ["lost_reference", "moved_reference", "pending_detail", "rolled_back", "hidden", "none"])
        f = {"lost_reference": "gone", "moved_reference": True, "pending_detail": True, "rolled_back": True, "hidden": True}
        order = []
        while f:
            order.append(ref.feature_state(f))
            f.pop(next(iter(f)))
        self.assertEqual(order, ["lost_reference", "moved_reference", "pending_detail", "rolled_back", "hidden"])
        self.assertEqual(ref.feature_state({}), "none")
        self.assertEqual(ref.feature_state({"lost_reference": None, "moved_reference": False}), "none")
        self.assertEqual(ref.feature_state({"lost_reference": ""}), "lost_reference")  # a reason, even an empty one, is a lost reference

    def test_every_feature_state_is_in_the_vectors(self):
        seen = {r["state"] for c in cases_of("live_part") for r in c["expected"] if r["kind"] == "feature"}
        self.assertEqual(seen, set(ref.FEATURE_STATES))
        rows = {r["key"]: r for r in case("live_part_every_feature_state")["expected"]}
        self.assertEqual(rows["#feature:s_lost_moved_hidden"]["state"], "lost_reference")
        self.assertTrue(rows["#feature:s_lost_moved_hidden"]["hidden"])
        self.assertEqual(rows["#feature:s_moved_pending"]["state"], "moved_reference")
        self.assertEqual(rows["#feature:s_pending_rolled"]["state"], "pending_detail")
        self.assertEqual(rows["#feature:s_rolled_hidden"]["state"], "rolled_back")

    def test_a_part_opened_alone(self):
        rows = case("live_part_alone_collapsed")["expected"]
        self.assertEqual(
            [(r["key"], r["kind"], r["depth"], r["count"]) for r in rows][:4],
            [("", "root", 0, None), ("#origin", "origin_folder", 1, 7), ("#bodies", "bodies_folder", 1, 2), ("#planes", "planes_folder", 1, 1)],
        )
        self.assertNotIn("#surfaces", [r["key"] for r in rows])  # empty: not listed
        self.assertTrue(all(r["open"] is False for r in rows if r["kind"].endswith("_folder")))
        self.assertEqual([r["key"] for r in rows][5:], ["#feature:f1", "#feature:f2", "#feature:f3", "#feature:f4", "#feature:f5", "#rollback"])  # the bar: version 5
        empty = [r["key"] for r in case("live_part_alone_empty_folders")["expected"]]
        self.assertEqual(empty[:9], ["", "#origin", "#point:origin", "#axis:x", "#axis:y", "#axis:z", "#plane:xy", "#plane:xz", "#plane:yz"])  # Origin always; no plane features: no Planes folder
        self.assertNotIn("#planes", empty)

    def test_folder_contents_and_keys(self):
        keys = [r["key"] for r in case("live_part_alone_folders_open")["expected"]]
        self.assertEqual(
            keys[:16],
            ["", "#origin", "#point:origin", "#axis:x", "#axis:y", "#axis:z", "#plane:xy", "#plane:xz", "#plane:yz", "#bodies", "#body:b1", "#body:b2", "#planes", "#plane:feature:f3", "#curves", "#curve:c1"],
        )
        rows = {r["key"]: r for r in case("live_part_alone_folders_open")["expected"]}
        self.assertEqual((rows["#plane:xz"]["kind"], rows["#plane:xz"]["state"], rows["#plane:xz"]["hidden"]), ("default_plane", "hidden", True))
        self.assertEqual((rows["#plane:feature:f3"]["kind"], rows["#plane:feature:f3"]["type"], rows["#feature:f3"]["type"]), ("feature", "create_plane", "create_plane"))
        self.assertEqual(rows["#body:b2"]["state"], "hidden")
        self.assertEqual({r["type"] for r in rows.values() if r["kind"] != "feature"}, {None})

    def test_a_plane_feature_can_never_take_a_default_planes_key(self):
        self.assertEqual(ref.plane_feature_key("", "f3"), "#plane:feature:f3")  # always, not only for xy / xz / yz
        for plane in ("xy", "xz", "yz"):
            self.assertEqual(ref.plane_feature_key("a/b", plane), f"a/b#plane:feature:{plane}")
        for c in cases_of("live_part", "live_part_filter"):
            keys = [r["key"] for r in rows_of(c) if r["kind"] == "feature" and "#plane:" in r["key"]]
            self.assertTrue(all("#plane:feature:" in k for k in keys), c["name"])
            defaults = {r["key"] for r in rows_of(c) if r["kind"] == "default_plane"}
            self.assertFalse(defaults & set(keys), c["name"])  # no plane feature's key is a default plane's (K#plane:xy|xz|yz)
        keys = [r["key"] for r in case("live_part_plane_feature_named_xy")["expected"]]
        self.assertEqual(len(keys), len(set(keys)))

    def test_the_live_part_in_an_assembly(self):
        rows = case("live_part_three_levels_down")["expected"]
        keys = [r["key"] for r in rows]
        head = keys.index("mast/arm/head")
        self.assertEqual(
            keys[head : head + 13],
            ["mast/arm/head", "mast/arm/head#origin", "mast/arm/head/lens", "mast/arm/head/lens#origin", "mast/arm/head/lens#feature:f1", "mast/arm/head/lens#feature:f2", "mast/arm/head/lens#feature:f3", "mast/arm/head/cable", "mast/arm/head#mates", "mast/arm/head#bodies", "mast/arm/head#surfaces", "mast/arm/head#feature:h1", "mast/arm/head#feature:h2"],
        )  # Origin first (version 4); since version 3 the level's own Mates folder comes between its children and the live part's folders (section 14)
        self.assertEqual(rows[head + 1]["depth"], rows[head]["depth"] + 1)
        self.assertEqual(rows[head + 11]["depth"], rows[head]["depth"] + 1)  # features at the same depth as the children and folders
        self.assertTrue(all(r["type"] is None for r in rows if "lens#feature" in r["key"]))  # read-only names: no type
        self.assertEqual(rows[keys.index("mast/arm/head/lens#origin")]["kind"], "origin_folder")  # version 6: every open part row, live or not
        self.assertEqual(rows[-2]["key"], "#mates")  # the root's folders come before the root's own live block, which is not here
        root = case("live_part_at_root_of_assembly")["expected"]
        order = [r["key"] for r in root]
        self.assertLess(order.index("#origin"), order.index("chassis"))  # the first child, above the child occurrences
        self.assertLess(order.index("#patterns"), order.index("#bodies"))
        self.assertLess(order.index("#bodies"), order.index("#feature:f1"))

    def test_a_missing_or_unknown_live_key_adds_nothing(self):
        for name in ("live_part_key_names_no_row", "live_part_on_missing_row"):
            rows = case(name)["expected"]
            self.assertFalse(any(r["kind"].endswith("_folder") and r["kind"] not in ("mates_folder", "patterns_folder") for r in rows), name)

    def test_live_filter(self):
        errors = [r["key"] for r in rows_of(case("live_filter_lost_reference_in_collapsed_live_part")) if r["match"]]
        self.assertEqual(errors, ["mast", "mast/arm/head/cable", "mast/arm/head#feature:h2", "batt"])
        self.assertEqual([r["key"] for r in rows_of(case("live_filter_warnings_moved_reference")) if r["match"]], ["mast/arm/head#feature:h3", "cam"])
        bodies = rows_of(case("live_filter_match_inside_bodies"))
        self.assertEqual([r["key"] for r in bodies][-2:], ["mast/arm/head#bodies", "mast/arm/head#body:hb1"])
        self.assertEqual([(r["match"], r["open"]) for r in bodies][-2:], [(False, True), (True, False)])
        self.assertEqual([r["key"] for r in rows_of(case("live_filter_plane_feature_twice")) if r["match"]], ["#plane:feature:f3", "#feature:f3"])
        self.assertEqual(keys_of("live_filter_folder_label_never_matches"), [""])
        self.assertEqual([r["key"] for r in rows_of(case("live_filter_sketches")) if r["match"]], ["#feature:f1", "#feature:f4"])
        hidden = [r["key"] for r in rows_of(case("live_filter_hidden")) if r["match"]]
        self.assertEqual(hidden, ["#plane:xz", "#body:b2", "#feature:f4"])  # Origin comes first
        both = [r["key"] for r in rows_of(case("live_filter_hidden_beneath_a_worse_state")) if r["match"]]
        self.assertEqual(both, ["#feature:s_lost_moved_hidden"])
        self.assertEqual([r["key"] for r in rows_of(case("live_filter_every_state_errors")) if r["match"]], ["#feature:s_lost", "#feature:s_lost_moved_hidden"])

    def test_live_restore(self):
        self.assertEqual(case("live_restore_folder_key_and_feature_key")["expected"], ["mast/arm/head", "mast/arm/head#origin", "mast/arm/head#bodies", "mast/arm/head#surfaces"])  # the head has no plane features: Planes is not listed
        self.assertEqual(case("live_restore_without_the_live_part")["expected"], ["mast/arm/head"])

    def test_every_row_kind_and_token_is_in_the_vectors(self):
        kinds = {r["kind"] for c in VECTORS["cases"] if c["kind"] in ("live_part", "live_part_filter") for r in rows_of(c)}
        self.assertEqual(kinds, {"root", "assembly", "part", "missing", "group", "feature", "mates_folder", "patterns_folder", "origin_folder", "bodies_folder", "planes_folder", "surfaces_folder", "curves_folder", "body", "surface", "curve", "origin_point", "origin_axis", "default_plane", "rollback_bar"})  # version 7: the point and axes
        tokens = {w for c in cases_of("filter", "live_part_filter", "level_folders_filter") for w in c["query"].lower().split() if w.startswith(":")}
        self.assertTrue(set(ref.TOKENS) <= tokens, set(ref.TOKENS) - tokens)

    def test_live_rows_carry_type_and_filter_rows_carry_match(self):
        for c in VECTORS["cases"]:
            rows = rows_of(c) if c["kind"] in ("rows", "filter", "live_part", "live_part_filter", "level_folders", "level_folders_filter") else []
            for r in rows:
                self.assertEqual("type" in r, "live" in c, c["name"])
                self.assertEqual("match" in r, c["kind"] in ("filter", "live_part_filter", "level_folders_filter"), c["name"])



class VersionThree(unittest.TestCase):
    """Spec section 14 (C1): a folder per assembly level, mate and pattern item rows, `:mates`. Hand-written from the spec."""

    def test_earlier_kinds_take_no_items(self):
        """Version 2's kinds keep their inputs; only `expected` of some of them changed (C1's PR lists which)."""
        for c in VECTORS["cases"]:
            if c["kind"] in ("rows", "filter", "live_part", "live_part_filter"):
                self.assertNotIn("items", c, c["name"])  # earlier kinds take no items: their inputs did not change

    def test_item_state_order(self):
        # Owner, 25 Nov (C1 review, answer (a)): held comes before broken, as Flutter's mateFolderItems draws it.
        self.assertEqual(ref.ITEM_STATES, ["lost", "held", "broken", "near", "suppressed", "none"])
        item = {"lost": True, "status": "broken", "held": True, "suppressed": True}
        self.assertEqual(ref.item_state(item), "lost")
        self.assertEqual(ref.item_state({**item, "lost": False}), "held")  # held and broken: amber
        self.assertEqual(ref.item_state({**item, "lost": False, "held": False}), "broken")
        self.assertEqual(ref.item_state({**item, "lost": False, "held": False, "status": "near"}), "near")
        self.assertEqual(ref.item_state({**item, "lost": False, "held": True, "status": "near"}), "held")
        self.assertEqual(ref.item_state({"suppressed": True}), "suppressed")
        self.assertEqual(ref.item_state({}), "none")
        seen = {r["state"] for c in cases_of("level_folders") for r in c["expected"] if r["kind"] in ("mate", "pattern")}
        self.assertEqual(seen, set(ref.ITEM_STATES))

    def test_a_folder_under_each_placement_after_its_children(self):
        rows = case("levels_sub_assembly_placed_twice")["expected"]
        keys = [r["key"] for r in rows]
        self.assertEqual(keys[2:6], ["boom_l", "boom_l/arm", "boom_l/pin", "boom_l#mates"])
        self.assertIn("boom_r#mates", keys)
        self.assertFalse(any(k.endswith("#patterns") and k != "#patterns" for k in keys))  # the Boom has mates and no patterns
        by_key = {r["key"]: r for r in rows}
        self.assertEqual((by_key["boom_l#mates"]["depth"], by_key["boom_l#mates"]["open"], by_key["boom_l#mates"]["count"]), (2, False, 2))
        self.assertEqual(by_key["boom_l#mates"]["bubble"], {"level": "warning", "count": 2})
        self.assertIsNone(by_key["boom_l"]["bubble"])  # moved to the folder (rule 5: not twice)
        collapsed = {r["key"]: r for r in case("levels_collapsed")["expected"]}
        self.assertEqual(collapsed["boom_l"]["bubble"], {"level": "warning", "count": 2})  # collapsed: its rolled-up problems

    def test_order_under_an_open_level_children_folders_features(self):
        keys = [r["key"] for r in case("levels_three_down_every_item_state")["expected"]]
        top = keys.index("tower/mid/top")
        self.assertEqual(
            keys[top : top + 13],
            [
                "tower/mid/top", "tower/mid/top/hook", "tower/mid/top/pulley",
                "tower/mid/top#mates", "tower/mid/top#mates#item:m1", "tower/mid/top#mates#item:m2", "tower/mid/top#mates#item:m3", "tower/mid/top#mates#item:m4", "tower/mid/top#mates#item:m5",
                "tower/mid/top#patterns", "tower/mid/top#patterns#item:p1", "tower/mid/top#patterns#item:p2",
                "tower/mid/top#feature:t1",
            ],
        )
        rows = {r["key"]: r for r in case("levels_three_down_every_item_state")["expected"]}
        self.assertEqual([rows[f"tower/mid/top#mates#item:m{i}"]["state"] for i in range(1, 6)], ["none", "lost", "held", "suppressed", "broken"])
        item = rows["tower/mid/top#mates#item:m2"]
        self.assertEqual((item["kind"], item["depth"], item["bubble"], item["expandable"], item["open"], item["count"], item["path"]), ("mate", 5, None, False, False, None, None))
        self.assertEqual(rows["tower/mid/top#patterns"]["bubble"], None)
        self.assertTrue(rows["tower#patterns"]["open"])
        self.assertEqual(keys[keys.index("tower#patterns") + 1], "#mates")  # open and unfetched: nothing under it

    def test_an_unfetched_open_folder_lists_nothing(self):
        keys = [r["key"] for r in case("levels_unfetched_open_folder")["expected"]]
        self.assertEqual(keys[keys.index("boom_l#mates") + 1], "boom_r")

    def test_live_assembly_order(self):
        keys = [r["key"] for r in case("live_part_assembly_with_mates")["expected"]]
        top = keys.index("tower/mid/top")
        self.assertEqual(keys[top : top + 2], ["tower/mid/top", "tower/mid/top#origin"])  # Origin first (version 4)
        self.assertEqual(keys[top + 4 : top + 7], ["tower/mid/top#mates", "tower/mid/top#patterns", "tower/mid/top#bodies"])

    def test_filter(self):
        errors = rows_of(case("levels_filter_errors_three_down"))
        self.assertEqual(
            [r["key"] for r in errors],
            ["", "tower", "tower/mid", "tower/mid/top", "tower/mid/top/hook", "tower/mid/top/pulley", "tower/mid/top#mates", "tower/mid/top#mates#item:m2", "tower/mid/top#mates#item:m5"],
        )
        folder = errors[6]
        self.assertEqual((folder["open"], folder["match"]), (True, False))
        self.assertIsNone(errors[3]["bubble"])  # its folder is listed
        without = {r["key"]: r for r in rows_of(case("levels_filter_row_without_its_folder"))}
        self.assertNotIn("tower/mid/top#mates", without)
        self.assertEqual(without["tower/mid/top"]["bubble"], {"level": "error", "count": 3})  # keeps its level's bubble (the held mate counts as broken)
        mates = [r["key"] for r in rows_of(case("levels_filter_mates_token")) if r["match"]]
        self.assertTrue(mates and all("#mates#item:" in k for k in mates))
        self.assertFalse(any(k.startswith("boom_r") for k in (r["key"] for r in rows_of(case("levels_filter_mates_token")))))
        self.assertEqual(keys_of("levels_filter_mates_unfetched"), [""])
        self.assertEqual([r["key"] for r in rows_of(case("levels_filter_item_label")) if r["match"]], ["#mates#item:r1"])
        self.assertEqual(keys_of("levels_filter_folder_label"), [""])
        self.assertEqual([r["key"] for r in rows_of(case("levels_filter_suppressed")) if r["match"]], ["tower/mid/top#mates#item:m4", "tower/mid/top#patterns#item:p2"])
        # A held mate whose listing says broken (top's m3): held, so amber: :warnings finds it, :errors does not; the folder still counts it.
        self.assertNotIn("tower/mid/top#mates#item:m3", [r["key"] for r in errors])
        self.assertEqual([r["key"] for r in rows_of(case("levels_filter_held_and_broken")) if r["match"]], ["tower/mid/top#mates#item:m3"])
        held = {r["key"]: r for r in case("levels_three_down_every_item_state")["expected"]}
        self.assertEqual((held["tower/mid/top#mates#item:m3"]["state"], held["tower/mid/top#mates"]["bubble"]), ("held", {"level": "error", "count": 3}))
        warnings = [r["key"] for r in rows_of(case("levels_filter_warnings")) if r["match"] and "#item:" in r["key"]]
        self.assertEqual(warnings, ["boom_l#mates#item:b1", "boom_l#mates#item:b2", "boom_r#mates#item:b1", "boom_r#mates#item:b2", "tower/mid/top#mates#item:m3", "#mates#item:r3"])

    def test_restore(self):
        self.assertEqual(case("levels_restore_nested_folders")["expected"], ["boom_l#mates", "boom_r#mates", "tower/mid", "tower/mid/top#mates", "tower/mid/top#patterns", "tower#patterns", "#mates"])
        self.assertEqual(case("levels_restore_level_lost_its_mates")["expected"], ["boom_l#mates", "boom_r#mates", "tower/mid", "tower/mid/top#patterns", "tower#patterns", "#mates"])

    def test_mate_and_pattern_names(self):
        def m(type_, *midplanes):
            return {"type": type_, "references": [{"midplane": {} if mp else None} for mp in midplanes]}

        self.assertEqual(
            ref.mate_names([m("coincident", 0, 0), m("coincident", 0, 1), m("distance", 1, 0), m("coincident", 0, 0), m("parallel", 1, 1), m("rack_pinion", 0, 0), m("cam", 0, 0)]),
            ["Coincident 1", "Width 1", "Symmetric 1", "Coincident 2", "Width 2", "Rack and pinion 1", "cam 1"],
        )
        self.assertEqual(ref.mate_names([m("coincident", 1, 0, 0)]), ["Width 1"])  # Symmetric needs exactly two references
        self.assertEqual(case("mate_names")["expected"][:7], ["Coincident 1", "Width 1", "Distance 1", "Symmetric 1", "Coincident 2", "Width 2", "Symmetric 2"])
        self.assertEqual(ref.pattern_names([{"pattern_type": "linear"}, {"pattern_type": "circular"}, {"pattern_type": "linear"}]), ["Linear 1", "Circular 1", "Linear 2"])
        self.assertEqual(case("pattern_names")["expected"], ["Linear 1", "Circular 1", "Linear 2", "grid 1"])

    def test_item_and_folder_keys(self):
        self.assertEqual(ref.item_key(ref.folder_key("mast/arm", "mates"), "m3"), "mast/arm#mates#item:m3")
        self.assertEqual(ref.item_key(ref.folder_key("", "patterns"), "p1"), "#patterns#item:p1")


class VersionFour(unittest.TestCase):
    """Spec sections 3 and 13 as version 4 changes them (X6): the root row's name and the Origin folder. Hand-written from the spec.
    Version 6 (E1) puts the Part's name in round brackets: `Rover (Part 1)` (it was `Rover <Part 1>`)."""

    def test_the_root_row_name(self):
        tree = {"part_name": "Part 1"}
        self.assertEqual(ref.root_name(tree, "Rover"), "Rover (Part 1)")
        self.assertEqual(ref.root_name(tree, None), "Part 1")
        self.assertEqual(ref.root_name(tree), "Part 1")
        self.assertEqual(ref.root_name(tree, ""), "Part 1")
        self.assertEqual(ref.root_name(tree, "  "), "Part 1")
        self.assertEqual(ref.root_name({"part_name": "Rover"}, "rover"), "rover")  # the same name (ignoring case): one, the document's
        self.assertEqual(ref.root_name({"part_name": " Rover"}, "Rover "), "Rover")  # compared trimmed
        self.assertEqual(ref.root_name({"part_name": "part-0123456789abcdef0123"}, "Rover"), "Rover")  # generated: the document's alone
        self.assertEqual(ref.root_name({"part_name": ""}, "Rover"), "Rover")
        self.assertEqual(ref.root_name({"part_name": " Mast "}, "Rover"), "Rover (Mast)")  # `p` is trimmed
        self.assertEqual(ref.root_name({"part_name": "Bolt <2>"}, "Rover"), "Rover (Bolt <2>)")  # otherwise as it is

    def test_the_root_name_cases(self):
        def label(name):
            return case(name)["expected"][0]["label"]

        self.assertEqual(label("root_name_document_and_part"), "Rover (Part 1)")
        self.assertEqual(label("root_name_same_name"), "ROVER")
        self.assertEqual(label("root_name_generated_part_name"), "Rover")
        self.assertEqual(label("root_name_no_document_name"), "Part 1")
        self.assertNotIn("document_name", case("root_name_no_document_name"))
        self.assertEqual(label("root_name_blank_document_name"), "Part 1")
        self.assertEqual(label("root_name_part_name_trimmed"), "Rover (Mast)")
        self.assertEqual(label("root_name_rooted_elsewhere"), "Mast")
        self.assertEqual(label("root_name_with_open_rows"), "Field rover (Rover)")
        self.assertEqual(label("root_name_live_root"), "Rover (Part 1)")
        self.assertEqual(rows_of(case("root_name_filter_never_matches")), [{**rows_of(case("root_name_filter_never_matches"))[0]}])
        self.assertEqual(rows_of(case("root_name_filter_never_matches"))[0]["match"], False)
        # Only the root row's label moves: the rest of the rows are those of the same case without a document name.
        plain = ref.visible_rows(generate.TREES["rover"], {"mast", "mast/arm"}, True, set(), {})
        named = case("root_name_with_open_rows")["expected"]
        self.assertEqual(named[1:], plain[1:])
        self.assertEqual({**named[0], "label": "Rover"}, plain[0])

    def test_only_the_new_cases_have_a_document_name(self):
        for c in VECTORS["cases"]:
            if not c["name"].startswith("root_name"):
                self.assertNotIn("document_name", c, c["name"])  # the earlier cases pass none: the root row is `part_name`
        self.assertEqual({c["kind"] for c in VECTORS["cases"] if c["name"].startswith("root_name")}, {"root_name", "filter", "live_part"})

    def test_the_origin_folder_is_the_first_child_of_the_live_row(self):
        for name in ("live_part_alone_collapsed", "live_part_alone_empty_folders", "live_origin_no_plane_features"):
            rows = case(name)["expected"]
            self.assertEqual((rows[1]["key"], rows[1]["kind"], rows[1]["label"], rows[1]["count"], rows[1]["depth"]), ("#origin", "origin_folder", "Origin", 7, 1), name)  # version 7: seven items
        keys = [r["key"] for r in case("live_origin_first_with_children_and_mates")["expected"]]
        self.assertEqual(keys[:10], ["", "#origin", "#point:origin", "#axis:x", "#axis:y", "#axis:z", "#plane:xy", "#plane:xz", "#plane:yz", "base"])  # above the child occurrences; keys unchanged
        rows = {r["key"]: r for r in case("live_origin_first_with_children_and_mates")["expected"]}
        self.assertEqual((rows["#plane:xy"]["kind"], rows["#plane:xy"]["depth"], rows["#plane:xy"]["hidden"]), ("default_plane", 2, True))
        self.assertNotIn("#planes", rows)  # no plane features: no Planes folder
        deep = [r["key"] for r in case("live_origin_collapsed_three_levels_down")["expected"]]
        head = deep.index("mast/arm/head")
        self.assertEqual(deep[head : head + 3], ["mast/arm/head", "mast/arm/head#origin", "mast/arm/head/lens"])

    def test_planes_holds_only_the_plane_features(self):
        rows = case("live_origin_and_planes_open")["expected"]
        keys = [r["key"] for r in rows]
        self.assertEqual(keys[:12], ["", "#origin", "#point:origin", "#axis:x", "#axis:y", "#axis:z", "#plane:xy", "#plane:xz", "#plane:yz", "#bodies", "#body:ob1", "#planes"])
        planes = rows[keys.index("#planes")]
        self.assertEqual((planes["count"], planes["kind"]), (2, "planes_folder"))
        self.assertEqual(keys[keys.index("#planes") + 1 : keys.index("#planes") + 3], ["#plane:feature:o3", "#plane:feature:o4"])

    def test_origin_and_the_filter(self):
        rows = rows_of(case("live_filter_hidden_default_plane"))
        self.assertEqual([(r["key"], r["match"], r["open"]) for r in rows], [("", False, True), ("#origin", False, True), ("#plane:xy", True, False)])
        self.assertEqual(keys_of("live_filter_origin_label_never_matches"), ["", "#origin", "#point:origin"])  # version 7: the point's label
        matched = [r["key"] for r in rows_of(case("live_filter_plane_feature_in_planes")) if r["match"]]
        self.assertEqual(matched, ["#plane:xy", "#plane:xz", "#plane:yz", "#plane:feature:o3", "#plane:feature:o4", "#feature:o3", "#feature:o4"])

    def test_restore_of_an_old_planes_key(self):
        self.assertEqual(case("live_restore_old_planes_key_default_planes_only")["expected"], ["#origin", "#bodies"])
        self.assertEqual(case("live_restore_planes_key_with_plane_features")["expected"], ["#origin", "#bodies", "#planes"])
        self.assertEqual(case("live_restore_origin_key_below_the_root")["expected"], ["mast/arm/head#origin"])


class VersionFive(unittest.TestCase):
    """Spec section 15 (user folders) and section 13's rollback bar (D1). Hand-written from the spec."""

    @staticmethod
    def level(folders, children):
        return {"children": children, "folders": folders}

    def test_folder_members_skip_unknown_ids_and_take_an_id_once(self):
        children = [node("a"), node("b"), node("c")]
        tree = self.level([{"id": "f1", "name": "F", "occurrence_ids": ["c", "x", "a"]}, {"id": "f2", "name": "G", "occurrence_ids": ["a", "b"]}], children)
        self.assertEqual([(f["id"], m) for f, m in ref.folder_members(tree)], [("f1", [0, 2]), ("f2", [1])])  # sibling order; `a` in the first only

    def test_a_folder_sits_where_its_first_member_is_and_empty_ones_last(self):
        children = [node("a", "p1"), node("b", "p2"), node("c", "p3"), node("d", "p4")]
        tree = self.level([{"id": "e", "name": "Empty", "occurrence_ids": []}, {"id": "f", "name": "F", "occurrence_ids": ["d", "b"]}], children)
        items = ref.level_items(tree, True)
        self.assertEqual([i["folder"]["id"] if "folder" in i else i["node"]["occurrence_id"] for i in items], ["a", "f", "c", "e"])

    def test_a_group_never_spans_a_folders_edge(self):
        children = [node(f"b{i}") for i in range(1, 8)]  # seven bolts of one Part
        tree = self.level([{"id": "f", "name": "F", "occurrence_ids": ["b2", "b4", "b6", "b7"]}], children)
        items = ref.level_items(tree, True)
        self.assertEqual(len(items), 4)  # b1, the folder (at b2), b3, b5: three loose bolts are too few to group
        self.assertEqual([i["group"] for i in items[1]["items"]], [[1, 3, 5, 6]])  # the four inside group among themselves
        self.assertEqual([i["name"] for i in items if "node" in i], ["p (Bolt) <1>", "p (Bolt) <3>", "p (Bolt) <5>"])  # numbers count the whole level

    def test_folder_rows(self):
        rows = {r["key"]: r for r in case("folders_collapsed")["expected"]}
        keys = [r["key"] for r in case("folders_collapsed")["expected"]]
        self.assertEqual(keys, ["", "frame", "#folder:f_fast", "#folder:f_panels", "#group:b3", "drawer_l", "drawer_r", "#folder:f_elec", "#folder:f_spare", "#mates"])
        fast = rows["#folder:f_fast"]
        self.assertEqual((fast["kind"], fast["label"], fast["depth"], fast["count"], fast["path"], fast["expandable"], fast["open"]), ("folder", "Fasteners", 1, 4, None, True, False))
        self.assertEqual((rows["#folder:f_panels"]["hidden"], rows["#folder:f_panels"]["count"]), (True, 2))
        self.assertEqual((rows["#folder:f_elec"]["state"], rows["#folder:f_elec"]["bubble"], rows["#folder:f_elec"]["suppressed"]), ("missing", {"level": "error", "count": 1}, False))
        spare = rows["#folder:f_spare"]
        self.assertEqual((spare["count"], spare["expandable"], spare["state"], spare["bubble"], spare["hidden"]), (0, False, "none", None, False))
        self.assertEqual(VECTORS["trees"]["folders"]["folders"][3], {"id": "f_spare", "name": "Spares", "occurrence_ids": []})  # an id the Part does not place: left out
        self.assertEqual(VECTORS["trees"]["folders"]["folders"][1]["occurrence_ids"], ["panel_l", "panel_r"])  # the Part's occurrence order

    def test_every_node_carries_folders(self):
        def walk(n):
            self.assertIn("folders", n)
            for child in n["children"]:
                walk(child)

        for tree in VECTORS["trees"].values():
            walk(tree)

    def test_two_groups_and_a_placement_twice(self):
        keys = keys_of("folders_open_two_groups")
        self.assertEqual(keys[2:9], ["#folder:f_fast", "#group:b1", "b1", "b2", "b5", "b7", "#folder:f_panels"])
        self.assertEqual(keys[9], "#group:b3")
        rows = {r["key"]: r for r in case("folders_open_two_groups")["expected"]}
        self.assertEqual((rows["#group:b1"]["depth"], rows["b5"]["depth"], rows["b5"]["label"]), (2, 3, "bolt (Bolt M4) <5>"))
        twice = {r["key"]: r for r in case("folders_sub_assembly_placed_twice")["expected"]}
        self.assertIn("drawer_l#folder:f_hw", twice)
        self.assertIn("drawer_r#folder:f_hw", twice)
        self.assertEqual(twice["drawer_r#folder:f_hw"]["bubble"], {"level": "error", "count": 1})  # the Slide's broken mate below
        self.assertIsNone(twice["drawer_l#folder:f_hw"]["bubble"])  # open: none
        k = keys_of("folders_sub_assembly_placed_twice")
        self.assertLess(k.index("drawer_l#folder:f_hw"), k.index("drawer_l#mates"))  # Mates after the children (and their folders)

    def test_the_filter(self):
        self.assertEqual([r["key"] for r in rows_of(case("folders_filter_by_name")) if r["match"]], ["drawer_l#folder:f_hw", "drawer_r#folder:f_hw"])
        self.assertEqual(keys_of("folders_filter_member_in_group_in_folder"), ["", "#folder:f_fast", "#group:b1", "b5"])
        self.assertEqual(keys_of("folders_filter_name_and_token"), [""])
        deep = keys_of("folders_filter_member_three_levels_down")
        self.assertEqual(deep[:7], ["", "drawer_l", "drawer_l#folder:f_hw", "drawer_l/slide", "drawer_l/slide#folder:f_rails", "drawer_l/slide/rail_a", "drawer_l/slide/rail_b"])
        self.assertEqual([r["open"] for r in rows_of(case("folders_filter_folder_and_member"))], [True, False])

    def test_restore_and_reveal(self):
        self.assertEqual(case("folders_restore")["expected"], ["#folder:f_fast", "#group:b1", "#group:b3", "drawer_l", "drawer_l#folder:f_hw", "drawer_l/slide", "drawer_l/slide#folder:f_rails", "drawer_r#folder:f_hw"])
        self.assertEqual(case("folders_reveal_in_group_in_folder")["expected"], ["#folder:f_fast", "#group:b1"])
        self.assertEqual(case("folders_reveal_three_levels_down")["expected"], ["drawer_l", "drawer_l#folder:f_hw", "drawer_l/slide", "drawer_l/slide#folder:f_rails"])
        self.assertEqual(case("folders_reveal_grouping_off")["expected"], ["#folder:f_fast"])
        self.assertEqual(case("folders_reveal_loose")["expected"], [])

    def test_folders_under_the_live_root(self):
        keys = keys_of("folders_root_under_live_part")
        self.assertEqual(keys[:10], ["", "#origin", "#point:origin", "#axis:x", "#axis:y", "#axis:z", "#plane:xy", "#plane:xz", "#plane:yz", "frame"])
        self.assertEqual(keys[-1], "#rollback")

    def test_the_rollback_bar(self):
        def bar(name):
            rows = rows_of(case(name))
            keys = [r["key"] for r in rows]
            return keys.index("#rollback") if "#rollback" in keys else None, keys, rows

        at, keys, rows = bar("rollback_bar_at_the_end")
        self.assertEqual(keys[at - 1 :], ["#feature:r5", "#rollback"])
        r = rows[at]
        self.assertEqual(
            (r["kind"], r["label"], r["depth"], r["state"], r["bubble"], r["expandable"], r["open"], r["count"], r["path"], r["hidden"], r["suppressed"], r["type"]),
            ("rollback_bar", "Rollback", 1, "none", None, False, False, None, None, False, False, None),
        )
        at, keys, _ = bar("rollback_bar_before_first_rolled_back")
        self.assertEqual(keys[at - 1 : at + 2], ["#feature:r2", "#rollback", "#feature:r3"])
        self.assertEqual(keys.count("#rollback"), 1)  # never in Planes
        at, keys, _ = bar("rollback_bar_all_rolled_back")
        self.assertEqual(keys[at + 1], "#feature:r1")
        self.assertIsNone(bar("rollback_bar_no_features")[0])
        self.assertIsNone(bar("rollback_bar_filter_on")[0])
        self.assertIsNotNone(bar("rollback_bar_filter_empty_query")[0])
        deep = keys_of("rollback_bar_three_levels_down")
        i = deep.index("mast/arm/head#rollback")
        self.assertEqual(deep[i - 1 : i + 2], ["mast/arm/head#feature:h1", "mast/arm/head#rollback", "mast/arm/head#feature:h2"])
        self.assertEqual(case("rollback_bar_never_an_open_key")["expected"], ["#origin"])

    def test_a_level_the_node_cap_cut_keeps_its_folders(self):
        """Manager review of D1, item 2: drawer_r lists no children (the cap) but its Hardware folder is a row, empty, before Mates."""
        keys = keys_of("folders_node_capped_level")
        i = keys.index("drawer_r")
        self.assertEqual(keys[i : i + 3], ["drawer_r", "drawer_r#folder:f_hw", "drawer_r#mates"])
        rows = {r["key"]: r for r in case("folders_node_capped_level")["expected"]}
        self.assertEqual((rows["drawer_r#folder:f_hw"]["count"], rows["drawer_r#folder:f_hw"]["expandable"]), (0, False))
        self.assertEqual((rows["#folder:f_fast"]["count"], rows["#folder:f_panels"]["count"], rows["#folder:f_elec"]["count"]), (3, 1, 0))

    def test_the_cases_the_bar_changed_say_so(self):
        noted = {c["name"] for c in VECTORS["cases"] if c["why"].endswith(generate.BAR_NOTE)}
        self.assertEqual(len(noted), 16)  # the cases `--changed` lists against version 4
        self.assertIn("live_part_alone_collapsed", noted)
        self.assertIn("live_filter_empty_query", noted)

    def test_only_live_kinds_changed_from_version_4(self):
        """14.2: the bar moves `live_part` cases with features, a `live_part_filter` case only with an empty query, never a restore."""
        for c in VECTORS["cases"]:
            has_bar = any(r["kind"] == "rollback_bar" for r in rows_of(c)) if isinstance(c.get("expected"), (list, dict)) and c["kind"] not in ("restore", "live_part_restore", "level_folders_restore", "user_folders_restore", "reveal", "user_folders_reveal", "mate_names", "pattern_names") else False
            if has_bar:
                self.assertIn("live", c, c["name"])
                if "query" in c:
                    self.assertEqual(c["query"].split(), [], c["name"])


class VersionSix(unittest.TestCase):
    """Spec sections 3, 7 and 13 as version 6 changes them (E1, scope section 15 answers 1 and 2). Hand-written from the spec."""

    def test_every_part_row_opens_onto_its_origin(self):
        new_part = node("n", feature_count=0)
        rows = ref.visible_rows({**node("", None), "kind": "assembly", "part_id": "r", "part_name": "R", "path": [], "children": [new_part], "mates": None, "patterns": None, "folders": []}, {"n", "n#origin"})
        self.assertEqual([(r["key"], r["kind"], r["depth"]) for r in rows[1:]], [
            ("n", "part", 1), ("n#origin", "origin_folder", 2), ("n#point:origin", "origin_point", 3), ("n#axis:x", "origin_axis", 3), ("n#axis:y", "origin_axis", 3),
            ("n#axis:z", "origin_axis", 3), ("n#plane:xy", "default_plane", 3), ("n#plane:xz", "default_plane", 3), ("n#plane:yz", "default_plane", 3)])
        self.assertTrue(rows[1]["expandable"])  # no features: it can open now
        self.assertEqual((rows[2]["count"], rows[2]["state"], rows[2]["bubble"]), (7, "none", None))  # version 7: seven items
        self.assertFalse(any(r["hidden"] for r in rows))  # only the live part's planes can be hidden

    def test_origin_first_then_features_and_none_on_assemblies_or_missing_rows(self):
        keys = keys_of("origin_under_a_part_row")
        self.assertEqual(keys[keys.index("m1") : keys.index("m1") + 4], ["m1", "m1#origin", "m1#feature:fb1", "m1#feature:fb2"])
        self.assertEqual(keys[keys.index("m2") : keys.index("m2") + 2], ["m2", "m2#origin"])  # features not fetched: Origin alone
        self.assertNotIn("sub#origin", keys)  # an assembly row (not live) has none
        self.assertEqual(keys_of("origin_two_levels_down")[-11:-1], ["sub/fp", "sub/fp#origin", "sub/fp#point:origin", "sub/fp#axis:x", "sub/fp#axis:y", "sub/fp#axis:z", "sub/fp#plane:xy", "sub/fp#plane:xz", "sub/fp#plane:yz", "gone"])

    def test_the_live_and_another_placement(self):
        rows = {r["key"]: r for r in case("origin_live_and_not_live")["expected"]}
        self.assertTrue(rows["m1#plane:xy"]["hidden"])
        self.assertFalse(rows["m2#plane:xy"]["hidden"])
        self.assertIsNone(rows["m2#plane:xy"]["type"])
        self.assertNotIn("m2#rollback", rows)

    def test_filter_and_restore(self):
        matched = [r["key"] for r in rows_of(case("origin_filter_default_plane_everywhere")) if r["match"]]
        self.assertIn("sub/fp#plane:xy", matched)
        self.assertTrue(all(k.endswith("#plane:xy") for k in matched))
        point = rows_of(case("origin_filter_folder_never_matches"))
        self.assertTrue(all(r["kind"] == "origin_point" for r in point if r["match"]))  # version 7: `origin` finds the point, never the folder
        self.assertIn("sub/fp#point:origin", [r["key"] for r in point if r["match"]])
        self.assertEqual(case("origin_restore_part_rows")["expected"], ["m2#origin", "n1", "n1#origin"])


class VersionSeven(unittest.TestCase):
    """Spec sections 7, 8, 11, 12 and 13 as version 7 changes them (O3a, docs/origin-scope.md section 6). Hand-written from the spec."""

    ORIGIN = ["#point:origin", "#axis:x", "#axis:y", "#axis:z", "#plane:xy", "#plane:xz", "#plane:yz"]

    def test_the_origin_folder_holds_seven_items_in_order(self):
        rows = rows_of(case("origin_items_not_live"))
        keys = [r["key"] for r in rows]
        at = keys.index("sub/fp#origin")
        self.assertEqual(rows[at]["count"], 7)
        self.assertEqual(
            [(r["key"], r["kind"], r["label"], r["depth"]) for r in rows[at + 1 : at + 8]],
            [("sub/fp" + k, kind, label, rows[at]["depth"] + 1) for k, kind, label in zip(self.ORIGIN, ["origin_point"] + ["origin_axis"] * 3 + ["default_plane"] * 3, ["Origin point", "X axis", "Y axis", "Z axis", "XY plane", "XZ plane", "YZ plane"])],
        )
        for r in rows[at + 1 : at + 8]:
            self.assertEqual((r["state"], r["hidden"], r["bubble"], r["expandable"], r["open"], r["count"], r["path"]), ("none", False, None, False, False, None, None))

    def test_only_the_live_parts_items_can_be_hidden(self):
        rows = {r["key"]: r for r in rows_of(case("origin_items_live_some_hidden"))}
        hidden = {k for k, r in rows.items() if r["hidden"]}
        self.assertEqual(hidden, {"m1#point:origin", "m1#axis:y", "m1#plane:yz"})
        self.assertEqual(rows["m1#axis:y"]["state"], "hidden")
        self.assertEqual(rows["m1#axis:x"]["state"], "none")  # a key `origin_items_hidden` does not carry is false
        self.assertEqual({rows["m2" + k]["type"] for k in self.ORIGIN}, {None})
        self.assertTrue(rows_of(case("origin_items_live_root_axis_hidden"))[5]["hidden"])  # `#axis:z`, fifth under the root's Origin
        self.assertEqual(rows_of(case("origin_items_live_root_axis_hidden"))[5]["key"], "#axis:z")

    def test_the_filter_over_the_new_rows(self):
        matched = [r["key"] for r in rows_of(case("origin_filter_axis_everywhere")) if r["match"]]
        self.assertIn("sub/fp#axis:z", matched)
        self.assertTrue(all("#axis:" in k for k in matched))
        self.assertEqual(len(matched) % 3, 0)
        self.assertEqual([r["key"] for r in rows_of(case("origin_filter_z_axis_live")) if r["match"]], ["#axis:z"])
        hidden = [r["key"] for r in rows_of(case("origin_filter_hidden_origin_items")) if r["match"]]
        self.assertEqual([k for k in hidden if "#origin" not in k and ("#point:" in k or "#axis:" in k or "#plane:" in k)], ["m1#point:origin", "m1#axis:y", "m1#plane:yz"])
        self.assertTrue(all(r["kind"] != "origin_folder" for c in cases_of("filter", "live_part_filter") for r in rows_of(c) if r["match"]))

    def test_item_keys_are_never_open_keys(self):
        self.assertEqual(case("origin_restore_drops_item_keys")["expected"], ["m1#origin"])

    def test_new_prefixes_cannot_collide(self):
        self.assertEqual([suffix for _, suffix, _, _ in ref.ORIGIN_ITEMS], self.ORIGIN)
        self.assertFalse(any(s.startswith("#origin") for s in self.ORIGIN))  # the folder is `K#origin`; no item key starts `K#origin:`


if __name__ == "__main__":
    unittest.main()

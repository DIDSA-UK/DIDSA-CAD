import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/ai/ai_plan_detection.dart';
import 'package:didsa_cad_client/ai/ai_prompt_addons.dart';
import 'package:didsa_cad_client/ai/ai_scoping_prompt.dart';
import 'package:didsa_cad_client/ai/ai_tool_groups.dart';

/// AI Modelling: [buildAiScopingSystemPrompt] assembly - the locked/editable
/// split (`ai_system_prompt_settings_screen.dart`'s own doc comment) is a
/// real correctness requirement, not just a UI nicety: a user override must
/// never drop the plan-termination footer `detectPlanInAssistantText`
/// depends on, and add-on text must actually reach the assembled prompt.
void main() {
  test('with no override/add-ons, the prompt contains the default assistant instructions', () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, contains(defaultAssistantInstructions));
    expect(prompt, contains('## Final reply format'));
    expect(prompt, contains('## Plan shape'));
  });

  test('a custom override replaces the default assistant instructions but keeps the locked footer', () {
    final prompt = buildAiScopingSystemPrompt(assistantInstructionsOverride: 'Only ever speak in haiku.');

    expect(prompt, contains('Only ever speak in haiku.'));
    expect(prompt, isNot(contains(defaultAssistantInstructions)));
    // The mechanical termination instruction must survive any override -
    // `detectPlanInAssistantText` structurally depends on the model
    // honouring it.
    expect(prompt, contains('## Final reply format'));
    expect(prompt, contains('single fenced JSON code block'));
  });

  test('a blank override falls back to the default assistant instructions', () {
    final prompt = buildAiScopingSystemPrompt(assistantInstructionsOverride: '   ');
    expect(prompt, contains(defaultAssistantInstructions));
  });

  test('enabled add-ons are appended before the locked footer, unknown ids are silently skipped', () {
    final prompt = buildAiScopingSystemPrompt(enabledAddOns: {'sheet_metal', 'no_such_addon'});

    expect(prompt, contains(aiPromptAddOns['sheet_metal']!.text));
    expect(prompt.indexOf(aiPromptAddOns['sheet_metal']!.text), lessThan(prompt.indexOf('## Final reply format')));
  });

  test('no add-ons enabled means no add-on text appears', () {
    final prompt = buildAiScopingSystemPrompt();
    for (final addOn in aiPromptAddOns.values) {
      expect(prompt, isNot(contains(addOn.text)));
    }
  });

  test('with nothing disabled, every tool group\'s vocabulary is present and no "turned off" block appears', () {
    // `sketch3D` and `sectionCatalogue`: the 3D Sketch and Fabrications groups are only there for a backend that has them.
    final prompt = buildAiScopingSystemPrompt(sketch3D: true, sectionCatalogue: '');
    for (final group in aiToolGroups.values) {
      expect(prompt, contains(group.vocabularyText));
    }
    expect(prompt, isNot(contains('Tools currently turned off')));
  });

  test('a disabled tool group\'s vocabulary is absent and it is named in the "turned off" block', () {
    final prompt = buildAiScopingSystemPrompt(disabledToolGroups: {'loft', 'fillet_chamfer'});

    expect(prompt, isNot(contains(loftVocabularyText)));
    expect(prompt, isNot(contains(filletChamferVocabularyText)));
    expect(prompt, contains('Tools currently turned off in this app'));
    expect(prompt, contains(aiToolGroups['loft']!.label));
    expect(prompt, contains(aiToolGroups['fillet_chamfer']!.label));
    // Every other group's text is untouched.
    expect(prompt, contains(revolveVocabularyText));
    expect(prompt, contains(mirrorVocabularyText));
    expect(prompt, contains(directEditingBooleanVocabularyText));
  });

  test('an existingPartSummary appends the locked "Editing an existing Part" block, echoing the summary verbatim',
      () {
    final prompt = buildAiScopingSystemPrompt(existingPartSummary: '1. existing:feat-1 - sketch [Sketch - ...]');

    expect(prompt, contains('## Editing an existing Part'));
    expect(prompt, contains('existing:feat-1'));
    // Locked - appended after everything else but still before the
    // plan-termination footer, same placement `07`'s own locked add-ons use.
    expect(
      prompt.indexOf('## Editing an existing Part'),
      lessThan(prompt.indexOf('## Final reply format')),
    );
    // The default assistant instructions' fresh-Part sentence must not
    // contradict this mode.
    expect(prompt, isNot(contains('there is no "current part" for you to reason about')));
  });

  test('no existingPartSummary means no existing-Part block and the fresh-Part sentence stays', () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, isNot(contains('## Editing an existing Part')));
    expect(prompt, contains('there is no "current part" for you to reason about'));
  });

  test('a blank existingPartSummary is treated the same as none', () {
    final prompt = buildAiScopingSystemPrompt(existingPartSummary: '   ');
    expect(prompt, isNot(contains('## Editing an existing Part')));
  });

  test('an existingOccurrencesSummary appends a "Placed Components" section under the existing-Part block', () {
    final prompt = buildAiScopingSystemPrompt(
      existingPartSummary: '1. existing:feat-1 - sketch [Sketch - ...]',
      existingOccurrencesSummary: '1. existing:occ-a - bolt.didsa',
    );

    expect(prompt, contains('Placed Components (Occurrences already in the Assembly tree):'));
    expect(prompt, contains('1. existing:occ-a - bolt.didsa'));
  });

  test('no existingOccurrencesSummary means no "Placed Components" section even with an existingPartSummary', () {
    final prompt = buildAiScopingSystemPrompt(existingPartSummary: '1. existing:feat-1 - sketch [...]');
    expect(prompt, isNot(contains('Placed Components (Occurrences already in the Assembly tree):')));
  });

  test('existingOccurrencesSummary is ignored (no Placed Components section) without an existingPartSummary', () {
    final prompt = buildAiScopingSystemPrompt(existingOccurrencesSummary: '1. existing:occ-a - bolt.didsa');
    expect(prompt, isNot(contains('Placed Components (Occurrences already in the Assembly tree):')));
    expect(prompt, isNot(contains('## Editing an existing Part')));
  });

  test('with nothing disabled, the assembly tool group vocabulary is present', () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, contains(assemblyVocabularyText));
    expect(prompt, contains('## Assembly editing'));
  });

  test('disabling the assembly tool group removes its vocabulary and names it in the "turned off" block', () {
    final prompt = buildAiScopingSystemPrompt(disabledToolGroups: {'assembly'});
    expect(prompt, isNot(contains(assemblyVocabularyText)));
    expect(prompt, contains(aiToolGroups['assembly']!.label));
  });

  // Multi-part/assembly overhaul, Phase D2 (docs/ai-modelling/13-multi-
  // part-assembly-overhaul.md): the mate edge_selector guidance must match
  // the real, now-widened backend behavior (backend/app/document/
  // ai_plan.py's _resolve_occurrence_target_part) - it used to flatly claim
  // edge_selector never works on a placed component's own occurrence_id
  // side at all, which stopped being true once D2 shipped.
  test('mate edge_selector guidance says existing:<id> occurrences are usable, not root-only', () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, contains('existing:<id>" form (an already-real'));
    expect(prompt, isNot(contains('Only ever usable on the')));
  });

  test('the permanent-limitations text no longer flatly claims there is no multi-Part assembly support', () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, isNot(contains('no multi-Part assembly')));
    // Assembly support Phase 18 (`docs/assembly-scope.md` §6 [2]): the
    // "cannot place a brand-new component" claim is no longer true -
    // add_component now can, via the `'assembly'` tool group's own
    // vocabulary text (only present when that group is enabled).
    expect(prompt, contains('You CAN place a brand-new component'));
  });

  test('an existingPartSummary still appends the block even under a custom assistant-instructions override', () {
    final prompt = buildAiScopingSystemPrompt(
      assistantInstructionsOverride: 'Only ever speak in haiku.',
      existingPartSummary: '1. existing:feat-1 - sketch [...]',
    );
    expect(prompt, contains('Only ever speak in haiku.'));
    expect(prompt, contains('## Editing an existing Part'));
    expect(prompt, contains('## Final reply format'));
  });

  test('the locked vocabulary reference tells the model to convert non-mm/degree units itself', () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, contains('convert it to mm/degrees yourself'));
    expect(prompt, contains('never mix units'));
  });

  test('the editable default instructions include a self-consistency check before finalizing', () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, contains('Before finalizing your plan, double-check'));
    expect(prompt, contains('dimensionally wrong'));
  });

  test('the worked examples cover a revolve (axis + a construction line), not just extrude/gear', () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, contains('"kind": "revolve"'));
    expect(prompt, contains('"axis": {"sketch_line_ref": "axis"}'));
    expect(prompt, contains('"construction": true'));
  });

  group('origin scope O3b: one axis shape (docs/origin-scope.md section 9)', () {
    test('revolve, pattern and move_body describe the same axis, and the old axis_ref and "never a fixed_axis" are gone', () {
      final prompt = buildAiScopingSystemPrompt();
      expect(prompt, contains('- revolve: {local_id, kind:"revolve", sketch_feature_id, axis ({"sketch_line_ref":'));
      expect(prompt, contains('{"fixed_axis":"x"|"y"|"z"}'));
      expect(prompt, contains('a circular\n  pattern about Z: axis {"fixed_axis":"z"}'));
      expect(prompt, contains('rotation_axis (an axis, as for a Circular Pattern'));
      expect(prompt, isNot(contains('axis_ref')));
      expect(prompt, isNot(contains('never a fixed_axis')));
    });

    test('an out-of-plane fixed axis is warned about for revolve', () {
      expect(revolveVocabularyText, contains('a fixed_axis must lie in'));
      expect(revolveVocabularyText, contains('x/y on XY'));
    });

    test('origin mates and origin plane points are not taught in any mode (the hand-off stays lean)', () {
      for (final prompt in [
        buildAiScopingSystemPrompt(),
        buildAiScopingSystemPrompt(multiBodyPartMode: true),
        buildAiScopingSystemPrompt(assemblyMode: true),
        buildAiScopingSystemPrompt(assemblyMode: true, externalHandoff: true),
      ]) {
        expect(prompt, isNot(contains('fixed_point')));
        expect(prompt, isNot(contains('"axis_ref"')));
      }
    });

    test('the axis text did not grow the prompt (lengths before this change, each mode)', () {
      // Measured before O3b: 61242 / 62662 / 65155 / 67772 chars. The external hand-off alone was raised on 2026-12-22, by 1835, for what
      // an external AI cannot find out without running the app (docs/ai-modelling/15-external-ai-zip-import-findings.md). All four were
      // raised on 2026-12-24, by 1881 (the hand-off by 1892), for thin walls, draft, through all and direction (docs/extrude-scope.md).
      expect(buildAiScopingSystemPrompt().length, lessThanOrEqualTo(63123));
      expect(buildAiScopingSystemPrompt(multiBodyPartMode: true).length, lessThanOrEqualTo(64543));
      expect(buildAiScopingSystemPrompt(assemblyMode: true).length, lessThanOrEqualTo(67036));
      expect(buildAiScopingSystemPrompt(assemblyMode: true, externalHandoff: true).length, lessThanOrEqualTo(71499));
    });
  });

  test('an existingPartSummary appends a worked existing:<id> example, not just the prose rules', () {
    final prompt = buildAiScopingSystemPrompt(existingPartSummary: '1. existing:feat-1 - sketch [Sketch - ...]');
    expect(prompt, contains('Worked example'));
    expect(prompt, contains('"of": "existing:feat-abc123"'));
  });

  test('the existing:<id> worked example is absent without an existingPartSummary (locked block is conditional)',
      () {
    final prompt = buildAiScopingSystemPrompt();
    expect(prompt, isNot(contains('"of": "existing:feat-abc123"')));
  });

  test('detectPlanInAssistantText still finds a plan in a reply produced under a custom override', () {
    // The system prompt itself is never sent to `detectPlanInAssistantText`
    // (only the assistant's own reply is) - this test exists to document
    // that an override changing the *system* prompt has no bearing on
    // detection, which only ever looks at the *reply* text.
    const reply = '''
Assumptions: hole goes all the way through.

```json
{"version": 1, "steps": [{"local_id": "sk1", "kind": "sketch", "plane": "XY"}]}
```
''';
    buildAiScopingSystemPrompt(assistantInstructionsOverride: 'Only ever speak in haiku.');
    final plan = detectPlanInAssistantText(reply);
    expect(plan, isNotNull);
    expect(plan!.steps, hasLength(1));
  });

  // Multi-part/assembly overhaul, Phase A (`docs/ai-modelling/13-multi-
  // part-assembly-overhaul.md`).
  group('multiBodyPartMode', () {
    test('is absent by default', () {
      final prompt = buildAiScopingSystemPrompt();
      expect(prompt, isNot(contains(multiBodyPartVocabularyText)));
      expect(prompt, isNot(contains('Multi-body Part mode')));
    });

    test('appends multiBodyPartVocabularyText, before the locked footer, when enabled', () {
      final prompt = buildAiScopingSystemPrompt(multiBodyPartMode: true);
      expect(prompt, contains(multiBodyPartVocabularyText));
      expect(prompt.indexOf(multiBodyPartVocabularyText), lessThan(prompt.indexOf('## Final reply format')));
    });
  });

  // Multi-part/assembly overhaul, Phase D
  // (`docs/ai-modelling/13-multi-part-assembly-overhaul.md`).
  group('assemblyMode', () {
    test('is absent by default', () {
      final prompt = buildAiScopingSystemPrompt();
      expect(prompt, isNot(contains(assemblyModeVocabularyText)));
      expect(prompt, isNot(contains('## Assembly mode')));
    });

    test('appends assemblyModeVocabularyText, before the locked footer, when enabled', () {
      final prompt = buildAiScopingSystemPrompt(assemblyMode: true);
      expect(prompt, contains(assemblyModeVocabularyText));
      expect(prompt.indexOf(assemblyModeVocabularyText), lessThan(prompt.indexOf('## Final reply format')));
    });

    test('the part_manifest shape is documented, including the kind discriminator', () {
      final prompt = buildAiScopingSystemPrompt(assemblyMode: true);
      expect(prompt, contains('"kind": "part_manifest"'));
      expect(prompt, contains('type_prefix'));
    });

    test('multiBodyPartMode and assemblyMode can both be requested at once without erroring '
        '(the UI never does this, but the builder itself does not assume mutual exclusion)', () {
      final prompt = buildAiScopingSystemPrompt(multiBodyPartMode: true, assemblyMode: true);
      expect(prompt, contains(multiBodyPartVocabularyText));
      expect(prompt, contains(assemblyModeVocabularyText));
    });
  });

  // Gap-closure (`13-...md`'s own D-4/E-1): the per-part/per-assembly
  // request text `_runPartCycle`/`_runAssemblyCycle` send, moved here
  // alongside `assemblyModeVocabularyText` so the two can't drift apart.
  group('assembly-mode request text (gap-closure D-4/E-1)', () {
    test('assemblyModePartRequestText names the part index/total/name/summary', () {
      final text = assemblyModePartRequestText(index: 0, total: 2, name: 'Mounting Plate', summary: '60x40x10mm plate');
      expect(text, contains('part 1 of 2'));
      expect(text, contains('"Mounting Plate"'));
      expect(text, contains('60x40x10mm plate'));
    });

    test('assemblyModePartRetryRequestText asks for a revision, not a fresh part brief', () {
      final text = assemblyModePartRetryRequestText(name: 'Mounting Plate');
      expect(text, contains('revised plan'));
      expect(text, contains('"Mounting Plate"'));
    });

    test('assemblyModeAssemblyRequestText lists the saved parts', () {
      final text = assemblyModeAssemblyRequestText('1. PLATE_001.DIDSAprt - "Mounting Plate"');
      expect(text, contains('PLATE_001.DIDSAprt'));
    });

    test('assemblyModeAssemblyRetryRequestText asks for a revision, not a fresh assembly brief', () {
      expect(assemblyModeAssemblyRetryRequestText(), contains('revised assembly plan'));
    });

    test('assemblyModeAssemblyIntoExistingRequestText names the target file and the new parts', () {
      final text = assemblyModeAssemblyIntoExistingRequestText(
        existingAssemblyPath: 'TOP.DIDSAprt',
        partsListing: '1. PLATE_001.DIDSAprt - "Mounting Plate"',
        existingComponentsListing: '',
      );
      expect(text, contains('"TOP.DIDSAprt"'));
      expect(text, contains('PLATE_001.DIDSAprt'));
      expect(text, contains('no components placed in it'));
    });

    test('assemblyModeAssemblyIntoExistingRequestText lists already-placed components when there are any, '
        'and tells the LLM not to re-add them', () {
      final text = assemblyModeAssemblyIntoExistingRequestText(
        existingAssemblyPath: 'TOP.DIDSAprt',
        partsListing: '1. PLATE_001.DIDSAprt - "Mounting Plate"',
        existingComponentsListing: 'BRACKET_001.DIDSAprt',
      );
      expect(text, contains('BRACKET_001.DIDSAprt'));
      expect(text, contains('do not add another add_component step'));
      expect(text, isNot(contains('no components placed in it')));
    });
  });

  group('rules for exact, non-over-defined plans (B5)', () {
    test('the part rules say joined features overlap by 0.1 mm and angled geometry is written from exact values', () {
      final prompt = buildAiScopingSystemPrompt();
      expect(prompt, contains('OVERLAP by\nat least 0.1 mm - never just touch'));
      expect(prompt, contains('Write angled geometry from EXACT values'));
    });

    test('the in-app mate vocabulary and the external-hand-off guidance both say not to fix the same rotation twice', () {
      expect(buildAiScopingSystemPrompt(), contains('DO NOT FIX THE SAME ROTATION TWICE'));
      expect(assemblyModeExternalMatesGuidance, contains('Do not fix the same rotation twice'));
    });

    test('face_selector body_id may be left out whenever near is given', () {
      expect(buildAiScopingSystemPrompt(), contains('with "near" the Body whose matching face is'));
      expect(assemblyModeExternalMatesGuidance, contains('Leave out "body_id" when you give "near"'));
    });
  });
}

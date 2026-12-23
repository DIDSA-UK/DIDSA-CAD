/// 3D modelling's Send to slicer: which bodies of the open design to print. The list and its panel; `PartScreen` passes taps on.
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../api/document_api_client.dart' show AssemblyMeshDto;
import '../assembly/occurrence_visibility.dart' show applyHiddenPaths;
import '../viewport3d/keyboard_shortcuts.dart' show ToolPanelKeys;
import '../viewport3d/resizable_tool_panel.dart';
import '../viewport3d/selection_filter.dart';
import '../viewport3d/selection_hit_test.dart' show SelectionEntityKind, SelectionEntityRef;
import 'design_link.dart';
import 'incoming.dart';

/// One line of the list. [solid] is false for a surface, which has no inside to print.
typedef SendableBody = ({BodyRef ref, String name, bool shown, bool solid});

/// Every body of an assembly, once for each place it stands in. [names] are the components' by their path, joined with `/`; [rootName] is
/// what a body of the design itself is called. [hiddenPaths] are the rows hidden in the tree.
List<SendableBody> sendableBodies(AssemblyMeshDto mesh, {required String rootName, Map<String, String> names = const {}, Set<String> hiddenPaths = const {}}) {
  final bodiesOf = {for (final g in mesh.geometry) g.partId: [for (final body in g.bodies) if (!body.isCurve) body]};
  return [
    for (final place in applyHiddenPaths(mesh.instances, hiddenPaths))
      if (bodiesOf[place.partId] case final bodies?)
        for (final (i, body) in bodies.indexed)
          (
            ref: BodyRef(place.occurrencePath, body.bodyId),
            name: '${place.occurrencePath.isEmpty ? rootName : names[place.occurrencePath.join('/')] ?? 'Component'}${bodies.length > 1 ? ' ${i + 1}' : ''}',
            shown: !place.hidden && !body.hidden,
            solid: !body.isSurface,
          ),
  ];
}

/// Choosing them: all that are shown and solid, to begin with.
class SendSession extends ChangeNotifier {
  SendSession(this.design, this._read) {
    unawaited(load());
  }

  /// Only whole bodies can be tapped meanwhile.
  static const SelectionFilterState filter = SelectionFilterState(
    vertex: false,
    edge: false,
    face: false,
    body: true,
    component: false,
    sketchPoint: false,
    sketchLine: false,
    sketchCircle: false,
    sketchArc: false,
    sketchEllipse: false,
    sketchSpline: false,
    plane: false,
  );

  final OpenDesign design;
  final Future<List<SendableBody>> Function() _read;

  /// Null while they are being read.
  List<SendableBody>? bodies;
  String? problem;
  final Set<BodyRef> chosen = {};
  bool together = false;
  bool _closed = false;

  Future<void> load() async {
    problem = null;
    _tell();
    try {
      final found = await _read();
      bodies = found;
      chosen
        ..clear()
        ..addAll([for (final body in found) if (body.shown && body.solid) body.ref]);
    } catch (error) {
      problem = "Couldn't read the design: $error";
    }
    _tell();
  }

  void _tell() {
    if (!_closed) notifyListeners();
  }

  void toggle(BodyRef ref) {
    if (!(bodies?.any((body) => body.ref == ref && body.solid) ?? false)) return;
    if (!chosen.remove(ref)) chosen.add(ref);
    _tell();
  }

  void chooseAll(bool all) {
    chosen.clear();
    if (all) chosen.addAll([for (final body in bodies ?? const <SendableBody>[]) if (body.solid) body.ref]);
    _tell();
  }

  void keepTogether(bool value) {
    together = value;
    _tell();
  }

  /// A tap in the 3D view. A body of the component being edited has no path of its own there: it is at [focus].
  void tapped(SelectionEntityRef entity, List<String> focus) {
    if (entity.kind == SelectionEntityKind.body) toggle(_refOf(entity, focus));
  }

  /// A box drawn round them in the 3D view: it only adds.
  void boxed(Iterable<SelectionEntityRef> entities, List<String> focus) {
    for (final entity in entities) {
      if (entity.kind == SelectionEntityKind.body && !chosen.contains(_refOf(entity, focus))) toggle(_refOf(entity, focus));
    }
  }

  static BodyRef _refOf(SelectionEntityRef entity, List<String> focus) => BodyRef(entity.occurrenceId.isEmpty ? focus : entity.occurrenceId.split('/'), entity.bodyId);

  /// What the 3D view lights up.
  Set<SelectionEntityRef> lit(List<String> focus) => {
        for (final ref in chosen)
          SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: ref.bodyId, occurrenceId: listEquals(ref.path, focus) ? '' : ref.path.join('/')),
      };

  /// In the order of the list.
  IncomingBodies get toSend => IncomingBodies(design, [for (final body in bodies ?? const <SendableBody>[]) if (chosen.contains(body.ref)) body.ref], together: together);

  @override
  void dispose() {
    _closed = true;
    super.dispose();
  }
}

class SendPanel extends StatelessWidget {
  const SendPanel({super.key, required this.session, required this.onSend, required this.onOpenSlicer, required this.onCancel, this.rolledBack = 0});

  final SendSession session;
  final VoidCallback onSend;

  /// To the slicer with nothing: to see whether parts there have a newer version.
  final VoidCallback onOpenSlicer;
  final VoidCallback onCancel;

  /// How many features are rolled back. The slicer gets the whole design, as an export does.
  final int rolledBack;

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: session, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final bodies = session.bodies, chosen = session.chosen.length;
    final small = TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant);
    final solids = bodies?.where((body) => body.solid).length ?? 0;
    return ResizableToolPanel(
      title: 'Send to slicer',
      child: Column(
        key: const ValueKey('send-panel'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ToolPanelKeys(onConfirm: chosen == 0 ? null : onSend, onCancel: onCancel),
          Text('Tap the parts to print, or choose them here.', style: small),
          if (session.problem case final problem?) ...[
            Text(problem, key: const ValueKey('send-problem'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
            Align(alignment: Alignment.centerLeft, child: TextButton(onPressed: session.load, child: const Text('Try again'))),
          ] else if (bodies == null)
            const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()))
          else if (bodies.isEmpty)
            const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: Text('There is nothing to print in this design yet.')),
          if (solids > 1)
            Wrap(
              children: [
                TextButton(key: const ValueKey('send-all'), onPressed: chosen < solids ? () => session.chooseAll(true) : null, child: const Text('All')),
                TextButton(key: const ValueKey('send-none'), onPressed: chosen > 0 ? () => session.chooseAll(false) : null, child: const Text('None')),
              ],
            ),
          for (final (i, body) in (bodies ?? const <SendableBody>[]).indexed)
            CheckboxListTile(
              key: ValueKey('send-body-$i'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: session.chosen.contains(body.ref),
              onChanged: body.solid ? (_) => session.toggle(body.ref) : null,
              title: Text(body.name),
              subtitle: !body.solid
                  ? const Text('A surface, not a solid, so it cannot be printed')
                  : body.shown
                      ? null
                      : const Text('Hidden'),
            ),
          if (chosen > 1)
            SwitchListTile(
              key: const ValueKey('send-together'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              value: session.together,
              onChanged: session.keepTogether,
              title: const Text('Keep together'),
              subtitle: const Text('Side by side as they are in the design. Each still stands on the plate.'),
            ),
          if (rolledBack > 0) Text('The slicer gets the whole design, with the $rolledBack rolled-back ${rolledBack == 1 ? 'feature' : 'features'}.', style: small),
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            children: [
              TextButton(key: const ValueKey('send-open-only'), onPressed: onOpenSlicer, child: const Text('Just open the slicer')),
              TextButton(key: const ValueKey('send-cancel'), onPressed: onCancel, child: const Text('Cancel')),
              FilledButton(key: const ValueKey('send-ok'), onPressed: chosen == 0 ? null : onSend, child: Text(chosen > 1 ? 'Send $chosen parts' : 'Send')),
            ],
          ),
        ],
      ),
    );
  }
}

/// "View Complex Mesh" - an on-device-only viewer for photogrammetry-scale
/// STL/OBJ/glTF files (millions of triangles, hundreds of MB), reached
/// without ever connecting to a server (see `connection_screen.dart`'s entry
/// button). Unlike `PartScreen`'s `ImportFeature` pipeline (which round-trips
/// a file through the backend to build a real/triangulation-only OCCT
/// `TopoDS_Shape` so it can live in the Feature/Body graph), this is a
/// read-only viewer with no Feature history, no Boolean-op ambitions, and no
/// OCCT dependency at all - see `mesh_data.dart`'s own top-of-file doc
/// comment for why that means it never needs the network round-trip (or its
/// 15s timeout) in the first place.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_scene/scene.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../home/home_theme.dart' show pushHomeRoute;
import '../slicer/slicer_screen.dart';
import '../viewport3d/gpu_unavailable.dart';
import '../storage/picked_file.dart' show localPathForPickedFile;
import '../viewport3d/keyboard_shortcuts.dart';
import '../viewport3d/controls_preferences.dart';
import '../viewport3d/mouse_navigation.dart';
import '../viewport3d/orbit_camera.dart';
import '../viewport3d/scene_controls_panel.dart';
import '../viewport3d/scene_preferences.dart';
import '../viewport3d/triad.dart';
import '../viewport3d/view_preferences.dart';
import '../viewport3d/svg_icon.dart';
import 'brep_convert.dart';
import 'mesh_data.dart';
import 'mesh_viewer_preferences.dart';
import 'mesh_viewer_render.dart';
import 'send_mesh.dart';

class MeshViewerScreen extends StatefulWidget {
  const MeshViewerScreen({super.key});

  @override
  State<MeshViewerScreen> createState() => _MeshViewerScreenState();
}

enum _LoadStage { idle, decoding, buildingMaterial, ready }

class _DecodeRequest {
  final String path;
  final String extension;
  final int maxTriangles;

  /// F-5: a STEP / IGES file the server already turned into a `.glb`: decoded from these bytes (as 'glb') instead of reading [path].
  final Uint8List? convertedGlb;
  const _DecodeRequest(this.path, this.extension, this.maxTriangles, {this.convertedGlb});
}

/// Runs off the main isolate via [compute] - decode alone can be a
/// multi-second, main-thread-blocking operation for a large photogrammetry
/// file. `maxTriangles` (from [MeshViewerPreferences], a user-adjustable
/// setting - see that class's own doc comment) decimates *during* decode
/// (see `mesh_data.dart`'s own doc comment on `decodeStl`) rather than fully
/// decoding then shrinking afterward - a real on-device crash-to-home-screen
/// on a very large `.glb` confirmed the old "decode everything, decimate
/// after" approach could exhaust memory before decimation ever got a chance
/// to run. Only the already-bounded result ever has to cross back over the
/// isolate boundary either way.
///
/// Reads [_DecodeRequest.path] itself (via [File.readAsBytesSync], fine
/// here since this already runs off the main isolate) rather than taking
/// pre-read bytes - a real on-device crash log confirmed the previous
/// "pick and read the whole file as bytes, pass them in" approach was
/// the actual cause of a reported crash: `file_picker` reads the whole file
/// into a Java byte array *and* re-encodes it through a Flutter
/// `MethodChannel`'s `StandardMessageCodec` (a growable `ByteArrayOutputStream`
/// that doubles its buffer as it copies the file's bytes into the platform-
/// channel reply envelope) to hand it to Dart - for a large enough file, that
/// briefly needs roughly *twice* the file's size on Android's default (and
/// fairly small, ~256 MiB) Java heap, well before this app's own Dart-side
/// code ever runs. The actual crash: `java.lang.OutOfMemoryError: Failed to
/// allocate a 150384072 byte allocation ... growth limit 268435456` inside
/// `StandardMessageCodec.writeValue` / `ByteArrayOutputStream.grow`, not
/// anywhere in this app's own decode or texture code. Reading the file by
/// its own path via `dart:io` instead avoids the platform channel (and the
/// Java heap it's bound by) for the file's actual bytes entirely - the
/// picker only ever hands over a short path string.
(DecodedMesh mesh, int originalTriangleCount) _decodeAndDecimate(_DecodeRequest request) {
  final bytes = request.convertedGlb ?? File(request.path).readAsBytesSync();
  final mesh = switch (request.convertedGlb != null ? 'glb' : request.extension) {
    'stl' => decodeStl(bytes, maxTriangles: request.maxTriangles),
    'ply' => decodePly(bytes, maxTriangles: request.maxTriangles),
    'obj' => decodeObj(String.fromCharCodes(bytes), maxTriangles: request.maxTriangles),
    'gltf' || 'glb' => decodeGltf(bytes, maxTriangles: request.maxTriangles),
    _ => throw MeshImportError('Unsupported file extension: ${request.extension}'),
  };
  return (mesh, mesh.sourceTriangleCount);
}

/// Runs [applyUpAxis] then [applyMirror] off the main isolate via [compute] -
/// a photogrammetry-scale mesh can still have millions of vertices even
/// after decimation, and this needs to re-run every time the View menu's "Up
/// axis"/"Mirror" toggles change (not just once at load), so it can't assume
/// it's cheap enough for the main thread. Both corrections are combined into
/// one isolate hop (rather than separate [compute] calls) to avoid copying
/// the whole position/normal arrays repeatedly for a single toggle change.
/// Takes a record (rather than each function's own positional parameters)
/// since [compute] only passes a single argument to its isolate entry point.
///
/// **2026-07-22**: no longer runs [applyRenderMirrorCorrection] - on-device
/// feedback (a model rendering mirrored in the Mesh Viewer specifically,
/// right after the Part Modeller's own root-cause camera fix landed) traced
/// straight to this. `applyRenderMirrorCorrection` was built on the same
/// diagnosis `viewport3d/mesh_geometry.dart`'s `renderMirrorCorrectedMesh`
/// was - since disproven and reverted there (see `docs/status.md`'s
/// "the real root cause found" entry): the actual bug was a confirmed,
/// genuine mirror in `flutter_scene`'s own `PerspectiveCamera` view-matrix
/// construction, shared by every viewport in this app, `OrbitCamera`
/// included - fixed once at its root (`FixedPerspectiveCamera`), not by
/// negating any mesh's own data. Running this extra, now-unneeded world-Z
/// negation on top of the now-fixed camera reintroduced exactly the mirror
/// it used to (coincidentally, for whichever camera pose the original
/// diagnosis happened to test at) cancel out. [applyUpAxis]/[applyMirror]
/// are untouched - both were independently validated against real file
/// bytes and a ground-truth Python-rendered comparison, entirely outside
/// this app's own camera/GPU pipeline, so neither was ever entangled with
/// the camera bug.
DecodedMesh _applyCorrectionsIsolate((DecodedMesh, MeshUpAxis, bool) args) =>
    applyMirror(applyUpAxis(args.$1, args.$2), args.$3);

/// Runs the actual [MeshExportFormat.stl]/[MeshExportFormat.glb] byte
/// encoding off the main isolate via [compute] - `encodeMeshAsStl`/
/// `encodeMeshAsGlb` are pure CPU-bound loops over a photogrammetry-scale
/// mesh's whole position/normal/UV arrays, the same "don't block the main
/// thread" reasoning as [_decodeAndDecimate]. Takes the mesh *after*
/// [reencodeMeshTexturesForExport] has already run (that part needs
/// `dart:ui`, which isn't available off the main isolate, so it can't be
/// folded into this same [compute] call - see `_exportMesh`, which does
/// both steps in sequence).
Uint8List _encodeMeshIsolate((DecodedMesh, MeshExportFormat) args) =>
    args.$2 == MeshExportFormat.stl ? encodeMeshAsStl(args.$1) : encodeMeshAsGlb(args.$1);

class _MeshViewerScreenState extends State<MeshViewerScreen> {
  _LoadStage _stage = _LoadStage.idle;
  String? _error;

  /// True only while [_exportMesh] is running - a separate flag rather than
  /// another [_LoadStage] value, since exporting happens *after* the mesh is
  /// already [_LoadStage.ready], not instead of it.
  bool _exporting = false;

  /// The raw decode result, exactly as [decodeStl]/[decodeObj]/[decodeGltf]
  /// produced it - never mutated. [_mesh] (below) is always derived from
  /// this by applying [_upAxis]/[_mirror], so toggling either View menu
  /// choice can re-derive a fresh [_mesh] without re-picking/re-decoding the
  /// file.
  DecodedMesh? _rawMesh;

  /// [_rawMesh] with [_upAxis] and [_mirror] applied - what's actually
  /// rendered/queried for triangle counts and material info (unaffected by
  /// either choice, carried straight through by [applyUpAxis]/[applyMirror]).
  DecodedMesh? _mesh;
  int? _originalTriangleCount;
  String? _fileName;

  /// The file [_rawMesh] came from: what Send to slicer sends, since [_mesh] may be thinned.
  ShownFile? _shown;

  /// View menu's "Up axis" toggle - see `mesh_data.dart`'s own doc comment
  /// on [MeshUpAxis]/[applyUpAxis] for why this needs to be a manual
  /// per-file choice. Seeded from [MeshViewerPreferences.upAxis] (the
  /// device/pipeline-wide default, set from the mesh viewer settings
  /// screen) in [_loadScenePrefs], and itself written back there on every
  /// change - so the last file you corrected becomes the new default for
  /// the next one, the same "live change also persists" convention
  /// [ScenePreferences]'s own sliders already use.
  MeshUpAxis _upAxis = MeshViewerPreferences.defaultUpAxis;

  /// View menu's "Mirror" toggle - see `mesh_data.dart`'s own doc comment on
  /// [applyMirror] for the real file (a Blender-exported drone
  /// photogrammetry scan) confirmed to need this. Same
  /// seed-from-/persist-to-[MeshViewerPreferences] convention as [_upAxis].
  bool _mirror = MeshViewerPreferences.defaultMirror;

  /// Scene/material appearance controls - shared with the main Part viewport
  /// via [ViewPreferences]/[ScenePreferences] (see `scene_preferences.dart`'s
  /// own doc comment for why base colour reuses [ViewPreferences] rather than
  /// a separate field), loaded in [initState] below.
  String _bodyColourHex = ViewPreferences.defaultBodyColourHex;
  double _roughness = ScenePreferences.defaultRoughness;
  double _lightIntensity = ScenePreferences.defaultLightIntensity;
  double _emissiveIntensity = ScenePreferences.defaultEmissiveIntensity;

  /// "Facets" (filled faces) and "Mesh" (wireframe overlay) View-menu
  /// toggles - session-only (not persisted), defaulting to this viewer's
  /// pre-existing behaviour (facets on, no wireframe). See
  /// [buildMeshViewerWireframeNode]'s own doc comment for why wireframe is
  /// unavailable above [kMaxWireframeTriangles].
  bool _showFacets = true;
  bool _showWireframe = false;

  static const _supportedExtensions = kViewerExtensions;

  @override
  void initState() {
    super.initState();
    _loadScenePrefs();
  }

  /// Mirrors `PartScreen._loadViewPreferences`'s own "don't block the first
  /// frame on a shared_preferences read" pattern - not awaited from
  /// [initState].
  Future<void> _loadScenePrefs() async {
    await ViewPreferences.load();
    await ScenePreferences.load();
    await ControlsPreferences.load();
    await MeshViewerPreferences.load();
    if (!mounted) return;
    setState(() {
      _bodyColourHex = ViewPreferences.bodyColourHex;
      _roughness = ScenePreferences.roughness;
      _lightIntensity = ScenePreferences.lightIntensity;
      _emissiveIntensity = ScenePreferences.emissiveIntensity;
      _upAxis = MeshViewerPreferences.upAxis;
      _mirror = MeshViewerPreferences.mirror;
    });
  }

  @override
  void dispose() {
    _shown?.close();
    super.dispose();
  }

  /// [applyUpAxis]/[applyMirror]'s combined async, off-main-isolate wrapper -
  /// shared by [_pickAndLoad] (applied once, right after decode),
  /// [_onUpAxisChanged], and [_onMirrorChanged] (re-applied to the same
  /// [_rawMesh] whenever either View menu toggle changes, with no need to
  /// re-pick/re-decode the file).
  Future<DecodedMesh> _applyCorrectionsTo(DecodedMesh rawMesh) =>
      compute(_applyCorrectionsIsolate, (rawMesh, _upAxis, _mirror));

  /// View menu's "Up axis" toggle - see `mesh_data.dart`'s own doc comment
  /// on [MeshUpAxis] for the real-world bug this exists to correct. Rebuilds
  /// [_mesh] from the unchanged [_rawMesh] (no re-decode needed) and lets
  /// `_MeshViewerViewport` notice the new [DecodedMesh] instance and rebuild
  /// its geometry accordingly - the existing [_materials] stay as they are,
  /// since a texture doesn't depend on vertex orientation.
  Future<void> _onUpAxisChanged(MeshUpAxis axis) async {
    setState(() => _upAxis = axis);
    await MeshViewerPreferences.setUpAxis(axis);
    final rawMesh = _rawMesh;
    if (rawMesh == null) return;
    final corrected = await _applyCorrectionsTo(rawMesh);
    if (!mounted || _rawMesh != rawMesh) return;
    setState(() => _mesh = corrected);
  }

  /// View menu's "Mirror" toggle - see `mesh_data.dart`'s own doc comment on
  /// [applyMirror] for the real-world bug this exists to correct. Identical
  /// shape to [_onUpAxisChanged], just toggling the other correction.
  Future<void> _onMirrorChanged(bool mirror) async {
    setState(() => _mirror = mirror);
    await MeshViewerPreferences.setMirror(mirror);
    final rawMesh = _rawMesh;
    if (rawMesh == null) return;
    final corrected = await _applyCorrectionsTo(rawMesh);
    if (!mounted || _rawMesh != rawMesh) return;
    setState(() => _mesh = corrected);
  }

  /// Whether `_materials[index]` has its own base-color texture - a real
  /// photogrammetry glTF's per-primitive [DecodedMesh.materialGroups] entry
  /// if present, else (STL/OBJ, or a single-primitive glTF) [_mesh]'s own
  /// top-level [DecodedMesh.textureBytes] for `index == 0`. Drives whether
  /// [_applyMaterialParams] overwrites that material's `baseColorFactor`
  /// with the user's swatch colour (untextured) or leaves it white
  /// (textured - see [buildMeshViewerMaterial]'s own doc comment on why).
  bool _hasTextureForMaterial(int index) {
    final groups = _mesh?.materialGroups;
    if (groups != null && groups.isNotEmpty) return groups[index].textureBytes != null;
    return _mesh?.textureBytes != null;
  }

  /// Applied both when the Scene sheet changes a value live and once right
  /// after a new mesh's materials are built, so a file picked *after* the
  /// user already dialed in a look doesn't reset to plain white/defaults -
  /// unlike `PartViewport` (which rebuilds a fresh material every
  /// `_syncMeshNode` call), this viewer holds one long-lived
  /// [PhysicallyBasedMaterial] instance per material group of the loaded
  /// mesh (see [DecodedMesh.materialGroups]) and mutates each one's fields
  /// directly, since nothing else about the Node/geometry needs to change
  /// when only the materials' appearance does.
  void _applyMaterialParams() {
    final materials = _materials;
    if (materials == null) return;
    for (var i = 0; i < materials.length; i++) {
      final hasTexture = _hasTextureForMaterial(i);
      materials[i]
        ..baseColorFactor = hasTexture ? vm.Vector4(1, 1, 1, 1) : vector4FromHex(_bodyColourHex)
        ..roughnessFactor = _roughness
        ..metallicFactor = ScenePreferences.fixedMetallic
        ..emissiveFactor = vm.Vector4(_emissiveIntensity, _emissiveIntensity, _emissiveIntensity, 1);
    }
  }

  Future<void> _onBaseColourChanged(String hex) async {
    setState(() {
      _bodyColourHex = hex;
      _applyMaterialParams();
    });
    await ViewPreferences.setBodyColourHex(hex);
  }

  Future<void> _onRoughnessChanged(double value) async {
    setState(() {
      _roughness = value;
      _applyMaterialParams();
    });
    await ScenePreferences.setRoughness(value);
  }

  Future<void> _onLightIntensityChanged(double value) async {
    setState(() => _lightIntensity = value);
    await ScenePreferences.setLightIntensity(value);
  }

  Future<void> _onEmissiveIntensityChanged(double value) async {
    setState(() {
      _emissiveIntensity = value;
      _applyMaterialParams();
    });
    await ScenePreferences.setEmissiveIntensity(value);
  }

  void _openScenePanel() {
    showScenePrefsSheet(
      context,
      baseColourHex: _bodyColourHex,
      onBaseColourChanged: _onBaseColourChanged,
      roughness: _roughness,
      onRoughnessChanged: _onRoughnessChanged,
      lightIntensity: _lightIntensity,
      onLightIntensityChanged: _onLightIntensityChanged,
      emissiveIntensity: _emissiveIntensity,
      onEmissiveIntensityChanged: _onEmissiveIntensityChanged,
    );
  }

  /// `FileType.custom` + `allowedExtensions` was greying out everything but
  /// `.stl` on-device - Android's SAF file-picker filters by MIME type, and
  /// none of these four extensions map to a standard registered MIME type,
  /// so `file_picker`'s extension-to-MIME lookup only reliably enables the
  /// first one. `FileType.any` shows every file (nothing greyed out), and
  /// the extension is validated after picking instead - `_decodeAndDecimate`
  /// already rejects an unsupported one with a clear `MeshImportError`, so
  /// this trades a slightly less curated OS picker dialog for actually being
  /// able to select the other three formats at all.
  ///
  /// Deliberately never reads the whole file into memory in the main
  /// isolate - a real on-device crash log confirmed that reading it all as
  /// bytes through a Flutter `MethodChannel` reply (on Android's small
  /// default Java heap) was the actual cause of a reported crash-to-home-
  /// screen on a large file - see `_decodeAndDecimate`'s own doc comment for
  /// the exact stack trace. A real local path is read directly via `dart:io`
  /// inside [_decodeAndDecimate]'s own background isolate instead. With
  /// file_picker 13 the path can be null (a `content://` pick on Android):
  /// `localPathForPickedFile` then streams the file into the temp directory
  /// and that copy's path is used, so the whole file is still never held in
  /// memory at once.
  Future<void> _pickAndLoad() async {
    final file = await FilePicker.pickFile(type: FileType.any);
    if (file == null) return;
    // `path` is null for a `content://` pick on Android (e.g. a cloud provider): copy it to a temp file, streamed.
    final String path;
    try {
      path = await localPathForPickedFile(file);
    } catch (error) {
      setState(() => _error = 'Could not access "${file.name}": $error');
      return;
    }
    final extension = (file.extension ?? '').toLowerCase();
    if (!_supportedExtensions.contains(extension)) {
      setState(() => _error = 'Unsupported file type ".$extension" - pick an STL, OBJ, PLY, glTF, GLB, STEP or IGES file.');
      return;
    }

    setState(() {
      _stage = _LoadStage.decoding;
      _error = null;
      _rawMesh = null;
      _mesh = null;
      _fileName = file.name;
    });

    try {
      Uint8List? converted;
      if (needsServer(extension)) {
        // F-5: a B-rep file is tessellated by the saved server (read by path, not through the platform channel: see _decodeAndDecimate's crash note).
        converted = await convertBrepToGlb(bytes: await File(path).readAsBytes(), extension: extension);
      }
      final (decoded, originalTriangleCount) = await compute(
        _decodeAndDecimate,
        _DecodeRequest(path, extension, MeshViewerPreferences.maxTriangles, convertedGlb: converted),
      );
      final corrected = await _applyCorrectionsTo(decoded);
      // Only for sending it on: the viewer does not need it.
      final shown = await ShownFile.of(path, file.name, extension, converted: converted).then<ShownFile?>((s) => s, onError: (_) => null);
      if (!mounted) return shown?.close();
      _shown?.close();
      _shown = shown;
      setState(() => _stage = _LoadStage.buildingMaterial);
      final materials = await buildMeshViewerMaterials(
        corrected,
        baseColourHex: _bodyColourHex,
        roughness: _roughness,
        emissiveIntensity: _emissiveIntensity,
        fixedMetallic: ScenePreferences.fixedMetallic,
      );
      if (!mounted) return;
      setState(() {
        _rawMesh = decoded;
        _mesh = corrected;
        _originalTriangleCount = originalTriangleCount;
        _stage = _LoadStage.ready;
        _materials = materials;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _stage = _LoadStage.idle;
        _error = 'Could not load "${file.name}": $error';
      });
    }
  }

  void _sendToSlicer() {
    final shown = _shown;
    if (shown != null) unawaited(pushHomeRoute<void>(context, (_) => SlicerScreen(incoming: shown.incoming(_upAxis, _mirror))));
  }

  /// The mesh viewer's "Export" feature - saves the *decimated, corrected*
  /// mesh currently on screen ([_mesh]: post-decimation, post-Up-axis,
  /// post-Mirror) as a real, much smaller file, based on whatever the
  /// current decimation-triangle-budget/texture settings already reduced it
  /// to - rather than only ever being able to *view* a reduced version
  /// without ever keeping one.
  ///
  /// [MeshExportFormat.glb] first re-encodes every material's texture down
  /// to the same resolution this viewer already displays it at
  /// ([reencodeMeshTexturesForExport] - needs `dart:ui`, so it has to run
  /// here on the main isolate, *before* the actual byte encoding). The
  /// (already texture-reduced) mesh is then handed to [_encodeMeshIsolate]
  /// via [compute] - pure CPU-bound work over the whole mesh, same
  /// off-main-isolate reasoning as [_decodeAndDecimate].
  ///
  /// Writes the encoded bytes to a real file via `dart:io` in this app's own
  /// temporary directory (`path_provider`'s `getTemporaryDirectory()` - no
  /// storage permission needed, since it's this app's own sandbox), then
  /// hands the resulting *file path* to `share_plus`'s `SharePlus.instance.share`
  /// so the OS share sheet lets the user save/send it anywhere they like.
  ///
  /// Deliberately does **not** use `FilePicker.saveFile(bytes:
  /// ...)` (an earlier version of this method did) - confirmed on-device to
  /// fail silently for a heavily-textured, "very large" source file. This
  /// viewer explicitly targets photogrammetry-scale meshes (the default
  /// `maxTriangles` budget alone is 3,000,000 - at ~32 bytes/vertex that's
  /// already ~275 MiB of geometry before a single texture byte is counted),
  /// so "the decimated result is always small enough for the platform
  /// channel" - the assumption the `saveFile` version made - turned out to
  /// be wrong for the same reason `_pickAndLoad`'s original read-the-whole-file-as-bytes
  /// pick was: on Android, `saveFile`'s own `bytes` parameter still has to cross
  /// into native code as a `StandardMessageCodec`-encoded `MethodChannel`
  /// argument, bound by the same small Java heap. A local `dart:io` write
  /// followed by a share-sheet handoff of just the *path* avoids that
  /// entirely, in either direction, regardless of how large the export is.
  Future<void> _exportMesh(MeshExportFormat format) async {
    final mesh = _mesh;
    if (mesh == null) return;
    setState(() => _exporting = true);
    try {
      final meshForExport = format == MeshExportFormat.glb ? await reencodeMeshTexturesForExport(mesh) : mesh;
      final bytes = await compute(_encodeMeshIsolate, (meshForExport, format));
      final extension = format == MeshExportFormat.stl ? 'stl' : 'glb';
      final baseName = _fileName == null ? 'mesh_export' : _stripFileExtension(_fileName!);
      final tempDir = await getTemporaryDirectory();
      final exportPath = '${tempDir.path}/$baseName-reduced.$extension';
      await File(exportPath).writeAsBytes(bytes);
      if (!mounted) return;
      await SharePlus.instance.share(ShareParams(files: [XFile(exportPath)], subject: 'DIDSA-CAD mesh export'));
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = 'Could not export mesh: $error');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  static String _stripFileExtension(String name) {
    final dot = name.lastIndexOf('.');
    return dot <= 0 ? name : name.substring(0, dot);
  }

  List<PhysicallyBasedMaterial>? _materials;

  @override
  Widget build(BuildContext context) {
    // Desktop input D3: F zooms to fit; ? lists the shortcuts.
    return CadShortcutScope(bindings: () => _shortcutBindings, child: _buildScaffold(context));
  }

  /// Desktop input D3: lets F reach the viewport's zoom to fit.
  final GlobalKey<_MeshViewerViewportState> _viewportKey = GlobalKey<_MeshViewerViewportState>();

  Map<CadShortcut, VoidCallback?> get _shortcutBindings => {
        CadShortcut.zoomToFit: _viewportKey.currentState?.zoomToFit,
        CadShortcut.help: () => unawaited(showCadShortcutSheet(context, _shortcutBindings.keys)),
      };

  Widget _buildScaffold(BuildContext context) {
    final busy = _stage == _LoadStage.decoding || _stage == _LoadStage.buildingMaterial || _exporting;
    return Scaffold(
      appBar: AppBar(
        title: Text(_fileName == null ? 'View Complex Mesh' : _fileName!),
        actions: [
          // File > Open, Export as GLB/STL, Exit - this viewer has no
          // Document/Part model to save (a native "Save" doesn't apply
          // here), so "Export" is really "write out the currently-decimated
          // mesh as a real, much smaller file" rather than PartToolbar's
          // much larger File menu's save/load story.
          PopupMenuButton<String>(
            tooltip: 'File',
            icon: const Icon(Icons.folder_outlined),
            onSelected: (value) {
              switch (value) {
                case 'open':
                  _pickAndLoad();
                  break;
                case 'export-glb':
                  _exportMesh(MeshExportFormat.glb);
                  break;
                case 'export-stl':
                  _exportMesh(MeshExportFormat.stl);
                  break;
                case 'slicer':
                  _sendToSlicer();
                  break;
                case 'exit':
                  Navigator.of(context).pop();
                  break;
              }
            },
            itemBuilder: (context) {
              final canExport = _mesh != null && !busy;
              return [
                PopupMenuItem(
                  value: 'open',
                  enabled: !busy,
                  child: const ListTile(leading: Icon(Icons.folder_open), title: Text('Open')),
                ),
                const PopupMenuDivider(),
                PopupMenuItem(
                  value: 'export-glb',
                  enabled: canExport,
                  height: 72,
                  child: const ListTile(
                    leading: SvgIcon('assets/icons/mesh/mesh_export.svg'),
                    title: Text('Export as GLB (reduced)'),
                    subtitle: Text('Keeps textures, downsampled to match'),
                  ),
                ),
                PopupMenuItem(
                  value: 'export-stl',
                  enabled: canExport,
                  height: 72,
                  child: const ListTile(
                    leading: SvgIcon('assets/icons/mesh/mesh_export.svg'),
                    title: Text('Export as STL (reduced)'),
                    subtitle: Text('Geometry only, no textures'),
                  ),
                ),
                PopupMenuItem(
                  value: 'slicer',
                  enabled: canExport && _shown != null,
                  height: 72,
                  child: const ListTile(
                    leading: Icon(Icons.layers_outlined),
                    title: Text('Send to slicer…'),
                    subtitle: Text('The whole file, the way it is shown'),
                  ),
                ),
                const PopupMenuDivider(),
                const PopupMenuItem(
                  value: 'exit',
                  child: ListTile(leading: Icon(Icons.close), title: Text('Exit')),
                ),
              ];
            },
          ),
          // View > Scene, Facets, Mesh, Up axis - a full ExpansionTile-based
          // View menu (mirroring PartToolbar's) would be overkill for this
          // few entries.
          PopupMenuButton<String>(
            tooltip: 'View',
            icon: const Icon(Icons.visibility_outlined),
            onSelected: (value) {
              switch (value) {
                case 'scene':
                  _openScenePanel();
                  break;
                case 'facets':
                  setState(() => _showFacets = !_showFacets);
                  break;
                case 'wireframe':
                  setState(() => _showWireframe = !_showWireframe);
                  break;
                case 'up-axis-y':
                  _onUpAxisChanged(MeshUpAxis.y);
                  break;
                case 'up-axis-z':
                  _onUpAxisChanged(MeshUpAxis.z);
                  break;
                case 'mirror':
                  _onMirrorChanged(!_mirror);
                  break;
              }
            },
            itemBuilder: (context) {
              final mesh = _mesh;
              final wireframeAvailable = mesh != null && mesh.triangleCount <= kMaxWireframeTriangles;
              return [
                const PopupMenuItem(
                  value: 'scene',
                  child: ListTile(leading: Icon(Icons.wb_incandescent_outlined), title: Text('Scene')),
                ),
                const PopupMenuDivider(),
                CheckedPopupMenuItem(
                  value: 'facets',
                  checked: _showFacets,
                  child: const Text('Facets'),
                ),
                CheckedPopupMenuItem(
                  value: 'wireframe',
                  enabled: wireframeAvailable,
                  checked: _showWireframe && wireframeAvailable,
                  child: Text(wireframeAvailable ? 'Mesh' : 'Mesh (too many triangles)'),
                ),
                const PopupMenuDivider(),
                // Some real-world files (a Blender export that skipped the
                // "+Y Up" axis conversion) aren't actually Y-up despite
                // claiming to be - see `mesh_data.dart`'s own doc comment on
                // `MeshUpAxis`/`applyUpAxis` for why this has to be a manual
                // choice rather than something auto-detected.
                CheckedPopupMenuItem(
                  value: 'up-axis-y',
                  checked: _upAxis == MeshUpAxis.y,
                  child: const Text('Up axis: Y (default)'),
                ),
                CheckedPopupMenuItem(
                  value: 'up-axis-z',
                  checked: _upAxis == MeshUpAxis.z,
                  child: const Text('Up axis: Z'),
                ),
                const PopupMenuDivider(),
                // Some real-world files (a Blender-exported drone
                // photogrammetry scan, confirmed by rendering both the
                // as-decoded and a left-right-flipped version for direct
                // comparison against the real property) genuinely have
                // mirrored vertex data - see `mesh_data.dart`'s own doc
                // comment on `applyMirror` for why this has to be a manual
                // choice too, same reasoning as "Up axis" above.
                CheckedPopupMenuItem(
                  value: 'mirror',
                  checked: _mirror,
                  child: const Text('Mirror'),
                ),
              ];
            },
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    switch (_stage) {
      case _LoadStage.idle:
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'View an STL, OBJ, or glTF/GLB file entirely on this device - no server '
                  'connection needed. Large photogrammetry-scale meshes are automatically '
                  'decimated to a triangle budget this device can render smoothly.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                if (_error != null) ...[
                  Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  const SizedBox(height: 16),
                ],
                FilledButton.icon(
                  onPressed: _pickAndLoad,
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Pick a mesh file'),
                ),
              ],
            ),
          ),
        );
      case _LoadStage.decoding:
        return const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(),
              SizedBox(height: 16),
              Text('Decoding mesh…'),
            ],
          ),
        );
      case _LoadStage.buildingMaterial:
        return const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(),
              SizedBox(height: 16),
              Text('Preparing texture…'),
            ],
          ),
        );
      case _LoadStage.ready:
        final mesh = _mesh!;
        final materials = _materials!;
        return Stack(
          children: [
            Positioned.fill(
              child: _MeshViewerViewport(
                key: _viewportKey,
                mesh: mesh,
                materials: materials,
                lightIntensity: _lightIntensity,
                showFacets: _showFacets,
                showWireframe: _showWireframe && mesh.triangleCount <= kMaxWireframeTriangles,
              ),
            ),
            if (_originalTriangleCount != null && _originalTriangleCount != mesh.triangleCount)
              Positioned(
                top: 8,
                left: 8,
                child: _InfoBanner(
                  text: 'Showing ${mesh.triangleCount} of $_originalTriangleCount triangles',
                ),
              ),
          ],
        );
    }
  }
}

class _InfoBanner extends StatelessWidget {
  final String text;
  const _InfoBanner({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 12)),
    );
  }
}

/// A minimal, standalone orbit-camera viewport for one [DecodedMesh] - the
/// same [OrbitCamera]/gesture-handling pattern `PartViewport` uses, stripped
/// of everything this viewer doesn't need (selection modes, reference
/// planes, Sketch overlays, hit-testing). Not reusing `PartViewport` itself:
/// that widget is built entirely around `MeshDto`/`BodyMeshDto` (the backend's
/// wire format) and the Feature/Body selection model, neither of which apply
/// to a single client-decoded mesh with no server behind it at all.
class _MeshViewerViewport extends StatefulWidget {
  final DecodedMesh mesh;

  /// One entry per [DecodedMesh.materialGroups] entry, or a single entry
  /// when [mesh] has none (STL/OBJ, or a single-primitive glTF) - see
  /// [buildMeshViewerMaterials]/[buildMeshViewerNodes].
  final List<PhysicallyBasedMaterial> materials;

  /// The "mid lighting" control (see `ScenePreferences`) - drives the
  /// Scene-wide directional light, reapplied whenever it changes (see
  /// [_MeshViewerViewportState.didUpdateWidget]), same controlled-widget
  /// convention `PartViewport.lightIntensity` uses.
  final double lightIntensity;

  /// View menu's "Facets"/"Mesh" toggles - whether the filled-face batches
  /// ([buildMeshViewerNodes]) and/or the wireframe overlay
  /// ([buildMeshViewerWireframeNode]) are currently in the [Scene]. The
  /// caller (`mesh_viewer_screen.dart`) has already clamped [showWireframe]
  /// to false above [kMaxWireframeTriangles] - this widget doesn't
  /// re-check that itself.
  final bool showFacets;
  final bool showWireframe;

  const _MeshViewerViewport({
    super.key,
    required this.mesh,
    required this.materials,
    required this.lightIntensity,
    required this.showFacets,
    required this.showWireframe,
  });

  @override
  State<_MeshViewerViewport> createState() => _MeshViewerViewportState();
}

class _MeshViewerViewportState extends State<_MeshViewerViewport> {
  // Explicit `true`: this viewer has no perspective/orthographic control of
  // its own (unlike PartScreen/SketchScreen's View menu), so it keeps its
  // actual real-world behaviour (perspective, unaffected by
  // OrbitCamera.isPerspective's own default) rather than silently
  // inheriting the sketcher/Part-viewing default once that default started
  // actually taking effect (Phase 2 of the sketcher restructure).
  final OrbitCamera _camera = OrbitCamera()..isPerspective = true;
  Scene? _scene;
  String? _error;
  String? _gpuUnavailable;
  final Map<int, Offset> _activeTouches = {};

  List<Node> _faceNodes = const [];
  Node? _wireframeNode;
  bool _facesInScene = false;
  bool _wireframeInScene = false;

  @override
  void initState() {
    super.initState();
    ensureSceneResourcesLoaded().then((_) {
      if (!mounted) return;
      setState(() {
        _scene = Scene()
          // flutter_scene 0.24 defaults, switched off so the 3D view behaves as before:
          // reversedDepth stays false: the NormalDepth*Material classes hard-code
          // CompareFunction.lessEqual, which is wrong under reversed depth (Metal).
          ..reversedDepth = false
          // debugCheckCoplanarOverlaps stays false: a CAD scene is full of intended
          // coplanar surfaces (sketches on faces, reference planes), so it is noise.
          ..debugCheckCoplanarOverlaps = false;
        applySceneLighting(_scene!, widget.lightIntensity);
        _faceNodes = buildMeshViewerNodes(widget.mesh, widget.materials);
        _syncFacetsAndWireframe();
        final bounds = _boundsOf(widget.mesh);
        _camera.setTarget(bounds.center);
        _camera.setZoomBoundsForRadius(bounds.radius);
      });
    }, onError: (Object error) {
      debugPrint('[MeshViewer] Scene.initializeStaticResources() failed: $error');
      if (!mounted) return;
      setState(() => _gpuUnavailable = error.toString());
    }).catchError((Object error) {
      if (!mounted) return;
      setState(() => _error = error.toString());
    });
  }

  /// Adds/removes [_faceNodes]/[_wireframeNode] to/from [_scene] to match
  /// [widget.showFacets]/[widget.showWireframe] - only touches the [Scene]
  /// on an actual transition (tracked via [_facesInScene]/
  /// [_wireframeInScene]), never re-adding an already-present [Node]. The
  /// wireframe [Node] itself is built lazily, once, the first time it's
  /// needed - a mesh the user never toggles wireframe on for never pays
  /// [buildMeshViewerWireframeNode]'s cost at all.
  void _syncFacetsAndWireframe() {
    final scene = _scene;
    if (scene == null) return;
    if (widget.showFacets != _facesInScene) {
      for (final node in _faceNodes) {
        if (widget.showFacets) {
          scene.add(node);
        } else {
          scene.remove(node);
        }
      }
      _facesInScene = widget.showFacets;
    }
    if (widget.showWireframe != _wireframeInScene) {
      _wireframeNode ??= buildMeshViewerWireframeNode(widget.mesh);
      if (widget.showWireframe) {
        scene.add(_wireframeNode!);
      } else {
        scene.remove(_wireframeNode!);
      }
      _wireframeInScene = widget.showWireframe;
    }
  }

  @override
  void didUpdateWidget(covariant _MeshViewerViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.lightIntensity != oldWidget.lightIntensity) {
      final scene = _scene;
      if (scene != null) setState(() => applySceneLighting(scene, widget.lightIntensity));
    }
    if (widget.showFacets != oldWidget.showFacets || widget.showWireframe != oldWidget.showWireframe) {
      setState(_syncFacetsAndWireframe);
    }
    // A different DecodedMesh instance - the View menu's "Up axis" toggle
    // re-derived a new one from the same raw decode (see
    // `mesh_viewer_screen.dart`'s own `_onUpAxisChanged`) - needs all-new
    // geometry Nodes built from it; [widget.materials] stays as-is (a
    // texture doesn't depend on vertex orientation), so this skips redoing
    // that expensive step.
    if (_scene != null && !identical(widget.mesh, oldWidget.mesh)) {
      _rebuildGeometryForNewMesh();
    }
  }

  void _rebuildGeometryForNewMesh() {
    final scene = _scene;
    if (scene == null) return;
    setState(() {
      if (_facesInScene) {
        for (final node in _faceNodes) {
          scene.remove(node);
        }
      }
      final wireframeNode = _wireframeNode;
      if (_wireframeInScene && wireframeNode != null) {
        scene.remove(wireframeNode);
      }
      _faceNodes = buildMeshViewerNodes(widget.mesh, widget.materials);
      _wireframeNode = null;
      _facesInScene = false;
      _wireframeInScene = false;
      _syncFacetsAndWireframe();
      final bounds = _boundsOf(widget.mesh);
      _camera.setTarget(bounds.center);
      _camera.setZoomBoundsForRadius(bounds.radius);
    });
  }

  ({vm.Vector3 center, double radius}) _boundsOf(DecodedMesh mesh) {
    final positions = mesh.positions;
    if (positions.isEmpty) return (center: vm.Vector3.zero(), radius: 0);
    var min = vm.Vector3(positions[0], positions[1], positions[2]);
    var max = min.clone();
    for (var i = 0; i < positions.length; i += 3) {
      final p = vm.Vector3(positions[i], positions[i + 1], positions[i + 2]);
      min = vm.Vector3(math.min(min.x, p.x), math.min(min.y, p.y), math.min(min.z, p.z));
      max = vm.Vector3(math.max(max.x, p.x), math.max(max.y, p.y), math.max(max.z, p.z));
    }
    return (center: (min + max) * 0.5, radius: (max - min).length * 0.5);
  }

  /// Desktop input D3: a middle double-click zooms to fit, as F does.
  final MiddleDoubleClickDetector _middleDoubleClick = MiddleDoubleClickDetector();

  /// The viewport's size at the last build, for [zoomToFit].
  Size _lastSize = Size.zero;

  /// Desktop input D3: frames the whole mesh without turning the view.
  void zoomToFit() {
    final bounds = _boundsOf(widget.mesh);
    if (bounds.radius <= 0) return;
    setState(() {
      _camera.setTarget(bounds.center);
      _camera.frameRadius(bounds.radius, _lastSize);
    });
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_middleDoubleClick.registerPress(event)) {
      zoomToFit();
      return;
    }
    if (event.kind == PointerDeviceKind.mouse) return;
    _activeTouches[event.pointer] = event.localPosition;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.kind == PointerDeviceKind.mouse) {
      // Desktop input D1: the shared middle/right bindings (see
      // `mouse_navigation.dart`); the left button still orbits here, since
      // a viewer has nothing to select.
      final navAction = mouseNavActionForEvent(event) ??
          (event.buttons & kPrimaryMouseButton != 0 ? MouseNavAction.orbit : null);
      switch (navAction) {
        case MouseNavAction.orbit:
          setState(() {
            final delta = event.delta * ControlsPreferences.orbitSpeed; // (desktop input D5)
            _camera.orbitByScreenDelta(delta.dx, delta.dy);
          });
        case MouseNavAction.pan:
          setState(() => _camera.panByScreenDeltaUnderCursor(event.delta.dx, event.delta.dy, _lastSize.height)); // the model follows the cursor
        case MouseNavAction.zoom:
          setState(() => _camera.zoomByFactor(dragZoomFactor(event.delta.dy)));
        case null:
          break;
      }
      return;
    }
    if (_activeTouches.length < 2) {
      setState(() => _camera.orbitByScreenDelta(event.delta.dx, event.delta.dy));
      return;
    }
    final before = Map<int, Offset>.from(_activeTouches);
    _activeTouches[event.pointer] = event.localPosition;
    _applyPinchPan(before, _activeTouches);
  }

  void _handlePointerEnd(PointerEvent event) {
    if (event.kind != PointerDeviceKind.mouse) _activeTouches.remove(event.pointer);
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      setState(() => _camera.zoomByFactor(wheelZoomFactor(event.scrollDelta.dy, invert: ControlsPreferences.invertWheel)));
    }
  }

  void _applyPinchPan(Map<int, Offset> before, Map<int, Offset> after) {
    Offset centroid(Iterable<Offset> points) =>
        points.reduce((a, b) => a + b) / points.length.toDouble();
    double spread(Iterable<Offset> points, Offset c) =>
        points.isEmpty ? 0 : points.map((p) => (p - c).distance).reduce((a, b) => a + b) / points.length;

    final beforeCentroid = centroid(before.values);
    final afterCentroid = centroid(after.values);
    final beforeSpread = spread(before.values, beforeCentroid);
    final afterSpread = spread(after.values, afterCentroid);
    final panDelta = afterCentroid - beforeCentroid;
    setState(() {
      _camera.panByScreenDelta(panDelta.dx, panDelta.dy);
      if (beforeSpread > 1e-6) _camera.zoomByFactor(beforeSpread / afterSpread);
    });
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    if (error != null) {
      return Center(child: Text('Could not start the 3D viewport: $error'));
    }
    final gpuUnavailable = _gpuUnavailable;
    if (gpuUnavailable != null) return gpuUnavailableMessage(context, gpuUnavailable);
    final scene = _scene;
    if (scene == null) return const Center(child: CircularProgressIndicator());
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        _lastSize = size;
        return Stack(
          children: [
            Listener(
              onPointerDown: _handlePointerDown,
              onPointerMove: _handlePointerMove,
              onPointerUp: _handlePointerEnd,
              onPointerCancel: _handlePointerEnd,
              onPointerSignal: _handlePointerSignal,
              child: CustomPaint(
                size: size,
                painter: _ViewerScenePainter(scene: scene, camera: _camera, size: size),
              ),
            ),
            if (MeshViewerPreferences.debugShowCameraOrientation)
              DebugCameraOrientationOverlay(camera: _camera.cameraFor(size)),
          ],
        );
      },
    );
  }
}

class _ViewerScenePainter extends CustomPainter {
  final Scene scene;
  final OrbitCamera camera;
  final Size size;

  const _ViewerScenePainter({required this.scene, required this.camera, required this.size});

  static const double _triadMargin = 44;

  @override
  void paint(Canvas canvas, Size canvasSize) {
    canvas.drawRect(Offset.zero & canvasSize, Paint()..color = const Color(0xFF1E1E2E));
    final perspectiveCamera = camera.cameraFor(size);
    scene.render(perspectiveCamera, canvas, viewport: Offset.zero & canvasSize);
    final triadCenter = Offset(_triadMargin, canvasSize.height - _triadMargin);
    paintTriad(canvas, triadCenter, triadAxes(perspectiveCamera));
  }

  @override
  bool shouldRepaint(covariant _ViewerScenePainter oldDelegate) => true;
}

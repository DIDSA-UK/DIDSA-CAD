// The offline engine in the system's own web view, on whatever this runs on.
//
//   flutter test integration_test/offline_engine_test.dart -d linux     (or windows, or an Android emulator)
import 'dart:convert';
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/offline/offline_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// An L, 60 by 40 by 40 mm: a base, and a back wall with a lip that needs supports.
Float32List lBracket() {
  const profile = [(-20.0, 0.0), (20.0, 0.0), (20.0, 6.0), (-14.0, 6.0), (-14.0, 34.0), (4.0, 34.0), (4.0, 40.0), (-20.0, 40.0)];
  const cuts = [(0, 1, 2), (0, 2, 3), (0, 3, 7), (3, 4, 7), (4, 5, 6), (4, 6, 7)];
  final out = <double>[];
  void corner(double x, int i) => out.addAll([x, profile[i].$1, profile[i].$2]);
  for (final (a, b, c) in cuts) {
    corner(30, a);
    corner(30, b);
    corner(30, c);
    corner(-30, a);
    corner(-30, c);
    corner(-30, b);
  }
  for (var i = 0; i < profile.length; i++) {
    final j = (i + 1) % profile.length;
    corner(-30, i);
    corner(-30, j);
    corner(30, j);
    corner(-30, i);
    corner(30, j);
    corner(30, i);
  }
  return Float32List.fromList(out);
}

final Map<String, Object?> proof = jsonDecode(r'''{"mode":"FDM","controller":{"threaded":true},"render":false,"filter":{"FDM":"internal"},"device":{"bedWidth":220,"bedDepth":220,"maxHeight":250,"bedRound":false,"bedBelt":false,"originCenter":false,"extrudeAbs":false,"deviceZMax":0,"gcodeTime":1,"gcodePre":[";; PREAMBLE OFF","M83"],"gcodePost":[],"gcodeFan":["M106 S{fan_speed}"],"gcodeLayer":[],"gcodeTrack":[],"gcodeFeature":[],"gcodeChange":[],"extruders":[{"extFilament":1.75,"extNozzle":0.4,"extOffsetX":0,"extOffsetY":0}],"fwRetract":false,"extras":{}},"process":{"antiBacklash":0,"fdmArcEnabled":false,"firstLayerBedTemp":60,"firstLayerBrim":0,"firstLayerBrimGap":0,"firstLayerFanSpeed":0,"firstLayerFillRate":15,"firstLayerNozzleTemp":220,"firstLayerRate":15,"firstLayerYOffset":0,"firstSliceHeight":0.2,"outputAlternating":false,"outputAvoidGaps":true,"outputBedTemp":60,"outputBrimCount":0,"outputBrimOffset":0,"outputCoastDist":0,"outputDraftShield":false,"outputFanLayer":1,"outputFanSpeed":255,"outputFeedrate":40,"outputFillMult":1.128,"outputFinishrate":25,"outputInvertX":false,"outputInvertY":false,"outputLayerRetract":false,"outputLoops":0,"outputMaxFlowrate":12,"outputMinLayerTime":8,"outputMinSpeed":10,"outputPurgeTower":0,"outputRaft":false,"outputRetractDist":5,"outputRetractDwell":0,"outputRetractSpeed":45,"outputRetractWipe":0,"outputScarfLength":0,"outputSeekrate":150,"outputShellMult":1.2732,"outputShortPoly":0,"outputSparseMult":1.2732,"outputTemp":220,"processName":"x","ranges":[],"sliceAdaptive":false,"sliceBottomLayers":4,"sliceCompInner":0,"sliceCompOuter":0,"sliceDetectThin":"basic","sliceFillAngle":45,"sliceFillGrow":0,"sliceFillOverlap":0.35,"sliceFillRepeat":1,"sliceFillSparse":0.15,"sliceFillType":"grid","sliceFillWidth":1,"sliceHeight":0.2,"sliceLayerStart":"last","sliceLayerStartX":0,"sliceLayerStartY":0,"sliceLineWidth":0.4,"sliceMinHeight":0,"sliceShellOrder":"in-out","sliceShells":3,"sliceSolidMinArea":1,"sliceSolidMinThick":0.4,"sliceSupportAngle":50,"sliceSupportDensity":0.15,"sliceSupportExtra":0,"sliceSupportGap":true,"sliceSupportNozzle":0,"sliceSupportOffset":0.4,"sliceSupportOutline":true,"sliceSupportType":"automatic","sliceSupportTree":false,"sliceTopLayers":4,"sliceZInterleave":false,"zHopDistance":0},"bounds":{"min":{"x":-30,"y":-20,"z":0},"max":{"x":30,"y":20,"z":40}}}''') as Map<String, Object?>;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('slices in the hidden web view', (tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 2; i++) {
        final watch = Stopwatch()..start();
        final out = await OfflineEngine().run(EngineRun(), vertices: lBracket(), settings: proof);
        // ignore: avoid_print
        print('WEBVIEW: ${out.layers} layers, ${out.lines.fold(0, (n, l) => n + l.length)} bytes, ${watch.elapsedMilliseconds} ms');
        expect(out.layers, greaterThan(190));
        expect(out.lines.join('\\n'), contains('; feature support'));
      }
    });
  });
}

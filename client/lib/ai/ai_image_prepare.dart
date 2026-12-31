/// A picture as it is sent to a provider: smaller, and the right way up.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image/image.dart' as img;

import 'ai_provider.dart';

/// Workstream 10 (`10-image-input.md`): bounds an attached image's longest
/// edge before it's base64-encoded and sent to a provider - large enough to
/// keep real dimension callouts/small text legible, small enough to keep the
/// upload/resend cost (the image rides along on every future turn too, per
/// `AiChatMessage`'s own doc comment) reasonable.
const int aiImageMaxEdgePx = 1568;

/// The picture at [path], or read by [read] when it has none (a `content://` pick on Android), as a JPEG of at most [aiImageMaxEdgePx]; as it
/// is where it can not be made smaller.
Future<AiImageAttachment> prepareAiImage({required String? path, required Future<Uint8List> Function() read, required String extension}) async {
  Uint8List bytes;
  String mimeType;
  try {
    final compressed = path != null
        ? await FlutterImageCompress.compressWithFile(
            path,
            minWidth: aiImageMaxEdgePx,
            minHeight: aiImageMaxEdgePx,
            quality: 85,
            format: CompressFormat.jpeg,
          )
        : await FlutterImageCompress.compressWithList(
            await read(),
            minWidth: aiImageMaxEdgePx,
            minHeight: aiImageMaxEdgePx,
            quality: 85,
            format: CompressFormat.jpeg,
          );
    if (compressed == null) throw StateError('compressWithFile returned null');
    bytes = compressed;
    mimeType = 'image/jpeg';
  } catch (_) {
    bytes = path != null ? await File(path).readAsBytes() : await read();
    mimeType = _mimeTypeForExtension(extension);
  }
  final oriented = _bakeExifOrientation(bytes, mimeType);
  return AiImageAttachment(bytes: oriented.$1, mimeType: oriented.$2);
}

/// Bakes a still-present EXIF orientation tag into the image's actual
/// pixel data, returning (possibly re-encoded) bytes plus the mime type
/// that now matches them. Needed because neither of the two
/// consumers of these bytes honour EXIF orientation on their own:
/// `Image.memory` (the chat bubble/attachment preview) always
/// renders the stored pixel grid as-is, and a provider's vision call
/// (`extractImageDescription`) isn't guaranteed to either - so a portrait
/// phone photo saved with an EXIF "rotate 90"/"rotate 270" tag (rather
/// than physically rotated pixels, the common camera convention) can show
/// sideways in-app and get its geometry read with left/right or up/down
/// swapped by the vision model. `flutter_image_compress`'s own
/// `autoCorrectionAngle` (on by default) does this for the compressed
/// path on Android/iOS, but inconsistently across its own versions/
/// codecs (a known upstream flakiness, not this app's own bug) and not
/// at all for the raw-bytes fallback path (desktop, or a failed
/// compression) - so this runs unconditionally on every path instead of
/// trusting either. HEIC/HEIF source bytes fail to decode here (the
/// `image` package has no HEIC decoder) and are returned unchanged - no
/// worse than before this fix, since nothing corrected them previously
/// either.
(Uint8List, String) _bakeExifOrientation(Uint8List bytes, String mimeType) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return (bytes, mimeType);
    final oriented = img.bakeOrientation(decoded);
    if (mimeType == 'image/png') {
      return (Uint8List.fromList(img.encodePng(oriented)), mimeType);
    }
    return (Uint8List.fromList(img.encodeJpg(oriented, quality: 90)), 'image/jpeg');
  } catch (_) {
    return (bytes, mimeType);
  }
}

String _mimeTypeForExtension(String extension) => switch (extension.toLowerCase()) {
      'png' => 'image/png',
      'webp' => 'image/webp',
      'heic' => 'image/heic',
      'heif' => 'image/heif',
      _ => 'image/jpeg',
    };

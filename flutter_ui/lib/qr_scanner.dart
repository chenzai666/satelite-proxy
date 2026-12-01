import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:zxing2/qrcode.dart';

import 'deep_link.dart';

enum QrImportKind { subscriptionUrl, nodeUri }

class QrImportTarget {
  const QrImportTarget({
    required this.kind,
    required this.value,
    this.name,
  });

  final QrImportKind kind;
  final String value;
  final String? name;
}

const _nodeSchemes = <String>[
  'vless://',
  'vmess://',
  'trojan://',
  'ss://',
  'ssr://',
  'hysteria://',
  'hysteria2://',
  'hy2://',
  'tuic://',
  'socks://',
  'socks5://',
  'http://',
  'https://',
  'anytls://',
  'snell://',
  'wireguard://',
  'wg://',
  'ssh://',
  'naive+https://',
  'naive+quic://',
  'sudoku://',
];

/// Classifies decoded QR content using the same security boundary as v1.0.46:
/// only subscription URLs, one-click deep links, or proxy node URIs are accepted.
QrImportTarget? classifyQrPayload(String raw) {
  final text = raw.trim();
  if (text.isEmpty || text.length > 65536) return null;

  final deep = parseImportDeepLink(text);
  if (deep != null) {
    return QrImportTarget(
      kind: QrImportKind.subscriptionUrl,
      value: deep.url,
      name: deep.name,
    );
  }

  final lower = text.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    final uri = Uri.tryParse(text);
    if (uri != null && uri.host.isNotEmpty) {
      return QrImportTarget(
        kind: QrImportKind.subscriptionUrl,
        value: text,
      );
    }
    return null;
  }

  for (final scheme in _nodeSchemes) {
    if (scheme == 'http://' || scheme == 'https://') continue;
    if (lower.startsWith(scheme)) {
      return QrImportTarget(
        kind: QrImportKind.nodeUri,
        value: text,
      );
    }
  }

  return null;
}

/// Decodes a QR code from a `data:<mime>;base64,...` image string returned by
/// Rust (`profiles_read_qr_image` / `profiles_capture_qr_screen`).
Future<String?> decodeQrFromDataUrl(String dataUrl) async {
  final comma = dataUrl.indexOf(',');
  final payload = comma >= 0 ? dataUrl.substring(comma + 1) : dataUrl;
  final bytes = base64Decode(payload.trim());
  return decodeQrFromImageBytes(bytes);
}

Future<String?> decodeQrFromImageBytes(Uint8List bytes) async {
  if (bytes.isEmpty) return null;
  final decoded = await _decodeRaster(bytes);
  if (decoded == null) return null;

  // Try full-resolution first, then downscaled pass for very large desktop captures.
  final direct = _tryScanRgba(decoded.rgba, decoded.width, decoded.height);
  if (direct != null) return direct;

  final maxSide = math.max(decoded.width, decoded.height);
  if (maxSide > 1400) {
    final scale = 1400 / maxSide;
    final scaled = await _decodeRaster(
      bytes,
      targetWidth: (decoded.width * scale).round().clamp(1, decoded.width),
    );
    if (scaled != null) {
      final hit = _tryScanRgba(scaled.rgba, scaled.width, scaled.height);
      if (hit != null) return hit;
    }
  }

  // Tile scan for multi-monitor or dense desktop screenshots.
  if (decoded.width >= 900 || decoded.height >= 700) {
    final tileHit = _tryTiledScan(decoded.rgba, decoded.width, decoded.height);
    if (tileHit != null) return tileHit;
  }

  return null;
}

Future<({Uint8List rgba, int width, int height})?> _decodeRaster(
  Uint8List bytes, {
  int? targetWidth,
}) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    codec = await ui.instantiateImageCodec(bytes, targetWidth: targetWidth);
    final frame = await codec.getNextFrame();
    image = frame.image;
    final width = image.width;
    final height = image.height;
    if (width <= 0 || height <= 0 || width * height > 32000000) return null;
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return null;
    return (rgba: data.buffer.asUint8List(), width: width, height: height);
  } on Object {
    return null;
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}

String? _tryScanRgba(Uint8List rgba, int width, int height) {
  final pixels = Int32List(width * height);
  for (var i = 0, p = 0; p < pixels.length; i += 4, p++) {
    pixels[p] = (rgba[i + 3] << 24) |
        (rgba[i] << 16) |
        (rgba[i + 1] << 8) |
        rgba[i + 2];
  }
  final source = RGBLuminanceSource(width, height, pixels);
  return _decodeSource(source) ?? _decodeSource(source.invert());
}

String? _tryTiledScan(Uint8List rgba, int width, int height) {
  const rows = 2;
  const cols = 2;
  final tileW = (width * 0.62).round().clamp(1, width);
  final tileH = (height * 0.62).round().clamp(1, height);
  for (var r = 0; r < rows; r++) {
    final y0 = r == 0 ? 0 : (height - tileH).clamp(0, height - 1);
    for (var c = 0; c < cols; c++) {
      final x0 = c == 0 ? 0 : (width - tileW).clamp(0, width - 1);
      final pixels = Int32List(tileW * tileH);
      for (var y = 0; y < tileH; y++) {
        final srcRow = (y0 + y) * width + x0;
        final dstRow = y * tileW;
        for (var x = 0; x < tileW; x++) {
          final i = (srcRow + x) * 4;
          pixels[dstRow + x] = (rgba[i + 3] << 24) |
              (rgba[i] << 16) |
              (rgba[i + 1] << 8) |
              rgba[i + 2];
        }
      }
      final source = RGBLuminanceSource(tileW, tileH, pixels);
      final hit = _decodeSource(source) ?? _decodeSource(source.invert());
      if (hit != null) return hit;
    }
  }
  return null;
}

String? _decodeSource(LuminanceSource source) {
  final reader = QRCodeReader();
  try {
    final result = reader.decode(BinaryBitmap(HybridBinarizer(source)));
    final text = result.text.trim();
    if (text.isNotEmpty) return text;
  } on Object {
    // Fall through to GlobalHistogramBinarizer for low-contrast captures.
  }
  try {
    final result = reader.decode(BinaryBitmap(GlobalHistogramBinarizer(source)));
    final text = result.text.trim();
    if (text.isNotEmpty) return text;
  } on Object {
    // Not found in this pass.
  }
  return null;
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'deep_link.dart';

/// Local loopback single-instance wakeup and deep-link handoff for the
/// Flutter desktop preview. Stores only an ephemeral loopback port + per-run
/// token inside the isolated `preview-data/data/.instance.json` so the preview
/// never modifies Windows registry protocol associations owned by the release.
final class SingleInstanceBridge {
  SingleInstanceBridge._(this._server, this._recordFile, this._token);

  static const _maxPayloadBytes = 16 * 1024;
  final ServerSocket _server;
  final File _recordFile;
  final String _token;
  bool _closed = false;

  static File _defaultRecordFile() {
    final override = Platform.environment['SATELITE_PREVIEW_DATA_DIR'];
    final Directory root;
    if (override != null && override.isNotEmpty) {
      root = Directory(override);
    } else {
      root = Directory(
        File(Platform.resolvedExecutable).parent.uri.resolve('preview-data').toFilePath(),
      );
    }
    return File('${root.path}${Platform.pathSeparator}data${Platform.pathSeparator}.instance.json');
  }

  /// Returns `true` if a running instance accepted the wakeup/handoff request.
  static Future<bool> tryNotifyExisting(
    List<String> args, {
    File? recordFile,
  }) async {
    final file = recordFile ?? _defaultRecordFile();
    if (!await file.exists()) return false;
    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return false;
      final port = decoded['port'];
      final token = decoded['token'];
      if (port is! int || port <= 0 || port > 65535 || token is! String || token.isEmpty) {
        return false;
      }
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      try {
        final payload = jsonEncode({
          'token': token,
          'args': args.take(8).where((item) => item.length <= 8192).toList(growable: false),
        });
        socket.write('$payload\n');
        await socket.flush();
        final reply = await socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(milliseconds: 800));
        return reply.trim() == 'ok';
      } finally {
        await socket.close().catchError((Object _) {});
        socket.destroy();
      }
    } on Object {
      return false;
    }
  }

  static Future<SingleInstanceBridge?> start({
    required void Function(ImportPrefill? deepLink) onWakeup,
    File? recordFile,
  }) async {
    final file = recordFile ?? _defaultRecordFile();
    try {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final random = Random.secure();
      final token = List<String>.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode({
        'pid': pid,
        'port': server.port,
        'token': token,
      }));
      try {
        await temp.rename(file.path);
      } on Object {
        await file.writeAsString(jsonEncode({
          'pid': pid,
          'port': server.port,
          'token': token,
        }));
        await temp.delete().catchError((Object _) => temp);
      }
      final bridge = SingleInstanceBridge._(server, file, token);
      server.listen(
        (socket) => unawaited(bridge._handleClient(socket, onWakeup)),
        onError: (Object _) {},
      );
      return bridge;
    } on Object {
      return null;
    }
  }

  Future<void> _handleClient(
    Socket socket,
    void Function(ImportPrefill? deepLink) onWakeup,
  ) async {
    try {
      final bytes = <int>[];
      await for (final chunk in socket.timeout(const Duration(seconds: 2))) {
        final newline = chunk.indexOf(10);
        if (newline >= 0) {
          bytes.addAll(chunk.sublist(0, newline));
          break;
        }
        bytes.addAll(chunk);
        if (bytes.length > _maxPayloadBytes) return;
      }
      if (_closed || bytes.isEmpty) return;
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, Object?>) return;
      if (decoded['token'] != _token) return;
      final rawArgs = decoded['args'];
      final args = rawArgs is List ? rawArgs.whereType<String>() : const <String>[];
      final deepLink = parseImportDeepLinks(args);
      socket.write('ok\n');
      await socket.flush();
      onWakeup(deepLink);
    } on Object {
      // Ignore malformed or expired local probes.
    } finally {
      await socket.close().catchError((Object _) {});
      socket.destroy();
    }
  }

  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    try {
      await _server.close();
    } on Object {
      // Ignore socket close failures during teardown.
    }
    try {
      if (await _recordFile.exists()) {
        final decoded = jsonDecode(await _recordFile.readAsString());
        if (decoded is Map<String, Object?> && decoded['token'] == _token) {
          await _recordFile.delete();
        }
      }
    } on Object {
      // Best-effort cleanup on exit.
    }
  }
}

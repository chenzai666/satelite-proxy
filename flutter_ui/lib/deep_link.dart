import 'dart:io';

import 'package:flutter/foundation.dart';

/// Per-user Windows URL protocol registration for `clash://` & `sing-box://`.
abstract final class WindowsProtocolRegistry {
  static const schemes = ['clash', 'sing-box', 'singbox'];

  static bool get supported =>
      Platform.isWindows && Platform.environment['GITHUB_ACTIONS'] != 'true';

  static Future<bool> isRegistered() async {
    if (!supported) return false;
    try {
      final result = await Process.run(
        'reg',
        const ['query', r'HKCU\Software\Classes\clash\shell\open\command', '/ve'],
      );
      if (result.exitCode != 0) return false;
      final out = result.stdout?.toString().toLowerCase() ?? '';
      return out.contains(Platform.resolvedExecutable.toLowerCase());
    } on Object {
      return false;
    }
  }

  static Future<void> setRegistered(bool enable) async {
    if (!supported) return;
    final exe = Platform.resolvedExecutable;
    for (final scheme in schemes) {
      final base = 'HKCU\\Software\\Classes\\$scheme';
      if (enable) {
        final commands = <List<String>>[
          ['add', base, '/ve', '/t', 'REG_SZ', '/d', 'URL:Satelite $scheme', '/f'],
          ['add', base, '/v', 'URL Protocol', '/t', 'REG_SZ', '/d', '', '/f'],
          ['add', '$base\\shell\\open\\command', '/ve', '/t', 'REG_SZ', '/d', '"$exe" "%1"', '/f'],
        ];
        for (final args in commands) {
          final result = await Process.run('reg', args);
          if (result.exitCode != 0) {
            throw ProcessException('reg', args, '${result.stderr}'.trim(), result.exitCode);
          }
        }
      } else {
        await Process.run('reg', ['delete', base, '/f']);
      }
    }
  }
}

/// One-click subscribe deep links (Clash / sing-box).
///
/// Supported:
/// - `clash://install-config?url=<encoded>&name=<optional>`
/// - `sing-box://import-remote-profile?url=<encoded>#<encodedName>`
/// - `singbox://...`
@immutable
class ImportPrefill {
  const ImportPrefill({required this.url, this.name});

  final String url;
  final String? name;

  @override
  bool operator ==(Object other) =>
      other is ImportPrefill && other.url == url && other.name == name;

  @override
  int get hashCode => Object.hash(url, name);
}

String _tryDecode(String value) {
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return value;
  }
}

ImportPrefill? parseImportDeepLink(String raw) {
  final href = raw.trim();
  if (href.isEmpty || href.length > 8192) return null;
  final uri = Uri.tryParse(href);
  if (uri == null || !uri.hasScheme) return null;
  final scheme = uri.scheme.toLowerCase();
  final pathSegments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  final action = (uri.host.isNotEmpty
          ? uri.host
          : (pathSegments.isNotEmpty ? pathSegments.first : ''))
      .toLowerCase();

  final nameFromQuery = uri.queryParameters['name'];
  final fragment = uri.fragment.replaceFirst(RegExp(r'^/'), '');
  final nameFromHash = fragment.isNotEmpty ? _tryDecode(fragment) : '';
  final nameRaw = (nameFromQuery != null && nameFromQuery.isNotEmpty)
      ? nameFromQuery
      : nameFromHash;
  final trimmedName = nameRaw.trim();
  final name = trimmedName.isEmpty ? null : _tryDecode(trimmedName);

  final subUrl = uri.queryParameters['url']?.trim();
  if (subUrl == null || subUrl.isEmpty) return null;

  if (scheme == 'clash') {
    if (action == 'install-config' ||
        action == 'install' ||
        action.isEmpty ||
        uri.queryParameters.containsKey('url')) {
      return ImportPrefill(url: _tryDecode(subUrl), name: name);
    }
    return null;
  }

  if (scheme == 'sing-box' || scheme == 'singbox') {
    if (action == 'import-remote-profile' ||
        action == 'install-config' ||
        action == 'import' ||
        action.isEmpty ||
        uri.queryParameters.containsKey('url')) {
      return ImportPrefill(url: _tryDecode(subUrl), name: name);
    }
    return null;
  }

  return null;
}

ImportPrefill? parseImportDeepLinks(Iterable<String> args) {
  for (final raw in args) {
    final parsed = parseImportDeepLink(raw);
    if (parsed != null) return parsed;
  }
  return null;
}

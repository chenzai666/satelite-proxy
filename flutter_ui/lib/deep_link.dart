import 'package:flutter/foundation.dart';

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

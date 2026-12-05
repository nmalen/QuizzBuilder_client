import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source audit of the screens: no caught error may be turned into text there,
/// logs apart. Failures reach the player through `ui/error_messages.dart` only.
final _forbidden = <String, RegExp>{
  'an error turned into a string': RegExp(
    r'\b(e|err|error|exception)[!?]?\.toString\(\)',
  ),
  'an error interpolated in a string': RegExp(
    r'\$\{?(e|err|error|exception)\b',
  ),
  'the message of an error': RegExp(
    r'\b(e|err|exception|[\w.]*\.error[!?]?)\.message\b',
  ),
  'an error shown as it is': RegExp(
    r'Text\(\s*(e|err|exception|[\w.]*\.(error|statsError|themeAccessError)!?)\s*[,)?]',
  ),
};

/// In these two lines `error` already holds a translated message.
const _translatedAlready = {
  'lib/ui/game_screen_solo.dart':
      r"'${AppLocalizations.of(context)!.errorLoadingThemes}: $error',",
  'lib/ui/game_screen_multiplayer.dart':
      r": '${l10n.errorLoadingThemes}: $error';",
};

/// [source] without the calls that only write to a log.
String _withoutLogs(String source) {
  final out = StringBuffer();
  var from = 0;
  for (final call in RegExp(r'\b(debugPrint|pushLog)\(').allMatches(source)) {
    if (call.start < from) continue;
    out.write(source.substring(from, call.start));
    var depth = 1;
    var i = call.end;
    while (i < source.length && depth > 0) {
      if (source[i] == '(') depth++;
      if (source[i] == ')') depth--;
      i++;
    }
    from = i;
  }
  out.write(source.substring(from));
  return out.toString();
}

List<String> _findings(String path, String source) {
  var code = _withoutLogs(source);
  final allowed = _translatedAlready[path];
  if (allowed != null) code = code.replaceFirst(allowed, '');
  return [
    for (final rule in _forbidden.entries)
      for (final match in rule.value.allMatches(code))
        '$path: ${rule.key}: ${match.group(0)}',
  ];
}

void main() {
  test('no screen turns a caught error into text', () {
    final files = [
      File('lib/main.dart'),
      for (final dir in ['lib/ui', 'lib/widgets'])
        ...Directory(dir)
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart')),
    ];
    expect(files.length, greaterThan(20));
    expect([
      for (final f in files) ..._findings(f.path, f.readAsStringSync()),
    ], isEmpty);
  });

  test('no English failure sentence is left in the authentication code', () {
    for (final path in [
      'lib/providers/auth_provider.dart',
      'lib/services/auth_service.dart',
    ]) {
      final source = _withoutLogs(File(path).readAsStringSync());
      // Up to the refresh: sign-up, sign-in, password reset and start-up.
      final end = path.endsWith('auth_service.dart')
          ? source.indexOf('Future<bool> refreshAccessToken')
          : source.length;
      expect(
        source.substring(0, end),
        isNot(
          matches(
            RegExp(
              r"'(Error: |Invalid |Cannot reach|Connection timeout\. |Initialization error|This username|An account with)",
            ),
          ),
        ),
        reason: path,
      );
    }
  });

  test('the audit catches what it is meant to', () {
    for (final sample in [
      r'_error = e.toString();',
      r"_error = 'Purchase stream error: $error';",
      r"Text('Failed: ${e}')",
      r'content: Text(purchase.error?.message ?? fallback),',
      r'Text(e.message),',
      r'Text(catalog.error ?? fallback)',
      r'Text(authProvider.error!),',
      r'l10n.storeRestoreFailed(error.toString())',
    ]) {
      expect(_findings('sample.dart', sample), isNotEmpty, reason: sample);
    }
    for (final sample in [
      r"debugPrint('failed: $e');",
      "debugPrint(\n  '[store] failed (non-fatal): \$e',\n);",
      r'Text(l10n.errorGenericTryAgain)',
      r'storeErrorMessage(l10n, e)',
    ]) {
      expect(_findings('sample.dart', sample), isEmpty, reason: sample);
    }
  });
}

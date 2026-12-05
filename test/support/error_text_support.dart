import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:QuizzBuilder/l10n/app_localizations.dart';

/// A localized app around [home].
Widget localizedApp(Widget home, {String locale = 'en'}) => MaterialApp(
  locale: Locale(locale),
  localizationsDelegates: const [
    AppLocalizations.delegate,
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
  ],
  supportedLocales: AppLocalizations.supportedLocales,
  home: home,
);

/// What an error must never look like on screen: an exception rendered as a
/// string, a response body, or one of the server's English sentences.
final RegExp rawErrorText = RegExp(
  r"Exception|Error:|ErrorDetail|\{'|\{code|<html|status_code|"
  r'Insufficient credits|Theme already unlocked|Receipt verification|'
  r'Transaction already|Question not found|Request was throttled|'
  r'No active account|Purchase stream|Store products|Store query',
);

/// Every text currently on screen.
List<String> shownTexts(WidgetTester tester) => [
  for (final text in tester.widgetList<Text>(find.byType(Text)))
    text.data ?? text.textSpan?.toPlainText() ?? '',
];

void expectNoRawError(WidgetTester tester) {
  expect(shownTexts(tester).where(rawErrorText.hasMatch).toList(), isEmpty);
}

/// Pumps [total] in small steps: delayed answers and animations go through
/// without waiting for a screen that never settles.
Future<void> pumpFor(WidgetTester tester, Duration total) async {
  const step = Duration(milliseconds: 100);
  for (var left = total; left > Duration.zero; left -= step) {
    await tester.pump(step);
  }
}

import 'package:flutter/widgets.dart';

/// Global language scope synchronized with `AppSettings.locale`.
class AppLocale extends InheritedWidget {
  const AppLocale({
    super.key,
    required this.english,
    required super.child,
  });

  final bool english;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppLocale>()?.english ?? false;

  @override
  bool updateShouldNotify(AppLocale oldWidget) => english != oldWidget.english;
}

extension AppLocaleContext on BuildContext {
  bool get isEn => AppLocale.of(this);
  String tr(String zh, String en) => isEn ? en : zh;
}

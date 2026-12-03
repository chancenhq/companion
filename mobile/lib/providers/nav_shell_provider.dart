import 'package:flutter/foundation.dart';
import '../services/preferences_service.dart';

/// Holds the selected navigation shell (bottom tabs vs. hamburger drawer).
///
/// Dev-switchable only — [MainNavigationScreen] reads [useDrawer] to decide
/// which shell to render, and the Settings screen flips it via [setUseDrawer].
/// The choice persists through [PreferencesService] so it survives restarts.
class NavShellProvider with ChangeNotifier {
  NavShellProvider() {
    _load();
  }

  bool _useDrawer = false;
  bool get useDrawer => _useDrawer;

  Future<void> _load() async {
    _useDrawer = await PreferencesService.instance.getNavDrawerShell();
    notifyListeners();
  }

  Future<void> setUseDrawer(bool value) async {
    if (_useDrawer == value) return;
    _useDrawer = value;
    notifyListeners();
    await PreferencesService.instance.setNavDrawerShell(value);
  }
}

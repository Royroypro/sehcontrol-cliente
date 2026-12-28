import 'package:flutter/material.dart';

import 'common.dart';
import 'main.dart';
import 'mobile/pages/screencam_page.dart';

/// ScreenCam for Android on its own, for phones without remote control. Same
/// code and account as Sehcontrol. See docs/SCREENCAM_ANDROID.md to build it.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  kBootArgs = [];
  isScreenCamApp = true;
  runMobileApp(home: const ScreenCamPage());
}

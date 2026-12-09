// production_fonts.dart
//
// Widget tests default to a square test font whose every glyph is one full
// em wide, so text renders far wider than on a device. That inflates rows
// and wraps titles into extra lines, producing RenderFlex overflows that
// production never sees.
//
// The app bundles no fonts (pubspec.yaml leaves the fonts section
// commented out), so Android renders with Roboto. Loading the same TTFs in
// the test makes layout assertions measure what the device measures.
//
// The files live in test/assets/fonts (copied from the Flutter SDK's
// bin/cache/artifacts/material_fonts). Paths are relative to the package
// root, which is the working directory `flutter test` uses.
//
// Note: this pins Android's metrics. iOS renders SF Pro, whose glyph widths
// differ, so this narrows - but does not remove - cross-platform font
// variance.

import 'dart:io' show File;

import 'package:flutter/services.dart' show FontLoader;

/// Registers Roboto regular/medium/bold for the current test binary.
///
/// Call once from `setUpAll` in a suite that lays out production widgets.
Future<void> loadProductionFonts() async {
  final loader = FontLoader('Roboto');

  for (final path in <String>[
    'test/assets/fonts/roboto-regular.ttf',
    'test/assets/fonts/roboto-medium.ttf',
    'test/assets/fonts/roboto-bold.ttf',
  ]) {
    loader.addFont(
      File(path).readAsBytes().then((bytes) => bytes.buffer.asByteData()),
    );
  }

  await loader.load();
}

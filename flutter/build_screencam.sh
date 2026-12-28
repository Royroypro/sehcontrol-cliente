#!/usr/bin/env bash
# Builds ScreenCam for Android as an app of its own. Needs the same as the
# usual APK, with the native libraries already in android/app/src/main/jniLibs.
set -e
cd "$(dirname "$0")"
# Gradle does not notice that the resources of the other app were merged last.
clean_resources() {
  local dir=build/app/intermediates
  rm -rf $dir/incremental/mergeReleaseResources $dir/incremental/release \
    $dir/merged_res $dir/merged-not-compiled-resources $dir/merged_res_blame_folder
}
clean_resources
trap clean_resources EXIT
flutter=flutter
command -v flutter.bat >/dev/null && flutter=flutter.bat
SCREENCAM_ONLY=true $flutter build apk --release \
  --target-platform android-arm64,android-arm -t lib/main_screencam.dart
mv build/app/outputs/flutter-apk/app-release.apk build/app/outputs/flutter-apk/screencam.apk

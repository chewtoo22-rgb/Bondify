# R8 keep rules for Bondify's release build (isMinifyEnabled = true).
#
# The Go core reaches the app through gomobile's JNI bridge (libs/bondifymobile.aar, built by
# mobile/build_aar.sh with `gomobile bind ./mobile` and no -javapkg). The native side looks up
# these Java classes and members by name, so R8 must neither remove nor rename them:
#   go.**     -- gomobile runtime (go.Seq, go.Seq$Ref, go.Universe, go.error, ...)
#   mobile.** -- generated bindings for ./mobile (mobile.Mobile, mobile.Tunnel, mobile.TunnelBuilder)
# Removing either rule lets R8 strip or rename classes that are only reached from native code,
# which crashes the release APK at runtime while debug builds keep working.
# qa/validate_android_release_contract.py fails the release contract if these rules go missing.
-keep class go.** { *; }
-keep class mobile.** { *; }

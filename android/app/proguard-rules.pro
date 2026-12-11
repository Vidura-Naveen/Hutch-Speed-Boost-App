# Referenced by name from AndroidManifest.xml and by the platform channels.
-keep class com.hutch.hutch_boost.** { *; }

# Flutter embedding keeps its own rules; these silence the R8 warnings that the
# shrinker emits for optional Play Core classes Flutter references but never uses.
-dontwarn com.google.android.play.core.**

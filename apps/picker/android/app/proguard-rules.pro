# shared_preferences_android 2.5 calls its Kotlin API through JNI, which R8 can't see, so release builds stripped it
# or renamed it and the app hung on its splash (NoSuchMethodError: SharedPreferencesApiRegistrar.getAll).
-keep class io.flutter.plugins.sharedpreferences.** { *; }
# Its JNI bridge finds Kotlin classes (coroutines, Result, ...) and the jni package's helpers by name, so keep those too.
-keep class kotlin.** { *; }
-keep class kotlinx.coroutines.** { *; }
-keep class com.github.dart_lang.jni.** { *; }

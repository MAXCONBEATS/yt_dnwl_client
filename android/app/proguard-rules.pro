# Keep youtubedl-android runtime classes and metadata.
-keep class com.yausername.** { *; }
-dontwarn com.yausername.**

# Keep jackson internals used by youtubedl-android.
-keep class com.fasterxml.jackson.** { *; }
-keepattributes Signature,*Annotation*
-dontwarn com.fasterxml.jackson.**

# Keep Apache commons classes often used by transitive deps.
-keep class org.apache.commons.** { *; }
-dontwarn org.apache.commons.**

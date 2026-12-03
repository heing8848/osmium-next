# Keep Flutter embedding & Osmium native JNI/MethodChannel entry points
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.embedding.** { *; }
-keep class com.osmium.osmium_mobile.** { *; }

# Keep MLKit barcode / QR scanner classes (mobile_scanner)
-keep class com.google.mlkit.** { *; }
-keep class com.google.android.gms.** { *; }
-dontwarn com.google.mlkit.**
-dontwarn com.google.android.gms.**
-dontwarn com.google.android.odml.**

# Keep WebView JS interfaces & secure storage crypto providers
-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod
-keep class * extends android.webkit.WebViewClient { *; }
-keep class * extends android.webkit.WebChromeClient { *; }
-dontwarn javax.annotation.**
-dontwarn org.bouncycastle.**
-dontwarn com.google.crypto.tink.**
-dontwarn com.google.android.play.core.**

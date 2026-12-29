# Kawi Android Release R8 / ProGuard Rules

# Required for Kokoro TTS (flutter_onnxruntime -> onnxruntime-android:1.32.0):
# libonnxruntime4j_jni.so looks up ai.onnxruntime.* classes and methods via JNI
# FindClass/GetMethodID (e.g., TensorInfo in convertToTensorInfo during OrtSession.run),
# which are omitted from the upstream AAR's proguard.txt.
-keep class ai.onnxruntime.** { *; }

# Preserve the vendored flutter_onnxruntime FlutterPlugin entry point.
-keep class com.masicai.flutteronnxruntime.FlutterOnnxruntimePlugin { *; }

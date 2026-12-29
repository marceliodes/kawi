# ONNX Runtime's JNI bridge (libonnxruntime4j_jni.so) dynamically resolves
# classes, fields, and constructors/methods under ai.onnxruntime.* via
# FindClass/GetMethodID (e.g., convertToTensorInfo in Java_ai_onnxruntime_OrtSession_run),
# while onnxruntime-android:1.32.0's bundled proguard.txt only keeps TelemetryInitializer.
-keep class ai.onnxruntime.** { *; }

# Keep the FlutterPlugin entry point across primary and background FlutterEngines.
-keep class com.masicai.flutteronnxruntime.FlutterOnnxruntimePlugin { *; }

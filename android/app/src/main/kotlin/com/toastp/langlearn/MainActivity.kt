package com.toastp.langlearn

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MediaSessionPlugin(this, flutterEngine.dartExecutor.binaryMessenger)
        CheckinWidgetBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        HttpBridge(flutterEngine.dartExecutor.binaryMessenger)
        OfflineAsrPlugin(flutterEngine.dartExecutor.binaryMessenger)
    }
}

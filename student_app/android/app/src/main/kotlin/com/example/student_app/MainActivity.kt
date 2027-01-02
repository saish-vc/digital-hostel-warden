package com.example.student_app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var tinyAsrChannel: TinyAsrChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        tinyAsrChannel = TinyAsrChannel(this, flutterEngine.dartExecutor.binaryMessenger).also {
            it.register()
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        tinyAsrChannel?.onRequestPermissionsResult(requestCode, grantResults)
    }

    override fun onDestroy() {
        tinyAsrChannel?.dispose()
        tinyAsrChannel = null
        super.onDestroy()
    }
}

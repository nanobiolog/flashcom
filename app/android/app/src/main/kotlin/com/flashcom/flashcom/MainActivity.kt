package com.flashcom.flashcom

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var hw: FlashHw? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        hw = FlashHw(this, flutterEngine)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        hw?.onPermissionResult(requestCode, grantResults)
    }

    override fun onDestroy() {
        hw?.dispose()
        hw = null
        super.onDestroy()
    }
}

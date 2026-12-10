package com.flashcom.flashcom

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var hw: FlashHw? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        hw = FlashHw(this, flutterEngine)
    }

    override fun onDestroy() {
        hw?.dispose()
        hw = null
        super.onDestroy()
    }
}

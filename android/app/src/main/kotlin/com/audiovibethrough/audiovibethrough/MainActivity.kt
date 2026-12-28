package com.audiovibethrough.audiovibethrough

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private lateinit var channel: MethodChannel
    private var multicastLock: WifiManager.MulticastLock? = null
    private var pendingPermission: MethodChannel.Result? = null
    private var scoActive = false

    private val audioManager by lazy { getSystemService(Context.AUDIO_SERVICE) as AudioManager }

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>?) = notifyDevices()
        override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>?) = notifyDevices()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "avt/android")
        channel.setMethodCallHandler(::onCall)
        audioManager.registerAudioDeviceCallback(deviceCallback, Handler(Looper.getMainLooper()))
    }

    override fun onDestroy() {
        audioManager.unregisterAudioDeviceCallback(deviceCallback)
        multicastLock?.let { if (it.isHeld) it.release() }
        super.onDestroy()
    }

    private fun notifyDevices() {
        if (::channel.isInitialized) channel.invokeMethod("devicesChanged", null)
    }

    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "listDevices" -> result.success(listDevices(call.argument<Boolean>("input") ?: true))
                "requestPermissions" -> requestPermissions(result)
                "startService" -> {
                    val i = Intent(this, AudioService::class.java)
                        .putExtra(AudioService.EXTRA_TEXT, call.argument<String>("text"))
                    ContextCompat.startForegroundService(this, i)
                    result.success(null)
                }
                "stopService" -> {
                    stopService(Intent(this, AudioService::class.java))
                    result.success(null)
                }
                "acquireMulticast" -> {
                    if (multicastLock == null) {
                        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                        multicastLock = wm.createMulticastLock("AudioVibeThrough:discovery").apply {
                            setReferenceCounted(false)
                        }
                    }
                    multicastLock?.acquire()
                    result.success(null)
                }
                "releaseMulticast" -> {
                    multicastLock?.let { if (it.isHeld) it.release() }
                    result.success(null)
                }
                "prepareInput" -> {
                    prepareInput(call.argument<Int>("id"))
                    result.success(null)
                }
                "releaseInput" -> {
                    releaseInput()
                    result.success(null)
                }
                "isIgnoringBatteryOptimizations" -> {
                    val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                    result.success(pm.isIgnoringBatteryOptimizations(packageName))
                }
                "requestIgnoreBatteryOptimizations" -> {
                    @SuppressLint("BatteryLife")
                    val i = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                        .setData(Uri.parse("package:$packageName"))
                    startActivity(i)
                    result.success(null)
                }
                "deviceName" -> {
                    val name = Settings.Global.getString(contentResolver, "device_name")
                    result.success(name ?: "${Build.MANUFACTURER} ${Build.MODEL}")
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("avt", e.message, null)
        }
    }

    private fun typeName(t: Int): String = when (t) {
        AudioDeviceInfo.TYPE_BUILTIN_MIC -> "builtin"
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "builtin"
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired"
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "wired"
        AudioDeviceInfo.TYPE_USB_HEADSET -> "usb"
        AudioDeviceInfo.TYPE_USB_DEVICE -> "usb"
        AudioDeviceInfo.TYPE_USB_ACCESSORY -> "usb"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bluetooth_sco"
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "bluetooth"
        26 /* TYPE_BLE_HEADSET */ -> "bluetooth"
        27 /* TYPE_BLE_SPEAKER */ -> "bluetooth"
        AudioDeviceInfo.TYPE_HDMI -> "hdmi"
        else -> "other"
    }

    private fun label(d: AudioDeviceInfo): String {
        val kind = when (d.type) {
            AudioDeviceInfo.TYPE_BUILTIN_MIC -> "Built-in mic"
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "Built-in speaker"
            AudioDeviceInfo.TYPE_WIRED_HEADSET -> "Wired headset"
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "Wired headphones"
            AudioDeviceInfo.TYPE_USB_HEADSET -> "USB headset"
            AudioDeviceInfo.TYPE_USB_DEVICE -> "USB audio"
            AudioDeviceInfo.TYPE_USB_ACCESSORY -> "USB accessory"
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "Bluetooth headset (call mode)"
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "Bluetooth"
            AudioDeviceInfo.TYPE_HDMI -> "HDMI"
            AudioDeviceInfo.TYPE_LINE_ANALOG -> "Headphone jack (line out)"
            26, 27 -> "Bluetooth LE"
            else -> "Audio device"
        }
        val product = d.productName?.toString()?.trim().orEmpty()
        val addr = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) d.address.orEmpty() else ""
        val extra = when {
            d.type == AudioDeviceInfo.TYPE_BUILTIN_MIC && addr.isNotEmpty() -> " ($addr)"
            product.isNotEmpty() && product != Build.MODEL -> " â€“ $product"
            else -> ""
        }
        return kind + extra
    }

    private fun listDevices(input: Boolean): List<Map<String, Any>> {
        val flag = if (input) AudioManager.GET_DEVICES_INPUTS else AudioManager.GET_DEVICES_OUTPUTS
        val skip = setOf(
            AudioDeviceInfo.TYPE_TELEPHONY,
            AudioDeviceInfo.TYPE_REMOTE_SUBMIX,
            AudioDeviceInfo.TYPE_FM_TUNER,
            AudioDeviceInfo.TYPE_BUILTIN_EARPIECE,
            AudioDeviceInfo.TYPE_IP,
            AudioDeviceInfo.TYPE_BUS,
            34, // TYPE_ECHO_REFERENCE (internal)
        )
        return audioManager.getDevices(flag)
            .filter { it.type !in skip }
            .map { mapOf("id" to it.id, "name" to label(it), "type" to typeName(it.type)) }
    }

    private fun requestPermissions(result: MethodChannel.Result) {
        val wanted = mutableListOf(Manifest.permission.RECORD_AUDIO)
        if (Build.VERSION.SDK_INT >= 33) wanted.add(Manifest.permission.POST_NOTIFICATIONS)
        if (Build.VERSION.SDK_INT >= 31) wanted.add(Manifest.permission.BLUETOOTH_CONNECT)
        val missing = wanted.filter {
            ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            result.success(true)
            return
        }
        pendingPermission?.success(false)
        pendingPermission = result
        ActivityCompat.requestPermissions(this, missing.toTypedArray(), 4711)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != 4711) return
        val mic = ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        pendingPermission?.success(mic)
        pendingPermission = null
    }

    /** Bluetooth headset mics only deliver audio in "call" (SCO) mode. */
    @Suppress("DEPRECATION")
    private fun prepareInput(id: Int?) {
        releaseInput()
        val dev = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS).firstOrNull { it.id == id } ?: return
        if (dev.type != AudioDeviceInfo.TYPE_BLUETOOTH_SCO) return
        audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
        if (Build.VERSION.SDK_INT >= 31) {
            val out = audioManager.availableCommunicationDevices.firstOrNull {
                it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
            }
            if (out != null) audioManager.setCommunicationDevice(out)
        } else {
            audioManager.startBluetoothSco()
            audioManager.isBluetoothScoOn = true
        }
        scoActive = true
    }

    @Suppress("DEPRECATION")
    private fun releaseInput() {
        if (!scoActive) return
        if (Build.VERSION.SDK_INT >= 31) {
            audioManager.clearCommunicationDevice()
        } else {
            audioManager.isBluetoothScoOn = false
            audioManager.stopBluetoothSco()
        }
        audioManager.mode = AudioManager.MODE_NORMAL
        scoActive = false
    }
}

package io.github.thezenox.thermalab

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build

/** Microphones the phone offers, and how to switch Bluetooth ones on. */
object AudioInputs {
    private val usableTypes = setOf(
        AudioDeviceInfo.TYPE_BUILTIN_MIC,
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_USB_DEVICE,
        AudioDeviceInfo.TYPE_USB_HEADSET,
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        26, // AudioDeviceInfo.TYPE_BLE_HEADSET (API 31)
    )

    fun typeName(type: Int): String = when (type) {
        AudioDeviceInfo.TYPE_BUILTIN_MIC -> "builtin"
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired"
        AudioDeviceInfo.TYPE_USB_DEVICE, AudioDeviceInfo.TYPE_USB_HEADSET -> "usb"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bluetooth"
        26 -> "ble"
        else -> "other"
    }

    fun isBluetooth(device: AudioDeviceInfo) =
        device.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO || device.type == 26

    /** Stable key for a device (IDs change when devices reconnect). */
    fun key(device: AudioDeviceInfo): String =
        "${typeName(device.type)}|${device.address}|${device.productName}"

    fun list(context: Context): List<AudioDeviceInfo> {
        val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        return am.getDevices(AudioManager.GET_DEVICES_INPUTS)
            .filter { it.type in usableTypes }
    }

    fun describe(context: Context): List<Map<String, Any>> = list(context).map {
        mapOf(
            "key" to key(it),
            "type" to typeName(it.type),
            "name" to it.productName.toString(),
            "address" to (it.address ?: ""),
        )
    }

    fun find(context: Context, key: String?): AudioDeviceInfo? =
        if (key == null) null else list(context).firstOrNull { key(it) == key }

    /**
     * Bluetooth microphones only deliver audio while the phone routes a
     * call-style connection to them. Returns a function that undoes it.
     */
    fun routeTo(context: Context, device: AudioDeviceInfo): () -> Unit {
        val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val target = am.availableCommunicationDevices.firstOrNull {
                it.type == device.type && it.address == device.address
            } ?: am.availableCommunicationDevices.firstOrNull { it.type == device.type }
            if (target != null && am.setCommunicationDevice(target)) {
                return { am.clearCommunicationDevice() }
            }
            return {}
        }
        @Suppress("DEPRECATION")
        run {
            am.startBluetoothSco()
            am.isBluetoothScoOn = true
        }
        return {
            @Suppress("DEPRECATION")
            run {
                am.isBluetoothScoOn = false
                am.stopBluetoothSco()
            }
        }
    }
}

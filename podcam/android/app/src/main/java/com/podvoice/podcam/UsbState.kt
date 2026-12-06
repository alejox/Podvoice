package com.podvoice.podcam

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.provider.Settings
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Estado del cable USB, para guiar al usuario:
 * - con depuracion USB, el PC conecta solo por el cable (adb forward);
 * - sin depuracion, sugerimos el Anclaje USB, que crea una red por el cable sin activar nada de desarrollador.
 */
data class UsbState(val cable: Boolean, val adb: Boolean, val tetherIps: List<String>) {
    val tethering get() = tetherIps.isNotEmpty()
    /** Cable conectado pero sin una forma de usarlo todavia. */
    val needsTetherHint get() = cable && !adb && !tethering

    companion object {
        private val tetherPrefixes = listOf("rndis", "usb", "ncm")

        fun isTetherInterface(name: String) = tetherPrefixes.any { name.startsWith(it) }

        fun read(ctx: Context): UsbState {
            val battery = ctx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val plugged = battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
            val adb = try { Settings.Global.getInt(ctx.contentResolver, Settings.Global.ADB_ENABLED, 0) == 1 } catch (_: Exception) { false }
            val ips = try {
                NetworkInterface.getNetworkInterfaces().toList()
                    .filter { it.isUp && isTetherInterface(it.name) }
                    .flatMap { it.inetAddresses.toList() }
                    .filterIsInstance<Inet4Address>()
                    .mapNotNull { it.hostAddress }
            } catch (_: Exception) { emptyList() }
            return UsbState(cable = plugged and BatteryManager.BATTERY_PLUGGED_USB != 0, adb = adb, tetherIps = ips)
        }

        /** Abre la pantalla de Anclaje USB (cada fabricante la llama distinto); si no, los ajustes de red. */
        fun openTetherSettings(ctx: Context) {
            val candidates = listOf(
                Intent().setComponent(ComponentName("com.android.settings", "com.android.settings.TetherSettings")),
                Intent().setComponent(ComponentName("com.android.settings", "com.android.settings.Settings\$TetherSettingsActivity")),
                Intent(Settings.ACTION_WIRELESS_SETTINGS),
                Intent(Settings.ACTION_SETTINGS),
            )
            for (i in candidates) {
                try { ctx.startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); return } catch (_: Exception) {}
            }
        }
    }
}

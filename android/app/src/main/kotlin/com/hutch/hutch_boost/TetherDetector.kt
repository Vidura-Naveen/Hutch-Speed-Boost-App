package com.hutch.hutch_boost

import android.util.Log
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Best-effort detection of an active hotspot or USB/Bluetooth tether.
 *
 * There is no public API for this. `WifiManager.isWifiApEnabled()` has been hidden
 * since Android 9 and `TetheringManager`'s interface callbacks are a system API, so
 * the only approach available to a normal app is to look for the tether interface
 * itself: it only exists, is only up, and only carries a private IPv4 address while
 * tethering is actually running.
 *
 * Some vendor ROMs hide the AP interface from this enumeration. When that happens the
 * result is a false negative, which the UI reports plainly so the user can fall back
 * to the always-on screen-off mode instead.
 */
object TetherDetector {

    private const val TAG = "TetherDetector"

    /** Interface names vendors use for the AP side and for USB/Bluetooth tethers. */
    private val TETHER_PREFIXES = listOf(
        "ap",        // ap0, ap_br_wlan0
        "swlan",     // Samsung
        "softap",
        "wlan1",     // second wlan is the AP on many chipsets
        "wlan0_ap",
        "rndis",     // USB tether
        "usb",
        "bt-pan"     // Bluetooth tether
    )

    fun isTethering(): Boolean {
        try {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return false
            for (nic in interfaces) {
                if (nic.isLoopback || !nic.isUp) continue

                val name = nic.name?.lowercase() ?: continue
                if (TETHER_PREFIXES.none { name.startsWith(it) }) continue

                // An interface that exists but holds no IPv4 address is not carrying
                // a tethered client yet.
                val hasPrivateIpv4 = nic.inetAddresses.asSequence().any { address ->
                    address is Inet4Address &&
                        !address.isLoopbackAddress &&
                        (address.isSiteLocalAddress || address.isLinkLocalAddress)
                }
                if (hasPrivateIpv4) return true
            }
        } catch (e: Exception) {
            // SocketException on some ROMs when the app cannot enumerate interfaces.
            Log.w(TAG, "interface enumeration failed: ${e.message}")
        }
        return false
    }
}

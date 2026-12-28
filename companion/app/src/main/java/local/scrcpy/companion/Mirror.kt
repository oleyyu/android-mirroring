package local.scrcpy.companion

import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import java.net.Inet4Address
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

enum class Status {
    OFF, CHECKING, NO_WIFI, NOT_ALLOWED, FAILED, READY,

    /** Neither root access, nor the permission granted by the Mac. */
    NOT_SET_UP,

    /** Without root, the system does it itself, and does not let the apps do it. */
    SYSTEM;

    /** The feature could not be turned on, but the reason must be displayed. */
    val isExplanation get() = this == NOT_SET_UP || this == SYSTEM
}

/**
 * [address] is "ip:port" (or only the ip, without root), known only when the status is READY.
 * [hotspot] is set if the phone is not connected to Wi-Fi but its hotspot is on (see [Hotspot]).
 * Without root, the [ssid] is not known.
 */
data class State(
    val status: Status,
    val ssid: String? = null,
    val address: String? = null,
    val hotspot: Boolean = false,
)

private data class Wifi(val ssid: String, val bssid: String)

/**
 * Keeps wireless debugging enabled on the networks chosen by the user.
 *
 * With root access, no confirmation is ever asked by the system, see [RootMain].
 *
 * Without root, the permission WRITE_SECURE_SETTINGS (granted once by the Mac, with `pm grant`)
 * allows to enable the setting, but the system asks the user on each access point, unless they
 * ticked "Always allow on this network". So it is only done in the background on the networks where
 * it was accepted before, and only once per connection. Since Android 17, this permission is not
 * sufficient anymore, but the system enables wireless debugging again itself on these networks.
 */
object Mirror {
    const val TAG = "MirroringCompanion"
    private const val ADB_WIFI = "adb_wifi_enabled"
    private const val ANDROID_17 = 37
    private const val JOB_SETTING = 1
    private const val JOB_PERIODIC = 2
    private val BSSID = Regex("BSSID: ((?:[0-9a-f]{2}:){5}[0-9a-f]{2})", RegexOption.IGNORE_CASE)
    private val CONNECTED = Regex("^Wifi is connected to \"(.*)\"$", RegexOption.MULTILINE)

    // All the operations are serialized
    private val executor = Executors.newSingleThreadExecutor()

    private fun prefs(c: Context) = c.getSharedPreferences("mirroring", Context.MODE_PRIVATE)
    fun isOn(c: Context) = prefs(c).getBoolean("on", false)
    fun networks(c: Context): List<String> =
        prefs(c).getStringSet("networks", emptySet())!!.sortedBy { it.lowercase() }

    /** Whether root access was granted the last time it was needed. */
    fun isRoot(c: Context) = prefs(c).getBoolean("root", true)
    private fun setRoot(c: Context, root: Boolean) {
        if (root != isRoot(c)) prefs(c).edit().putBoolean("root", root).apply()
    }

    private fun canWriteSettings(c: Context) = Build.VERSION.SDK_INT < ANDROID_17 &&
        c.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) ==
            PackageManager.PERMISSION_GRANTED

    fun isAdbWifiEnabled(c: Context) = Settings.Global.getInt(c.contentResolver, ADB_WIFI, 0) == 1

    /** Run [block] in the background, then [done] with its result (on the same thread). */
    fun run(block: () -> State, done: (State) -> Unit = {}) = executor.execute {
        val state = try {
            block()
        } catch (e: Exception) {
            Log.w(TAG, "Operation failed", e)
            State(Status.FAILED)
        }
        Log.i(TAG, "status=${state.status}")
        done(state)
    }

    /** The user turned the feature on: allow the current network too, it is what they expect. */
    fun turnOn(c: Context): State {
        val out = su("cmd wifi status; cmd deviceidle whitelist +${c.packageName}")
        setRoot(c, out != null)
        if (out == null && !canWriteSettings(c)) return State(noAccess())
        prefs(c).edit().putBoolean("on", true).apply()
        watch(c)
        if (out == null) return ensureWithoutRoot(c, ask = true)
        parseWifi(out)?.let { addNetwork(c, it.ssid) }
        return ensure(c)
    }

    fun turnOff(c: Context): State {
        prefs(c).edit().putBoolean("on", false).apply()
        unwatch(c)
        if (su("settings put global $ADB_WIFI 0") != null) {
            Hotspot.stop(c)
        } else if (canWriteSettings(c)) {
            Settings.Global.putInt(c.contentResolver, ADB_WIFI, 0)
        }
        return State(Status.OFF)
    }

    fun allowCurrent(c: Context): State {
        val out = su("cmd wifi status") ?: return ensureWithoutRoot(c, ask = true)
        val wifi = parseWifi(out) ?: return State(Status.NO_WIFI)
        addNetwork(c, wifi.ssid)
        return ensure(c)
    }

    private fun addNetwork(c: Context, ssid: String) =
        prefs(c).edit().putStringSet("networks", networks(c).toSet() + ssid).apply()

    fun removeNetwork(c: Context, ssid: String): State {
        prefs(c).edit().putStringSet("networks", networks(c).toSet() - ssid).apply()
        val out = su("cmd wifi status") ?: return ensure(c)
        if (parseWifi(out)?.ssid == ssid) su("settings put global $ADB_WIFI 0")
        return ensure(c)
    }

    /** Enable wireless debugging if it must be. */
    fun ensure(c: Context): State {
        if (!isOn(c)) return State(Status.OFF)
        val status = su("cmd wifi status")
        setRoot(c, status != null)
        if (status == null) return ensureWithoutRoot(c, ask = false)
        val hotspot = Hotspot.sync(c)
        val wifi = parseWifi(status)
        if (wifi == null) {
            watchNextConnection(c)
            return if (hotspot != null) State(Status.READY, null, hotspot, hotspot = true)
                   else State(Status.NO_WIFI)
        }
        if (wifi.ssid !in networks(c)) return State(Status.NOT_ALLOWED, wifi.ssid)

        // Allowing again a network when it is already enabled does nothing
        val allow = if (isAdbWifiEnabled(c)) "" else wifi.bssid
        val out = su("CLASSPATH='${c.packageCodePath}' app_process /system/bin " +
            "${RootMain::class.java.name} $allow; ip -4 -o addr show wlan0").orEmpty()
        val port = Regex("^port=(\\d+)$", RegexOption.MULTILINE).find(out)?.groupValues?.get(1)
        val ip = Regex("inet ([0-9.]+)").find(out)?.groupValues?.get(1)
        if (port != null && ip != null) return State(Status.READY, wifi.ssid, "$ip:$port")
        Log.w(TAG, "Could not enable: ${out.trim()}")
        return State(Status.FAILED, wifi.ssid)
    }

    private fun noAccess() =
        if (Build.VERSION.SDK_INT >= ANDROID_17) Status.SYSTEM else Status.NOT_SET_UP

    /** If [ask] is set, the user is in front of the screen: the system may ask for a confirmation. */
    private fun ensureWithoutRoot(c: Context, ask: Boolean): State {
        if (!canWriteSettings(c)) return State(noAccess())
        val cm = c.getSystemService(ConnectivityManager::class.java)
        val network = wifiNetwork(cm)
        val link = network?.let { cm.getLinkProperties(it) }
        if (link == null) {
            watchNextConnection(c)
            return State(Status.NO_WIFI)
        }
        val id = networkId(link)
        val known = prefs(c).getStringSet("known", emptySet())!!
        if (!isAdbWifiEnabled(c)) {
            val refused = prefs(c).getLong("refused", 0) == network.networkHandle
            if (!ask && (id !in known || refused)) return State(Status.NOT_ALLOWED)
            Settings.Global.putInt(c.contentResolver, ADB_WIFI, 1)
            if (!staysEnabled(c)) {
                // The system is asking for a confirmation. If it is accepted, the setting changes
                // again. Otherwise, do not insist: the question would come back again and again.
                prefs(c).edit().putLong("refused", network.networkHandle).apply()
                return State(Status.NOT_ALLOWED)
            }
        }
        prefs(c).edit().putStringSet("known", known + id).remove("refused").apply()
        val ip = link.linkAddresses.map { it.address }.firstOrNull { it is Inet4Address }
        return State(Status.READY, null, ip?.hostAddress)
    }

    /** The system disables the setting immediately if the access point is not trusted. */
    private fun staysEnabled(c: Context): Boolean {
        repeat(6) {
            Thread.sleep(200)
            if (!isAdbWifiEnabled(c)) return false
        }
        return true
    }

    @Suppress("DEPRECATION") // the active network may be a VPN
    private fun wifiNetwork(cm: ConnectivityManager): Network? = cm.allNetworks.firstOrNull {
        val caps = cm.getNetworkCapabilities(it) ?: return@firstOrNull false
        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
    }

    /**
     * Reading the SSID requires the location permission. This is not unique, but the consequence
     * of a collision is only a question of the system.
     */
    private fun networkId(link: LinkProperties) = listOf(
        link.routes.firstOrNull { it.isDefaultRoute && it.gateway is Inet4Address }
            ?.gateway?.hostAddress,
        link.dhcpServerAddress?.hostAddress,
        link.domains,
    ).joinToString("|") { it.orEmpty() }

    /** The network handles are not valid across reboots. */
    fun onBoot(c: Context) = prefs(c).edit().remove("refused").apply()

    private fun parseWifi(out: String): Wifi? {
        val ssid = CONNECTED.find(out)?.groupValues?.get(1) ?: return null
        val bssid = BSSID.find(out)?.groupValues?.get(1) ?: return null
        return Wifi(ssid, bssid)
    }

    /** Return the output of the command, or null if root access is not granted. */
    fun su(command: String): String? {
        val marker = "root=ok"
        val process = try {
            ProcessBuilder(suCommand("echo $marker; $command")).redirectErrorStream(true).start()
        } catch (_: java.io.IOException) {
            return null
        }
        process.outputStream.close()
        // The process could hang, waiting for a grant
        val watchdog = Thread {
            try {
                if (!process.waitFor(15, TimeUnit.SECONDS)) process.destroyForcibly()
            } catch (_: InterruptedException) {
            }
        }
        watchdog.start()
        val out = process.inputStream.bufferedReader().use { it.readText() }
        watchdog.interrupt()
        if (!out.startsWith(marker)) return null
        return out.removePrefix(marker).trimStart()
    }

    /* Events, received without any running service */

    private fun networkIntent(c: Context) = PendingIntent.getBroadcast(
        c, 0, Intent(c, EventReceiver::class.java).setAction(EventReceiver.ACTION_NETWORK),
        // The system fills the network in the intent
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
    )

    /** Must be called again after a reboot. */
    fun watch(c: Context) {
        watchSetting(c)
        // A safety net for the cases which generate no event, like moving from a network which is
        // not allowed to an allowed one
        val job = JobInfo.Builder(JOB_PERIODIC, ComponentName(c, SettingJob::class.java))
            .setPeriodic(JobInfo.getMinPeriodMillis())
            .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
            .build()
        c.getSystemService(JobScheduler::class.java).schedule(job)
    }

    /**
     * To be called while Wi-Fi is disconnected: the event is sent only once, and immediately if
     * Wi-Fi is already connected.
     */
    private fun watchNextConnection(c: Context) {
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build()
        c.getSystemService(ConnectivityManager::class.java)
            .registerNetworkCallback(request, networkIntent(c))
    }

    fun onJobDone(c: Context, id: Int) {
        // A content trigger is consumed once the job is started
        if (id == JOB_SETTING && isOn(c)) watchSetting(c)
    }

    /** The system disables wireless debugging when the access point changes (even when roaming). */
    private fun watchSetting(c: Context) {
        val uri = Settings.Global.getUriFor(ADB_WIFI)
        val job = JobInfo.Builder(JOB_SETTING, ComponentName(c, SettingJob::class.java))
            .addTriggerContentUri(JobInfo.TriggerContentUri(uri, 0))
            .setTriggerContentUpdateDelay(500)
            .setTriggerContentMaxDelay(3000)
            .build()
        c.getSystemService(JobScheduler::class.java).schedule(job)
    }

    private fun unwatch(c: Context) {
        c.getSystemService(ConnectivityManager::class.java)
            .unregisterNetworkCallback(networkIntent(c))
        c.getSystemService(JobScheduler::class.java).run {
            cancel(JOB_SETTING)
            cancel(JOB_PERIODIC)
        }
    }

    fun isScreenOn(c: Context) = c.getSystemService(PowerManager::class.java).isInteractive
}

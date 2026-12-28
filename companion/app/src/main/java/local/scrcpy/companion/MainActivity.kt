package local.scrcpy.companion

import android.content.ActivityNotFoundException
import android.content.Intent
import android.database.ContentObserver
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

class MainActivity : ComponentActivity() {
    private var on by mutableStateOf(false)
    private var state by mutableStateOf(State(Status.CHECKING))
    private var networks by mutableStateOf(emptyList<String>())
    private var hotspot by mutableStateOf(true)
    private var root by mutableStateOf(true)

    private val handler = Handler(Looper.getMainLooper())
    private val refresh = Runnable { perform { Mirror.ensure(this) } }
    private val observer = object : ContentObserver(handler) {
        override fun onChange(selfChange: Boolean) = refreshSoon()
    }
    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = refreshSoon()
        override fun onLost(network: Network) = refreshSoon()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        load()
        setContent {
            CompanionTheme {
                MainScreen(
                    on = on, state = state, networks = networks, hotspot = hotspot, root = root,
                    onToggle = { turnOn ->
                        on = turnOn
                        if (turnOn) state = State(Status.CHECKING)
                        perform { if (turnOn) Mirror.turnOn(this) else Mirror.turnOff(this) }
                    },
                    onAllow = { perform { Mirror.allowCurrent(this) } },
                    onHotspot = { enable ->
                        hotspot = enable
                        Hotspot.setOn(this, enable)
                        perform { Mirror.ensure(this) }
                    },
                    onRemove = { ssid -> perform { Mirror.removeNetwork(this, ssid) } },
                    onRetry = {
                        state = State(Status.CHECKING)
                        // If no access was granted, then the feature could not be enabled
                        perform { Mirror.turnOn(this) }
                    },
                    onDeveloperOptions = ::openDeveloperOptions,
                )
            }
        }
    }

    override fun onStart() {
        super.onStart()
        contentResolver.registerContentObserver(
            Settings.Global.getUriFor("adb_wifi_enabled"), false, observer)
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build()
        getSystemService(ConnectivityManager::class.java)
            .registerNetworkCallback(request, callback, handler)
        refreshSoon()
    }

    override fun onStop() {
        super.onStop()
        handler.removeCallbacks(refresh)
        contentResolver.unregisterContentObserver(observer)
        getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(callback)
    }

    private fun refreshSoon() {
        // Several events are typically received in a row
        handler.removeCallbacks(refresh)
        handler.postDelayed(refresh, 300)
    }

    private fun load() {
        on = Mirror.isOn(this)
        networks = Mirror.networks(this)
        hotspot = Hotspot.isOn(this)
        root = Mirror.isRoot(this)
        if (!on) state = State(Status.OFF)
    }

    private fun perform(block: () -> State) = Mirror.run(block) { result ->
        runOnUiThread {
            on = Mirror.isOn(this)
            networks = Mirror.networks(this)
            root = Mirror.isRoot(this)
            // Keep explaining why it could not be enabled
            if (result.status != Status.OFF || on || !state.status.isExplanation) state = result
        }
    }

    private fun openDeveloperOptions() {
        try {
            startActivity(Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS))
        } catch (_: ActivityNotFoundException) {
            startActivity(Intent(Settings.ACTION_SETTINGS))
        }
    }
}

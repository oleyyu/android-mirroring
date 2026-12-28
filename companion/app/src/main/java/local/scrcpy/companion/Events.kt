package local.scrcpy.companion

import android.app.job.JobParameters
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

/** Boot, Wi-Fi connection, and screen on (may be sent by a root module). */
class EventReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!Mirror.isOn(context)) return
        val replaced = intent.action == Intent.ACTION_MY_PACKAGE_REPLACED
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) Mirror.onBoot(context)
        if (intent.action == Intent.ACTION_BOOT_COMPLETED || replaced) Mirror.watch(context)
        val pending = goAsync()
        Mirror.run({
            // The running script is the old version
            if (replaced && Mirror.isRoot(context)) Hotspot.sync(context, restart = true)
            Mirror.ensure(context)
        }) { pending.finish() }
    }

    companion object {
        const val ACTION_NETWORK = "local.scrcpy.companion.NETWORK"
    }
}

/** Triggered when the wireless debugging setting changes, and periodically. */
class SettingJob : JobService() {
    override fun onStartJob(params: JobParameters): Boolean {
        // While the screen is off, it was probably disabled on purpose, to save power
        if (!Mirror.isOn(this) || Mirror.isAdbWifiEnabled(this) || !Mirror.isScreenOn(this)) {
            Mirror.onJobDone(this, params.jobId)
            return false
        }
        Mirror.run({ Mirror.ensure(this) }) {
            jobFinished(params, false)
            Mirror.onJobDone(this, params.jobId)
        }
        return true
    }

    override fun onStopJob(params: JobParameters) = false
}

class MirrorTile : TileService() {
    override fun onStartListening() = render(Mirror.isOn(this) && Mirror.isAdbWifiEnabled(this))

    override fun onClick() {
        val turnOn = qsTile.state != Tile.STATE_ACTIVE
        render(turnOn, busy = turnOn)
        Mirror.run({ if (turnOn) Mirror.turnOn(this) else Mirror.turnOff(this) }) { state ->
            mainExecutor.execute { render(state.status == Status.READY, state = state) }
        }
    }

    private fun render(active: Boolean, busy: Boolean = false, state: State? = null) {
        val tile = qsTile ?: return
        tile.state = if (active) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        tile.subtitle = getString(when {
            busy -> R.string.tile_starting
            state?.status == Status.NOT_SET_UP -> R.string.tile_not_set_up
            state?.status == Status.SYSTEM -> R.string.tile_system
            state?.status == Status.NOT_ALLOWED -> R.string.status_not_allowed
            state?.status == Status.NO_WIFI -> R.string.status_no_wifi
            active -> R.string.tile_on
            else -> R.string.tile_off
        })
        tile.updateTile()
    }
}

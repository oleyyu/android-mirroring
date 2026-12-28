package local.scrcpy.companion

import android.app.KeyguardManager
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.inputmethodservice.InputMethodService
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Process
import android.os.RemoteException
import android.text.InputType
import android.util.Log
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit

/**
 * The input method used while mirroring: it shows nothing, the text is composed by the input method
 * of the Mac, and received from the scrcpy server by [MacKeyboardProvider].
 *
 * It must never stay selected without a session, since the phone would have no keyboard: it then
 * selects the previous input method by itself (the server is gone, or the phone has rebooted).
 */
class MacKeyboard : InputMethodService() {
    override fun onCreate() {
        super.onCreate()
        MacSession.service = this
    }

    override fun onDestroy() {
        if (MacSession.service === this) MacSession.service = null
        super.onDestroy()
    }

    override fun onStartInput(attribute: EditorInfo, restarting: Boolean) {
        super.onStartInput(attribute, restarting)
        // The password of the lock screen may be entered on the phone itself
        if (!MacSession.isAlive || (isLocked(this) && attribute.inputType != InputType.TYPE_NULL)) leave()
    }

    override fun onEvaluateInputViewShown() = false
    override fun onEvaluateFullscreenMode() = false
    override fun onShowInputRequested(flags: Int, configChange: Boolean) = false

    fun leave() {
        val previous = MacSession.prefs(this).getString(MacSession.PREVIOUS, null)
        val hash = MacSession.prefs(this).getInt(MacSession.SUBTYPE, -1)
        val manager = getSystemService(InputMethodManager::class.java)
        // It may have been uninstalled or disabled in the meantime
        val info = manager.enabledInputMethodList.run {
            find { it.id == previous } ?: find { it.packageName != packageName }
        }
        try {
            if (info == null) {
                switchToPreviousInputMethod()
                return
            }
            // Keep its language
            val subtype = manager.getEnabledInputMethodSubtypeList(info, true)
                .find { it.hashCode() == hash }
            if (subtype != null) switchInputMethod(info.id, subtype) else switchInputMethod(info.id)
        } catch (e: RuntimeException) {
            Log.w(Mirror.TAG, "Could not select the previous input method", e)
            switchToPreviousInputMethod()
        }
    }

    fun write(text: String, composing: Boolean): Int {
        val connection = currentInputConnection
        if (!currentInputStarted || connection == null) return MacSession.NO_FIELD
        // Not a text field (a game, a terminal…): it expects key events, if they exist
        if (currentInputEditorInfo?.inputType == InputType.TYPE_NULL && text.all { it.code < 128 }) {
            return MacSession.NO_FIELD
        }
        val ok = if (composing) connection.setComposingText(text, 1) else connection.commitText(text, 1)
        return if (ok) MacSession.OK else MacSession.NO_FIELD
    }

    companion object {
        fun isLocked(c: Context) = c.getSystemService(KeyguardManager::class.java).isKeyguardLocked
    }
}

/** The mirroring session, alive as long as the scrcpy server process. */
object MacSession {
    // Same values in MacIme.java (server)
    const val OK = 0
    const val NO_FIELD = 1
    const val INACTIVE = 2

    const val PREVIOUS = "previous"
    const val SUBTYPE = "subtype"

    val handler = Handler(Looper.getMainLooper())

    // Only used from the main thread
    var service: MacKeyboard? = null

    @Volatile private var token: IBinder? = null
    val isAlive get() = token?.isBinderAlive == true

    fun prefs(c: Context) = c.getSharedPreferences("mac_keyboard", Context.MODE_PRIVATE)!!

    fun start(c: Context, newToken: IBinder, previous: String?, subtype: Int) {
        // commit(): it must be known even if the phone is restarted
        if (previous != null) {
            prefs(c).edit().putString(PREVIOUS, previous).putInt(SUBTYPE, subtype).commit()
        }
        token = newToken
        try {
            newToken.linkToDeath({
                handler.post {
                    if (token === newToken) {
                        token = null
                        service?.leave()
                    }
                }
            }, 0)
        } catch (_: RemoteException) {
            token = null
        }
    }
}

/** Called by the scrcpy server (as shell). The calls are synchronous, to keep the order with the keys. */
class MacKeyboardProvider : ContentProvider() {
    override fun onCreate() = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        val uid = Binder.getCallingUid()
        if (uid != Process.SHELL_UID && uid != Process.ROOT_UID) throw SecurityException("Not allowed")
        val result = when (method) {
            "start" -> {
                MacSession.start(context!!, extras!!.getBinder("token")!!,
                    extras.getString("previous"), extras.getInt("subtype", -1))
                MacSession.OK
            }
            "commit" -> write(arg!!, false)
            "compose" -> write(arg!!, true)
            else -> throw IllegalArgumentException(method)
        }
        return Bundle().apply { putInt("result", result) }
    }

    private fun write(text: String, composing: Boolean): Int {
        val task = FutureTask {
            val service = MacSession.service
            when {
                service != null -> service.write(text, composing)
                MacKeyboard.isLocked(context!!) -> MacSession.NO_FIELD
                else -> MacSession.INACTIVE
            }
        }
        MacSession.handler.post(task)
        return task.get(2, TimeUnit.SECONDS)
    }

    override fun query(uri: Uri, projection: Array<String>?, selection: String?,
                       selectionArgs: Array<String>?, sortOrder: String?) = null
    override fun getType(uri: Uri) = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<String>?) = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?,
                        selectionArgs: Array<String>?) = 0
}

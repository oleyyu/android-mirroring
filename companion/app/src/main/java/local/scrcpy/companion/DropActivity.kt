package local.scrcpy.companion

import android.app.Activity
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.util.Log
import android.view.DragEvent
import android.view.View
import android.webkit.MimeTypeMap
import java.io.File

/**
 * Drag and drop from the phone to the Mac.
 *
 * While the user drags something on the mirrored screen (a photo in the gallery, a file…), and
 * the mouse leaves the window, the Mac starts this transparent activity, then releases the touch
 * over it. The dropped items are copied to [DIR] (readable by adb), then [MANIFEST] lists them,
 * one per line: "name<TAB>mime type<TAB>size". The Mac pulls them, and drags them on its side.
 *
 * Unlike the windows of the other processes (like the scrcpy server), an activity can read the
 * content of the drag, whatever the app it comes from (if it allows global drags).
 */
class DropActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    private var dropped = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val dir = getExternalFilesDir(DIR)!!
        dir.listFiles()?.forEach { it.deleteRecursively() }

        val view = View(this)
        view.setOnDragListener { _, event -> onDrag(event, dir) }
        setContentView(view)
        // The drag may have ended elsewhere
        handler.postDelayed({ if (!dropped) finishWith(dir, null) }, TIMEOUT_MS)
    }

    private fun onDrag(event: DragEvent, dir: File): Boolean {
        if (event.action == DragEvent.ACTION_DROP && !dropped) {
            dropped = true
            val clip = event.clipData
            // Must be called on the main thread, during the drop
            val permissions = requestDragAndDropPermissions(event)
            Thread {
                val lines = mutableListOf<String>()
                val used = mutableSetOf<String>()
                for (i in 0 until (clip?.itemCount ?: 0)) {
                    val item = clip!!.getItemAt(i)
                    try {
                        val uri = item.uri
                        if (uri != null) {
                            lines += copy(uri, dir, used)
                        } else if (item.text != null) {
                            val name = unique(getString(R.string.drop_text_name), used)
                            File(dir, name).writeText(item.text.toString())
                            lines += "$name\ttext/plain\t${File(dir, name).length()}"
                        }
                    } catch (e: Exception) {
                        Log.w(Mirror.TAG, "Could not copy a dropped item", e)
                    }
                }
                permissions?.release()
                handler.post { finishWith(dir, lines) }
            }.start()
        }
        // Accept everything
        return true
    }

    private fun copy(uri: Uri, dir: File, used: MutableSet<String>): String {
        val mime = contentResolver.getType(uri) ?: "application/octet-stream"
        var name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null }
            ?: uri.lastPathSegment?.substringAfterLast('/')
            ?: "file"
        name = name.replace('/', '_').replace('\t', ' ').replace('\n', ' ')
        if ('.' !in name) {
            MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)?.let { name += ".$it" }
        }
        name = unique(name, used)
        val file = File(dir, name)
        contentResolver.openInputStream(uri)!!.use { input ->
            file.outputStream().use { input.copyTo(it, 1 shl 16) }
        }
        return "$name\t$mime\t${file.length()}"
    }

    private fun unique(name: String, used: MutableSet<String>): String {
        var candidate = name
        var n = 2
        while (!used.add(candidate)) {
            val dot = name.lastIndexOf('.')
            candidate = if (dot > 0) "${name.substring(0, dot)} $n${name.substring(dot)}" else "$name $n"
            n++
        }
        return candidate
    }

    /** [lines] is null if nothing was dropped. */
    private fun finishWith(dir: File, lines: List<String>?) {
        handler.removeCallbacksAndMessages(null)
        val tmp = File(dir, "$MANIFEST.tmp")
        tmp.writeText(if (lines == null) "" else lines.joinToString("\n", postfix = "\n"))
        tmp.renameTo(File(dir, if (lines == null) CANCELED else MANIFEST))
        finish()
        overridePendingTransition(0, 0)
    }

    companion object {
        const val DIR = "drop"
        const val MANIFEST = ".done"
        const val CANCELED = ".canceled"
        private const val TIMEOUT_MS = 4000L
    }
}

package local.scrcpy.companion

import android.app.Activity
import android.content.ClipData
import android.content.ClipDescription
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Point
import android.graphics.RectF
import android.media.ThumbnailUtils
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Size
import android.view.DragEvent
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import java.io.File

/**
 * Drag and drop from the Mac to the phone.
 *
 * When files are dropped on the mirrored screen, the Mac pushes them to [DIR], starts this
 * transparent activity, and replays the drop on the phone: it touches the screen where the files
 * were dropped (over this activity, which starts a global drag of the files), then releases the
 * touch. The window of this activity stops receiving touches as soon as the drag starts, so the
 * files are dropped on the app below.
 *
 * Then [RESULT] tells whether the app accepted the files ("1") or not ("0"): if not, the Mac
 * moves them to the Downloads.
 */
class SendActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    private var started = false
    private var done = false
    private lateinit var dir: File

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        dir = getExternalFilesDir(DIR)!!
        File(dir, RESULT).delete()
        val files = dir.listFiles { f -> f.isFile && !f.name.startsWith(".") }
            ?.sortedBy { it.name }.orEmpty()

        val view = View(this)
        view.setOnTouchListener { v, event ->
            if (event.actionMasked == MotionEvent.ACTION_DOWN && !started) {
                started = true
                startDrag(v, files)
            }
            true
        }
        view.setOnDragListener { _, event ->
            if (event.action == DragEvent.ACTION_DRAG_ENDED && started) {
                finishWith(event.result)
            }
            // Never a target: the window is not touchable while dragging anyway
            event.action == DragEvent.ACTION_DRAG_STARTED || event.action == DragEvent.ACTION_DRAG_ENDED
        }
        setContentView(view)
        handler.postDelayed({ finishWith(false) }, TIMEOUT_MS)
    }

    private fun startDrag(view: View, files: List<File>) {
        if (files.isEmpty()) {
            finishWith(false)
            return
        }
        val uris = files.map { SendProvider.uri(it.name) }
        val types = files.map { SendProvider.mimeType(it.name) }.distinct().toTypedArray()
        val clip = ClipData(ClipDescription(files.first().name, types), ClipData.Item(uris.first()))
        uris.drop(1).forEach { clip.addItem(ClipData.Item(it)) }

        val ok = view.startDragAndDrop(
            clip, Shadow(view, shadow(files)), null,
            View.DRAG_FLAG_GLOBAL or View.DRAG_FLAG_GLOBAL_URI_READ,
        )
        if (!ok) {
            Log.w(Mirror.TAG, "Could not start the drag")
            finishWith(false)
            return
        }
        // Let the drop reach the app below
        window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE)
    }

    private fun finishWith(accepted: Boolean) {
        if (done) return
        done = true
        handler.removeCallbacksAndMessages(null)
        val tmp = File(dir, "$RESULT.tmp")
        tmp.writeText(if (accepted) "1" else "0")
        tmp.renameTo(File(dir, RESULT))
        finish()
        overridePendingTransition(0, 0)
    }

    /** A thumbnail of the first image, or a document icon, with the number of files. */
    private fun shadow(files: List<File>): Bitmap {
        val d = resources.displayMetrics.density
        val size = (96 * d).toInt()
        val first = files.first()
        val thumbnail = if (SendProvider.mimeType(first.name).let { it.startsWith("image/") || it.startsWith("video/") }) {
            try {
                if (SendProvider.mimeType(first.name).startsWith("video/")) {
                    ThumbnailUtils.createVideoThumbnail(first, Size(size, size), null)
                } else {
                    ThumbnailUtils.createImageThumbnail(first, Size(size, size), null)
                }
            } catch (e: Exception) {
                null
            }
        } else null

        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        val inset = 8 * d
        val rect = RectF(inset, inset, size - inset, size - inset)
        val radius = 12 * d
        if (thumbnail != null) {
            val scale = maxOf(rect.width() / thumbnail.width, rect.height() / thumbnail.height)
            val w = thumbnail.width * scale
            val h = thumbnail.height * scale
            canvas.save()
            canvas.clipPath(android.graphics.Path().apply { addRoundRect(rect, radius, radius, android.graphics.Path.Direction.CW) })
            canvas.drawBitmap(thumbnail, null,
                RectF(rect.centerX() - w / 2, rect.centerY() - h / 2, rect.centerX() + w / 2, rect.centerY() + h / 2), paint)
            canvas.restore()
        } else {
            paint.color = Color.WHITE
            canvas.drawRoundRect(rect, radius, radius, paint)
            paint.color = Color.rgb(0x1a, 0x73, 0xe8)
            paint.textSize = 18 * d
            paint.isFakeBoldText = true
            paint.textAlign = Paint.Align.CENTER
            val ext = first.extension.uppercase().take(5).ifEmpty { "FILE" }
            canvas.drawText(ext, rect.centerX(), rect.centerY() + 6 * d, paint)
        }
        if (files.size > 1) {
            val r = 13 * d
            paint.color = Color.rgb(0xff, 0x3b, 0x30)
            canvas.drawCircle(size - r, r, r, paint)
            paint.color = Color.WHITE
            paint.textSize = 14 * d
            paint.isFakeBoldText = true
            paint.textAlign = Paint.Align.CENTER
            canvas.drawText(files.size.toString(), size - r, r + 5 * d, paint)
        }
        return bitmap
    }

    private class Shadow(view: View, private val bitmap: Bitmap) : View.DragShadowBuilder(view) {
        override fun onProvideShadowMetrics(size: Point, touch: Point) {
            size.set(bitmap.width, bitmap.height)
            touch.set(bitmap.width / 2, bitmap.height / 2)
        }

        override fun onDrawShadow(canvas: Canvas) {
            canvas.drawBitmap(bitmap, 0f, 0f, null)
        }
    }

    companion object {
        const val DIR = "send"
        const val RESULT = ".result"
        private const val TIMEOUT_MS = 8000L
    }
}

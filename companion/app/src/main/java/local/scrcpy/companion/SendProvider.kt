package local.scrcpy.companion

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileNotFoundException

/**
 * Read-only access to the files sent by the Mac (see [SendActivity]), for the app they are dropped
 * on: not exported, the drag grants the access to its URIs.
 */
class SendProvider : ContentProvider() {
    override fun onCreate() = true

    private fun file(uri: Uri): File {
        val name = uri.lastPathSegment ?: throw FileNotFoundException(uri.toString())
        val dir = context!!.getExternalFilesDir(SendActivity.DIR)!!
        val file = File(dir, name)
        if (file.parentFile != dir || name.startsWith(".") || !file.isFile) {
            throw FileNotFoundException(uri.toString())
        }
        return file
    }

    override fun getType(uri: Uri) = mimeType(uri.lastPathSegment ?: "")

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException("Read only")
        return ParcelFileDescriptor.open(file(uri), ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun query(uri: Uri, projection: Array<String>?, selection: String?,
                       selectionArgs: Array<String>?, sortOrder: String?): Cursor {
        val file = file(uri)
        val columns = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val known = columns.filter { it == OpenableColumns.DISPLAY_NAME || it == OpenableColumns.SIZE }
        val cursor = MatrixCursor(known.toTypedArray(), 1)
        cursor.addRow(known.map { if (it == OpenableColumns.SIZE) file.length() else file.name })
        return cursor
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<String>?) = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?,
                        selectionArgs: Array<String>?) = 0

    companion object {
        private const val AUTHORITY = "local.scrcpy.companion.send"

        fun uri(name: String): Uri = Uri.Builder().scheme("content").authority(AUTHORITY)
            .appendPath(name).build()

        fun mimeType(name: String): String {
            val ext = name.substringAfterLast('.', "").lowercase()
            return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
        }
    }
}

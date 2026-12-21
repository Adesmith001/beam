package org.localsend.localsend_app

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.ContentUris
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.ext.SdkExtensions
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Size
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.FileNotFoundException
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

private const val REQUEST_BEAM_FOLDER = 4104
private const val REQUEST_BEAM_VISUAL_MEDIA = 4105
private const val REQUEST_BEAM_MEDIA_ACCESS = 4106
private val fileQueries = Executors.newSingleThreadExecutor()

/**
 * Normalizes a SAF tree or tree-document URI to a document URI usable with
 * `createDocument` and child queries without assuming path-shaped document IDs.
 */
internal fun toSafDocumentUri(uri: Uri): Uri {
    val segments = uri.pathSegments
    if (uri.scheme != ContentResolver.SCHEME_CONTENT) return uri
    return when {
        segments.size >= 4 && segments[0] == "tree" && segments[2] == "document" ->
            DocumentsContract.buildDocumentUriUsingTree(uri, segments[3])
        segments.size == 2 && segments[0] == "tree" ->
            DocumentsContract.buildDocumentUriUsingTree(uri, segments[1])
        else -> uri
    }
}

internal fun safDocumentIdOf(uri: Uri): String {
    val segments = uri.pathSegments
    return when {
        segments.size >= 4 && segments[0] == "tree" && segments[2] == "document" -> segments[3]
        segments.size == 2 && segments[0] == "document" -> segments[1]
        segments.size >= 2 && segments[0] == "tree" -> segments[1]
        else -> throw IllegalArgumentException("Not a document URI")
    }
}

internal fun safChildDocumentsUri(uri: Uri): Uri {
    val segments = uri.pathSegments
    return if (segments.size >= 2 && segments[0] == "tree") {
        DocumentsContract.buildChildDocumentsUriUsingTree(uri, segments.getOrNull(3) ?: segments[1])
    } else {
        val authority = uri.authority ?: throw IllegalArgumentException("Missing authority")
        DocumentsContract.buildChildDocumentsUri(authority, safDocumentIdOf(uri))
    }
}

/**
 * Walks [relativeDirectory] from [parentUri] (tree or document URI), creating
 * missing folders, and returns the target directory's document URI. Works on
 * providers whose document IDs are not path-derived (e.g. cloud providers).
 */
internal fun resolveSafSubdirectory(contentResolver: ContentResolver, parentUri: Uri, relativeDirectory: String): Uri {
    var current = toSafDocumentUri(parentUri)
    val parts = relativeDirectory.split('/').filter { it.isNotEmpty() }
    for (part in parts) {
        require(part != "." && part != ".." && !part.contains('\\') && !part.contains('\u0000')) {
            "Invalid directory name"
        }
        var match: String? = null
        var caseInsensitiveMatch: String? = null
        val columns = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        )
        contentResolver.query(safChildDocumentsUri(current), columns, null, null, null)?.use { cursor ->
            while (cursor.moveToNext()) {
                if (cursor.getString(2) != DocumentsContract.Document.MIME_TYPE_DIR) continue
                val name = cursor.getString(1) ?: continue
                if (name == part) match = cursor.getString(0)
                else if (name.equals(part, ignoreCase = true)) caseInsensitiveMatch = cursor.getString(0)
            }
        }
        val docId = match ?: caseInsensitiveMatch
        current = if (docId != null) {
            val segments = current.pathSegments
            if (segments.size >= 2 && segments[0] == "tree") {
                DocumentsContract.buildDocumentUriUsingTree(current, docId)
            } else {
                Uri.Builder()
                    .scheme(ContentResolver.SCHEME_CONTENT)
                    .authority(current.authority)
                    .appendPath("document")
                    .appendPath(docId)
                    .build()
            }
        } else {
            DocumentsContract.createDocument(
                contentResolver,
                current,
                DocumentsContract.Document.MIME_TYPE_DIR,
                part,
            ) ?: throw FileNotFoundException("Could not create folder '$part'")
        }
    }
    return current
}

internal class BeamAndroidFiles(private val activity: Activity) {
    private val resolver get() = activity.contentResolver
    private var pendingPicker: MethodChannel.Result? = null
    private var pendingMediaAccess: Pair<MediaKind, MethodChannel.Result>? = null

    fun handle(call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "pickBeamFolder" -> launchPicker(result) {
                activity.startActivityForResult(
                    Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                            Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
                    ),
                    REQUEST_BEAM_FOLDER,
                )
            }
            "pickBeamVisualMedia" -> launchPicker(result, ::launchVisualPicker)
            "listBeamDocuments" -> query(result) { listDocuments(call.argument("directoryId")) }
            "listBeamMedia" -> query(result) { listMedia(MediaKind.fromCall(call)) }
            "loadBeamMediaThumbnail" -> query(result) {
                val kind = MediaKind.fromCall(call)
                val uri = contentUri(requireNotNull(call.argument("uri")))
                val parts = uri.pathSegments
                val collection = if (kind == MediaKind.PHOTOS) "images" else "video"
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || kind == MediaKind.AUDIO ||
                    accessFor(kind) == "denied" || uri.authority != "media" ||
                    parts.size != 4 || parts[1] != collection || parts[2] != "media" ||
                    parts[3].toLongOrNull() == null
                ) null else {
                    val image = resolver.loadThumbnail(uri, Size(256, 256), null)
                    try {
                        val output = ByteArrayOutputStream()
                        if (image.compress(Bitmap.CompressFormat.JPEG, 80, output)) output.toByteArray() else null
                    } finally {
                        image.recycle()
                    }
                }
            }
            "getBeamMediaAccess" -> reply(result) { result.success(accessFor(MediaKind.fromCall(call))) }
            "requestBeamMediaAccess" -> reply(result) { requestMediaAccess(MediaKind.fromCall(call), result) }
            "beamContentSize" -> query(result) { contentSize(contentUri(requireNotNull(call.argument("uri")))) }
            "beamStagingRoot" -> reply(result) { result.success(stagingRoot().path) }
            "openBeamMediaSettings" -> reply(result) {
                activity.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", activity.packageName, null)))
                result.success(null)
            }
            else -> return false
        }
        return true
    }

    private fun launchPicker(result: MethodChannel.Result, launch: () -> Unit) {
        if (pendingPicker != null) {
            result.error("PICKER_BUSY", "A file picker is already open", null)
            return
        }
        reply(result) {
            launch()
            pendingPicker = result
        }
    }

    @Suppress("DEPRECATION")
    private fun launchVisualPicker() {
        val supportsPhotoPicker = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && SdkExtensions.getExtensionVersion(Build.VERSION_CODES.R) >= 2)
        if (supportsPhotoPicker) {
            try {
                activity.startActivityForResult(
                    Intent(MediaStore.ACTION_PICK_IMAGES)
                        .putExtra(MediaStore.EXTRA_PICK_IMAGES_MAX, MediaStore.getPickImagesMaxLimit()),
                    REQUEST_BEAM_VISUAL_MEDIA,
                )
                return
            } catch (_: ActivityNotFoundException) {
                // Some devices with SDK extensions still lack a Photo Picker activity.
            }
        }
        activity.startActivityForResult(
            Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
            },
            REQUEST_BEAM_VISUAL_MEDIA,
        )
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_BEAM_FOLDER && requestCode != REQUEST_BEAM_VISUAL_MEDIA) return false
        val result = pendingPicker ?: return true
        pendingPicker = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(null)
            return true
        }

        query(result) {
            if (requestCode == REQUEST_BEAM_FOLDER) {
                val tree = requireNotNull(data.data)
                require(DocumentsContract.isTreeUri(tree))
                try {
                    resolver.takePersistableUriPermission(
                        tree,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                    )
                } catch (_: Exception) {
                    // Some providers only grant read access.
                    runCatching {
                        resolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                }
                tree.toString()
            } else {
                val clip = data.clipData
                val uris = if (clip == null) listOfNotNull(data.data) else List(clip.itemCount) { clip.getItemAt(it).uri }
                uris.filterNotNull().distinct().map { uri ->
                    try {
                        val persisted = try {
                            resolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            true
                        } catch (_: Exception) {
                            false
                        }
                        val metadata = readPickedMedia(uri)
                        if (persisted) metadata else metadata + ("stagedPath" to stageTemporaryContent(uri).path)
                    } catch (_: Exception) {
                        mapOf("error" to "unavailable")
                    }
                }
            }
        }
        return true
    }

    private fun listDocuments(directoryId: String?): List<Map<String, Any?>> {
        if (directoryId == null) {
            return resolver.persistedUriPermissions.filter { it.isReadPermission && DocumentsContract.isTreeUri(it.uri) }.map { grant ->
                val tree = grant.uri
                val root = FastDocumentFile.fromTreeUri(activity, tree)
                val metadata = FastDocumentFile.fromDocumentUri(activity, root.uri)
                val fallback = DocumentsContract.getTreeDocumentId(tree).substringAfterLast('/').substringAfterLast(':')
                entry(
                    uri = tree,
                    name = metadata?.name?.ifBlank { null } ?: fallback.ifBlank { tree.authority.orEmpty() },
                    isDirectory = true,
                    modified = metadata?.lastModified,
                    isAvailable = metadata?.isDirectory == true,
                )
            }
        }

        val uri = contentUri(directoryId)
        require(DocumentsContract.isTreeUri(uri) || uri.pathSegments.contains("document"))
        val directory = FastDocumentFile.fromTreeUri(activity, uri)
        val metadata = FastDocumentFile.fromDocumentUri(activity, directory.uri, throwOnError = true)
        if (metadata?.isDirectory != true) throw FileNotFoundException("The folder is unavailable")
        return directory.listFiles(throwOnError = true).map { document ->
            entry(
                uri = document.uri,
                name = document.name,
                isDirectory = document.isDirectory,
                size = document.knownSize,
                modified = document.lastModified,
                isAvailable = document.isDirectory || (document.isFile && !document.isVirtual),
            )
        }
    }

    private enum class MediaKind(val permission: String) {
        PHOTOS(Manifest.permission.READ_MEDIA_IMAGES),
        VIDEOS(Manifest.permission.READ_MEDIA_VIDEO),
        AUDIO(Manifest.permission.READ_MEDIA_AUDIO);

        fun collection(volume: String): Uri = when (this) {
            PHOTOS -> MediaStore.Images.Media.getContentUri(volume)
            VIDEOS -> MediaStore.Video.Media.getContentUri(volume)
            AUDIO -> MediaStore.Audio.Media.getContentUri(volume)
        }

        val readPermission: String
            get() = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) permission else Manifest.permission.READ_EXTERNAL_STORAGE

        val supportsPartialAccess: Boolean
            get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE && this != AUDIO

        companion object {
            fun fromCall(call: MethodCall): MediaKind = when (call.argument<String>("kind")) {
                "photos" -> PHOTOS
                "videos" -> VIDEOS
                "audio" -> AUDIO
                else -> throw IllegalArgumentException("Unknown media collection")
            }
        }
    }

    private fun accessFor(kind: MediaKind): String = when {
        activity.checkSelfPermission(kind.readPermission) == PackageManager.PERMISSION_GRANTED -> "full"
        kind.supportsPartialAccess &&
            activity.checkSelfPermission(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED -> "partial"
        else -> "denied"
    }

    private fun requestMediaAccess(kind: MediaKind, result: MethodChannel.Result) {
        if (accessFor(kind) == "full") {
            result.success("full")
            return
        }
        if (pendingMediaAccess != null) {
            result.error("PERMISSION_BUSY", "A media permission request is already open", null)
            return
        }
        val permissions = if (kind.supportsPartialAccess) {
            arrayOf(kind.readPermission, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
        } else {
            arrayOf(kind.readPermission)
        }
        activity.requestPermissions(permissions, REQUEST_BEAM_MEDIA_ACCESS)
        pendingMediaAccess = kind to result
    }

    fun onRequestPermissionsResult(requestCode: Int) {
        if (requestCode != REQUEST_BEAM_MEDIA_ACCESS) return
        val (kind, result) = pendingMediaAccess ?: return
        pendingMediaAccess = null
        result.success(accessFor(kind))
    }

    private fun listMedia(kind: MediaKind): List<Map<String, Any?>> {
        if (accessFor(kind) == "denied") throw SecurityException("Media access was denied")

        val hasVolumeColumn = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
        val projection = mutableListOf(
            MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_MODIFIED,
        )
        if (hasVolumeColumn) projection.add(MediaStore.MediaColumns.VOLUME_NAME)
        val collection = kind.collection("external")
        val entries = mutableListOf<Map<String, Any?>>()
        val cursor = resolver.query(collection, projection.toTypedArray(), null, null, "${MediaStore.MediaColumns.DATE_MODIFIED} DESC")
            ?: throw FileNotFoundException("The media collection is unavailable")

        cursor.use {
            while (it.moveToNext()) {
                val volume = if (hasVolumeColumn) it.getString(4) else null
                val uri = ContentUris.withAppendedId(volume?.let(kind::collection) ?: collection, it.getLong(0))
                val size = if (it.isNull(2)) null else it.getLong(2).takeIf { size -> size >= 0 }
                val modified = it.getLong(3).takeIf { seconds -> seconds > 0 }?.times(1000)
                entries.add(entry(uri, it.getString(1).orEmpty(), size = size, modified = modified))
            }
        }
        return entries
    }

    private fun readPickedMedia(uri: Uri): Map<String, Any?> {
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
            if (it.moveToFirst()) {
                val size = if (it.isNull(1)) null else it.getLong(1).takeIf { size -> size >= 0 }
                val name = it.getString(0) ?: throw FileNotFoundException("No display name for selected media")
                return entry(uri, name, size = size)
            }
        }
        throw FileNotFoundException("Selected media is unavailable")
    }

    fun stageTemporaryContent(uri: Uri): File {
        val root = stagingRoot()
        if (!root.isDirectory && !root.mkdirs() && !root.isDirectory) throw FileNotFoundException("Cannot create staging directory")
        val destination = File(root, "beam-${UUID.randomUUID()}")
        try {
            val input = resolver.openInputStream(uri) ?: throw FileNotFoundException("Selected media is unavailable")
            input.use { source -> destination.outputStream().buffered().use { output -> source.copyTo(output) } }
            return destination
        } catch (error: Exception) {
            destination.delete()
            throw error
        }
    }

    private fun stagingRoot(): File = File(requireNotNull(activity.noBackupFilesDir), "beam-android-staging")

    private fun contentUri(id: String): Uri = Uri.parse(id).also { require(it.scheme == ContentResolver.SCHEME_CONTENT) }

    private fun contentSize(uri: Uri): Long? {
        val descriptor = resolver.openFileDescriptor(uri, "r") ?: throw FileNotFoundException("The file is unavailable")
        return descriptor.use { it.statSize.takeIf { size -> size >= 0 } }
    }

    private fun query(result: MethodChannel.Result, operation: () -> Any?) {
        fileQueries.execute { reply(result) { result.success(operation()) } }
    }

    private fun reply(result: MethodChannel.Result, operation: () -> Unit) {
        try {
            operation()
        } catch (error: SecurityException) {
            result.error("PERMISSION_DENIED", error.message, null)
        } catch (error: Exception) {
            result.error("UNAVAILABLE", error.message, null)
        }
    }

    private fun entry(
        uri: Uri,
        name: String,
        isDirectory: Boolean = false,
        size: Long? = null,
        modified: Long? = null,
        isAvailable: Boolean = true,
    ): Map<String, Any?> = mapOf(
        "id" to uri.toString(),
        "name" to name,
        "isDirectory" to isDirectory,
        "size" to size,
        "modified" to modified,
        "isAvailable" to isAvailable,
    )
}

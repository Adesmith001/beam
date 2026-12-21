package org.localsend.localsend_app

import android.annotation.SuppressLint
import android.app.Activity
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.Cursor
import android.media.MediaScannerConnection
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.Settings
import android.system.Os
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors


private const val CHANNEL = "org.localsend.localsend_app/localsend"
private const val REQUEST_CODE_PICK_DIRECTORY = 1
private const val REQUEST_CODE_PICK_DIRECTORY_PATH = 2
private const val REQUEST_CODE_PICK_FILE = 3
private const val REQUEST_CODE_LOCAL_NETWORK = 4

// Not available as a constant in compileSdk 36.
private const val PERMISSION_ACCESS_LOCAL_NETWORK = "android.permission.ACCESS_LOCAL_NETWORK"
private const val API_LEVEL_ANDROID_17 = 37
private val pickerQueries = Executors.newSingleThreadExecutor()
private val safWriters = Executors.newFixedThreadPool(2)

class MainActivity : FlutterActivity() {
    private var pendingResult: MethodChannel.Result? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private val beamFiles by lazy { BeamAndroidFiles(this) }
    private var methodChannel: MethodChannel? = null
    private val pendingBeamLinks = mutableListOf<String>()

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        // Strip beam:// links from the launch intent before plugins inspect it so share_handler
        // does not also deliver them as chat text. Dart drains them via getPendingBeamLinks.
        handleBeamLinkIntent(intent, notifyDart = false)
        super.onCreate(savedInstanceState)
    }

    override fun onDestroy() {
        methodChannel = null
        super.onDestroy()
    }

    private fun handleBeamLinkIntent(intent: Intent?, notifyDart: Boolean): Boolean {
        val uri = intent?.data ?: return false
        if (intent.action != Intent.ACTION_VIEW || uri.scheme?.lowercase() != "beam") {
            return false
        }
        val url = uri.toString()
        intent.data = null
        pendingBeamLinks.add(url)
        if (notifyDart) {
            methodChannel?.invokeMethod("onBeamLinks", listOf(url))
        }
        return true
    }
    private var nearbyMulticastLock: WifiManager.MulticastLock? = null

    override fun onStart() {
        super.onStart()
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        nearbyMulticastLock = wifi?.createMulticastLock("Beam Nearby")?.apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    override fun onStop() {
        nearbyMulticastLock?.release()
        nearbyMulticastLock = null
        super.onStop()
    }

    /// share_handler drops share intents arriving via onNewIntent while the Dart side
    /// is not subscribed to its media stream yet, which happens when this singleTask
    /// activity is relaunched into an existing task while the app is still starting.
    /// Hold such intents back until Dart reports readiness ("shareIntentReady"), then
    /// replay them through the regular plugin path.
    private val pendingShareIntents = mutableListOf<Intent>()
    private var shareIntentReady = false

    override fun onNewIntent(intent: Intent) {
        if (handleBeamLinkIntent(intent, notifyDart = true)) {
            setIntent(intent)
            return
        }
        if (!shareIntentReady && (intent.action == Intent.ACTION_SEND || intent.action == Intent.ACTION_SEND_MULTIPLE)) {
            pendingShareIntents.add(intent)
            return
        }
        super.onNewIntent(intent)
    }

    private fun onShareIntentReady() {
        shareIntentReady = true
        val pending = pendingShareIntents.toList()
        pendingShareIntents.clear()
        for (intent in pending) {
            super.onNewIntent(intent)
        }
    }

    // Overriding the static methods we need from the Java class, as described
    // in the documentation of `FlutterActivity.NewEngineIntentBuilder`
    companion object {
        fun withNewEngine(): NewEngineIntentBuilder {
            return NewEngineIntentBuilder(MainActivity::class.java)
        }

        fun createDefaultIntent(launchContext: Context): Intent {
            return withNewEngine().build(launchContext)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL
        )
        methodChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "pickDirectory" -> {
                    launchPicker(result) { openDirectoryPicker(onlyPath = false) }
                }

                "pickFiles" -> {
                    launchPicker(result) { openFilePicker() }
                }

                "pickDirectoryPath" -> {
                    launchPicker(result) { openDirectoryPicker(onlyPath = true) }
                }

                "createDirectory" -> {
                    val raw = call.argument<String>("documentUri")
                    val name = call.argument<String>("directoryName")
                    if (raw == null || name == null) {
                        result.error("INVALID_ARGUMENT", "Missing documentUri or directoryName", null)
                    } else {
                        safWriters.execute {
                            try {
                                val folder = resolveSafSubdirectory(contentResolver, Uri.parse(raw), name)
                                runOnUiThread { result.success(folder.toString()) }
                            } catch (e: SecurityException) {
                                runOnUiThread { result.error("PERMISSION_DENIED", e.message ?: "Permission denied", null) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("CREATE_FAILED", e.message ?: "Could not create directory", null) }
                            }
                        }
                    }
                }

                "prepareSafParent" -> {
                    val raw = call.argument<String>("parentUri")
                    val relative = call.argument<String>("relativeDirectory") ?: ""
                    if (raw == null) {
                        result.error("INVALID_ARGUMENT", "Missing parentUri", null)
                    } else {
                        safWriters.execute {
                            try {
                                val folder = resolveSafSubdirectory(contentResolver, Uri.parse(raw), relative)
                                runOnUiThread { result.success(folder.toString()) }
                            } catch (e: SecurityException) {
                                runOnUiThread { result.error("PERMISSION_DENIED", e.message ?: "Permission denied", null) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("PREPARE_FAILED", e.message ?: "Could not prepare destination folder", null) }
                            }
                        }
                    }
                }

                "getFileDescriptor" -> handleGetFileDescriptor(call, result)

                "createFile" -> {
                    val parent = call.argument<String>("parentUri")
                    val name = call.argument<String>("fileName")
                    if (parent == null || name == null) {
                        result.error("INVALID_ARGUMENT", "Missing parentUri or fileName", null)
                    } else {
                        safWriters.execute {
                            try {
                                val created = createFileInSaf(Uri.parse(parent), name)
                                runOnUiThread { result.success(created) }
                            } catch (e: SecurityException) {
                                runOnUiThread { result.error("PERMISSION_DENIED", e.message ?: "Permission denied", null) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("CREATE_FAILED", e.message ?: "Failed to create file", null) }
                            }
                        }
                    }
                }

                "deleteIncompleteReceive" -> {
                    val uri = call.argument<String>("uri")?.let(Uri::parse)
                    val deleted = uri?.let { runCatching { DocumentsContract.deleteDocument(contentResolver, it) }.getOrDefault(false) }
                    result.success(deleted == true)
                }

                "openFileForWriting" -> {
                    val uri = call.argument<String>("uri")
                    if (uri == null) {
                        result.error("INVALID_ARGUMENT", "Missing content URI", null)
                    } else {
                        safWriters.execute {
                            try {
                                val fd = openSafForWriting(Uri.parse(uri))
                                runOnUiThread { result.success(fd) }
                            } catch (e: SecurityException) {
                                runOnUiThread { result.error("PERMISSION_DENIED", e.message ?: "Permission denied", null) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("OPEN_FAILED", e.message ?: "Failed to open content URI", null) }
                            }
                        }
                    }
                }

                "scanFile" -> handleScanFile(call, result)

                "openContentUri" -> {
                    try {
                        openUri(context, requireNotNull(call.argument<String>("uri")))
                        result.success(null)
                    } catch (error: Exception) {
                        result.error("OPEN_CONTENT_FAILED", "Could not open the selected item", null)
                    }
                }

                "openGallery" -> {
                    openGallery()
                    result.success(null)
                }

                "shareIntentReady" -> {
                    onShareIntentReady()
                    result.success(null)
                }

                "isAnimationsEnabled" -> {
                    result.success(isAnimationsEnabled())
                }

                "getDownloadsDirectory" -> {
                    result.success(getDownloadsDirectory())
                }

                "availableReceiveBytes" -> {
                    val path = call.argument<String>("path")
                    val bytes = path?.let { runCatching { StatFs(it).availableBytes }.getOrNull() }
                    result.success(bytes)
                }

                "receiveStorageInfo" -> {
                    val path = call.argument<String>("path")
                    val info = path?.let {
                        runCatching {
                            // Emulated external storage is backed by the internal data volume,
                            // even though its FUSE mount has a different device number.
                            val emulated = runCatching { Environment.isExternalStorageEmulated(File(it)) }.getOrDefault(false)
                            val volumePath = if (emulated) Environment.getDataDirectory().path else it
                            mapOf("available" to StatFs(it).availableBytes, "volume" to Os.stat(volumePath).st_dev.toString())
                        }.getOrNull()
                    }
                    result.success(info)
                }

                "requestLocalNetworkPermission" -> {
                    if (hasLocalNetworkPermission()) {
                        result.success(true)
                    } else {
                        pendingPermissionResult = result
                        requestPermissions(arrayOf(PERMISSION_ACCESS_LOCAL_NETWORK), REQUEST_CODE_LOCAL_NETWORK)
                    }
                }

                "getPendingBeamLinks" -> {
                    result.success(pendingBeamLinks.toList())
                    pendingBeamLinks.clear()
                }

                else -> if (!beamFiles.handle(call, result)) result.notImplemented()
            }
        }
    }

    /// Android 17+ gates local network access behind a runtime permission; older versions grant it implicitly.
    private fun hasLocalNetworkPermission(): Boolean {
        if (Build.VERSION.SDK_INT < API_LEVEL_ANDROID_17) {
            return true
        }
        return checkSelfPermission(PERMISSION_ACCESS_LOCAL_NETWORK) == PackageManager.PERMISSION_GRANTED
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        beamFiles.onRequestPermissionsResult(requestCode)
        if (requestCode == REQUEST_CODE_LOCAL_NETWORK) {
            pendingPermissionResult?.success(grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED)
            pendingPermissionResult = null
        }
    }

    /// Absolute path of the shared "Download" directory (usually /storage/emulated/0/Download).
    @Suppress("DEPRECATION")
    private fun getDownloadsDirectory(): String {
        return Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS).absolutePath
    }

    private fun isAnimationsEnabled() : Boolean {
        return Settings.Global.getFloat(this.getContentResolver(),
            Settings.Global.ANIMATOR_DURATION_SCALE, 1.0f) != 0.0f;
    }

    private fun handleScanFile(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path.isNullOrBlank() || !File(path).isAbsolute) {
            result.error("INVALID_ARGUMENT", "Expected an absolute filesystem path", null)
            return
        }

        try {
            MediaScannerConnection.scanFile(applicationContext, arrayOf(path), null) { _, uri ->
                result.success(uri != null)
            }
        } catch (e: Exception) {
            result.error("SCAN_FAILED", e.message ?: "Failed to scan file", null)
        }
    }

    private fun handleGetFileDescriptor(call: MethodCall, result: MethodChannel.Result) {
        val uriString = call.argument<String>("uri")
        if (uriString == null) {
            result.error("INVALID_ARGUMENT", "Missing content URI", null)
            return
        }

        val uri = Uri.parse(uriString)
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            result.error("INVALID_ARGUMENT", "Expected a content:// URI", null)
            return
        }

        try {
            val parcelFileDescriptor = contentResolver.openFileDescriptor(uri, "r")
            if (parcelFileDescriptor == null) {
                result.error("OPEN_FAILED", "The content provider did not return a file descriptor", null)
                return
            }

            // Ownership of the detached descriptor is transferred to the caller. It must be
            // closed by Rust (or whichever native consumer receives it) after use.
            parcelFileDescriptor.use {
                result.success(it.detachFd())
            }
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", e.message ?: "Permission denied for content URI", null)
        } catch (e: Exception) {
            result.error("OPEN_FAILED", e.message ?: "Failed to open content URI", null)
        }
    }

    /// Creates a new file inside a SAF directory and opens it for writing.
    ///
    /// Returns the URI of the created document (Android may rename the file on
    /// collisions) and an owned writable file descriptor. The descriptor must be
    /// closed by the native consumer it is passed to.
    private fun createFileInSaf(parentUri: Uri, fileName: String): Map<String, Any> {
        if (fileName.isBlank() || fileName.contains('/') || fileName.contains('\\') || fileName == "." || fileName == "..") {
            throw IllegalArgumentException("Invalid file name")
        }
        val parentDocumentUri = toSafDocumentUri(parentUri)

        // Derive MIME from the extension so providers do not append an unexpected suffix.
        val extension = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
        val mimeType = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
            ?: "application/octet-stream"

        val documentUri = DocumentsContract.createDocument(contentResolver, parentDocumentUri, mimeType, fileName)
            ?: throw IllegalStateException("Could not create $fileName")

        val parcelFileDescriptor = try {
            contentResolver.openFileDescriptor(documentUri, "wt")
        } catch (error: Exception) {
            runCatching { DocumentsContract.deleteDocument(contentResolver, documentUri) }
            throw error
        } ?: run {
            runCatching { DocumentsContract.deleteDocument(contentResolver, documentUri) }
            throw IllegalStateException("The content provider did not return a file descriptor")
        }

        parcelFileDescriptor.use {
            return mapOf("uri" to documentUri.toString(), "fd" to it.detachFd())
        }
    }

        /// discarding its current content.
    ///
    /// Used to write a file again after a failed attempt, so that it keeps its
    /// name instead of being created a second time under a numbered one.
    ///
    /// Returns an owned writable file descriptor. It stays open after this call
    /// and must be closed by the native consumer it is passed to.
    private fun openSafForWriting(uri: Uri): Int {
        require(uri.scheme == ContentResolver.SCHEME_CONTENT) { "Expected a content:// URI" }
        // "wt" is write + truncate. A document provider may ignore the truncation,
        // so the writer additionally shortens the file itself.
        val parcelFileDescriptor = contentResolver.openFileDescriptor(uri, "wt")
            ?: throw IllegalStateException("The content provider did not return a file descriptor")
        parcelFileDescriptor.use {
            return it.detachFd()
        }
    }

    private fun openDirectoryPicker(onlyPath: Boolean) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        intent.addFlags(
            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
        )
        startActivityForResult(
            intent,
            if (onlyPath) REQUEST_CODE_PICK_DIRECTORY_PATH else REQUEST_CODE_PICK_DIRECTORY
        )
    }

    private fun openFilePicker() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            putExtra("multi-pick", true)
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        startActivityForResult(intent, REQUEST_CODE_PICK_FILE)
    }

    private fun launchPicker(result: MethodChannel.Result, launch: () -> Unit) {
        if (pendingResult != null) {
            result.error("PICKER_BUSY", "A file picker is already open", null)
            return
        }
        pendingResult = result
        try {
            launch()
        } catch (e: Exception) {
            pendingResult = null
            result.error("PICKER_FAILED", "Failed to open the file picker", null)
        }
    }

    private fun runPickerQuery(code: String, message: String, query: () -> Any) {
        val result = pendingResult ?: return
        pickerQueries.execute {
            val outcome = runCatching(query)
            runOnUiThread {
                if (pendingResult === result) {
                    pendingResult = null
                    outcome.fold(
                        onSuccess = { result.success(it) },
                        onFailure = { result.error(code, message, null) },
                    )
                }
            }
        }
    }

    @SuppressLint("WrongConstant")
    @Override
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (beamFiles.onActivityResult(requestCode, resultCode, data)) return
        if (requestCode != REQUEST_CODE_PICK_DIRECTORY && requestCode != REQUEST_CODE_PICK_DIRECTORY_PATH && requestCode != REQUEST_CODE_PICK_FILE) return
        if (resultCode == Activity.RESULT_CANCELED) {
            pendingResult?.error("CANCELED", "Canceled", null)
            pendingResult = null
            return
        }

        if (resultCode != Activity.RESULT_OK || data == null) {
            pendingResult?.error("Error $resultCode", "Failed to access directory or file", null)
            pendingResult = null
            return
        }

        when (requestCode) {
            REQUEST_CODE_PICK_DIRECTORY -> {
                val uri: Uri? = data.data
                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                if (uri != null) {
                    runPickerQuery("DIRECTORY_READ_FAILED", "Failed to read the selected directory") {
                        contentResolver.takePersistableUriPermission(uri, takeFlags)
                        val rootUri = FastDocumentFile.fromTreeUri(this, uri).uri
                        val root = FastDocumentFile.fromDocumentUri(this, rootUri, throwOnError = true)
                            ?: throw IllegalStateException("Selected folder is unavailable")
                        if (!root.isDirectory || root.name.isBlank() || root.name.contains('/') || root.name.contains('\\')) {
                            throw IllegalStateException("Selected folder has an invalid name")
                        }
                        val files = mutableListOf<FileInfo>()
                        val hasEmptyFolders = listFiles(uri, root.name, files, mutableSetOf(), 0)
                        PickDirectoryResult(uri.toString(), files, hasEmptyFolders).toMap()
                    }
                } else {
                    pendingResult?.error("Error", "Failed to access directory", null)
                    pendingResult = null
                }
            }

            REQUEST_CODE_PICK_DIRECTORY_PATH -> {
                val uri: Uri? = data.data
                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                if (uri != null) {
                    runPickerQuery("DIRECTORY_READ_FAILED", "Failed to access the selected directory") {
                        runCatching {
                            contentResolver.takePersistableUriPermission(
                                uri,
                                if (takeFlags != 0) takeFlags else Intent.FLAG_GRANT_READ_URI_PERMISSION,
                            )
                        }
                        uri.toString()
                    }
                } else {
                    pendingResult?.error("Error", "Failed to access directory", null)
                    pendingResult = null
                }
            }

            REQUEST_CODE_PICK_FILE -> {
                val uriList: List<Uri> = when {
                    data.clipData != null -> {
                        val clipData = data.clipData
                        val uris = mutableListOf<Uri>()
                        for (i in 0 until clipData!!.itemCount) {
                            uris.add(clipData.getItemAt(i).uri)
                        }
                        uris
                    }

                    data.data != null -> listOf(data.data!!)
                    else -> {
                        pendingResult?.error("Error", "Failed to access file", null)
                        pendingResult = null
                        return
                    }
                }

                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)

                runPickerQuery("FILE_READ_FAILED", "Failed to read the selected files") {
                    val resultList = mutableListOf<FileInfo>()
                    for (uri in uriList) {
                        val file = try {
                            val persisted = try {
                                contentResolver.takePersistableUriPermission(uri, takeFlags)
                                true
                            } catch (_: Exception) {
                                false
                            }
                            val documentFile = FastDocumentFile.fromDocumentUri(this, uri, throwOnError = true)
                                ?: throw IllegalStateException("Selected file is unavailable")
                            val stagedFile = if (persisted) null else beamFiles.stageTemporaryContent(uri)
                            FileInfo(
                                name = documentFile.name,
                                size = stagedFile?.length() ?: documentFile.knownSize ?: -1L,
                                uri = stagedFile?.path ?: uri.toString(),
                                lastModified = documentFile.lastModified?.toRfc3339(),
                            )
                        } catch (e: Exception) {
                            FileInfo(name = "", size = -1L, uri = uri.toString(), lastModified = null, isAvailable = false)
                        }
                        resultList.add(file)
                    }
                    resultList.map { it.toMap() }
                }
            }
        }
    }

    private fun listFiles(uri: Uri, relativePath: String, files: MutableList<FileInfo>, visited: MutableSet<Uri>, depth: Int): Boolean {
        if (depth > 64) throw IllegalStateException("Directory nesting exceeds the supported depth")
        if (!visited.add(uri)) throw IllegalStateException("Directory contains a repeated folder")
        val pickedDir: FastDocumentFile = FastDocumentFile.fromTreeUri(this, uri)
        val children = pickedDir.listFiles(throwOnError = true)
        var hasEmptyFolders = children.isEmpty()

        for (file in children) {
            if (file.name.isBlank() || file.name.contains('/') || file.name.contains('\\')) {
                throw IllegalStateException("Directory contains an invalid name")
            }
            val childPath = "$relativePath/${file.name}"
            if (file.isDirectory) {
                if (listFiles(file.uri, childPath, files, visited, depth + 1)) hasEmptyFolders = true
            } else if (file.isFile) {
                files.add(
                    FileInfo(
                        name = file.name,
                        size = file.knownSize ?: -1L,
                        uri = file.uri.toString(),
                        lastModified = file.lastModified?.toRfc3339(),
                        relativePath = childPath,
                    ),
                )
            } else {
                throw IllegalStateException("Directory contains an item with an unknown type")
            }
        }
        return hasEmptyFolders
    }

    @SuppressLint("WrongConstant")

    private fun openGallery() {
        val intent = Intent()
        intent.action = Intent.ACTION_VIEW
        intent.type = "image/*"
        startActivity(intent)
    }
}

data class PickDirectoryResult(
    val directoryUri: String,
    val files: List<FileInfo>,
    val hasEmptyFolders: Boolean,
) {
    fun toMap(): Map<String, Any> {
        return mapOf(
            "directoryUri" to directoryUri,
            "files" to files.map { it.toMap() },
            "hasEmptyFolders" to hasEmptyFolders,
        )
    }
}

data class FileInfo(
    val name: String,
    val size: Long,
    val uri: String,
    val lastModified: String?,
    val relativePath: String? = null,
    val isAvailable: Boolean = true,
) {
    fun toMap(): Map<String, Any?> {
        return mapOf(
            "name" to name,
            "size" to size,
            "uri" to uri,
            "lastModified" to lastModified,
            "relativePath" to relativePath,
            "isAvailable" to isAvailable,
        )
    }
}

/// Formats milliseconds since epoch as an RFC 3339 string in UTC.
private fun Long.toRfc3339(): String {
    val format = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
    format.timeZone = TimeZone.getTimeZone("UTC")
    return format.format(Date(this))
}

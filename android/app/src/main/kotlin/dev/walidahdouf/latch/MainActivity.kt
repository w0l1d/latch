package dev.walidahdouf.latch

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.util.Log
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.Executors

// local_auth's biometric prompt requires a FragmentActivity host — with a
// plain FlutterActivity every authenticate() call throws no_fragment_activity.
class MainActivity : FlutterFragmentActivity() {

    private companion object {
        // The only authorities MediaStore.getMediaUri() is documented to accept.
        val MEDIA_URI_AUTHORITIES = setOf(
            ExternalStorageDocIds.AUTHORITY,
            "com.android.providers.media.documents",
        )
        const val ENGINE_ID = "latch-main"
        const val COPY_BUFFER_BYTES = 1 shl 20
    }

    // ACTION_OPEN_DOCUMENT_TREE round-trips through an activity result, so the
    // pending MethodChannel result is parked here until the picker returns.
    private var pendingTreeResult: MethodChannel.Result? = null
    private lateinit var openTreeLauncher: ActivityResultLauncher<Intent>
    private lateinit var notificationPermissionLauncher: ActivityResultLauncher<String>

    override fun onCreate(savedInstanceState: Bundle?) {
        // Cached-engine path: the fragment uses FlutterEngineCache and asks
        // shouldDestroyEngineWithHost() before tearing the engine down.
        val cache = FlutterEngineCache.getInstance()
        if (cache.get(ENGINE_ID) == null) {
            val engine = FlutterEngine(applicationContext)
            cache.put(ENGINE_ID, engine)
            // The cached-engine fragment path skips doInitialFlutterViewRun,
            // so start Dart once here when the engine is first created.
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault()
            )
        }
        super.onCreate(savedInstanceState)
        // Must be registered before the activity is started, hence onCreate.
        notificationPermissionLauncher = registerForActivityResult(
            ActivityResultContracts.RequestPermission()
        ) { /* The job still runs if notifications are declined. */ }
        // Must be registered before the activity is STARTED, hence onCreate.
        openTreeLauncher = registerForActivityResult(
            ActivityResultContracts.StartActivityForResult()
        ) { res ->
            val r = pendingTreeResult
            pendingTreeResult = null
            val treeUri = if (res.resultCode == RESULT_OK) res.data?.data else null
            if (treeUri != null) {
                // Persist the grant so it survives process death / restarts.
                //
                // Some devices don't implement this properly and throw (or
                // silently fail to persist). That must not take the batch down
                // with it — an exception here would escape the activity-result
                // callback and leave the parked MethodChannel result unanswered
                // forever. The grant is still live for this process, so outputs
                // land in the right folder now; the next batch just asks again,
                // since existingTreeGrant reads the platform's persisted table
                // and reports a grant that didn't stick as absent.
                runCatching {
                    contentResolver.takePersistableUriPermission(
                        treeUri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                    )
                }
                r?.success(treeUri.toString())
            } else {
                r?.success(null) // user cancelled or no data
            }
        }
    }

    // A cached engine lets Dart (and a running batch) outlive this activity.
    // LatchBackgroundService keeps the process visible; onDestroy releases the
    // engine as soon as no job needs it.
    override fun getCachedEngineId(): String = ENGINE_ID

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onResume() {
        super.onResume()
        LatchBackgroundService.uiVisible = true
        siblingCache.clear()
    }

    override fun onPause() {
        LatchBackgroundService.uiVisible = false
        super.onPause()
    }

    override fun onDestroy() {
        LatchBackgroundService.uiVisible = false
        val keepForConfigChange = isChangingConfigurations
        super.onDestroy()
        if (!keepForConfigChange && !LatchBackgroundService.isRunning) {
            val cache = FlutterEngineCache.getInstance()
            val engine = cache.get(ENGINE_ID)
            cache.remove(ENGINE_ID)
            engine?.destroy()
        }
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT < 33) return
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) return
        if (isFinishing || isDestroyed) return
        runCatching { notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // SAF bridge: the file picker hands Dart a private cache COPY of each
        // selection; the user's real document is only reachable through its
        // content:// URI. These methods let in-place operations (rewrap,
        // share, shred, delete-originals) act on the actual file.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "latch/saf")
            .setMethodCallHandler { call, result ->
                // File IO off the main thread — write-back can copy large files.
                Thread {
                    try {
                        when (call.method) {
                            // Copy the (modified) cache file over the real document.
                            "writeBack" -> {
                                val uri = Uri.parse(call.argument<String>("uri")!!)
                                val path = call.argument<String>("path")!!
                                val out = contentResolver.openOutputStream(uri, "wt")
                                    ?: throw IllegalStateException("cannot open $uri for writing")
                                out.use { stream ->
                                    File(path).inputStream().use {
                                        it.copyTo(stream, COPY_BUFFER_BYTES)
                                    }
                                    if (stream is FileOutputStream) stream.fd.sync()
                                }
                                runOnUiThread { result.success(null) }
                            }
                            // Overwrite the real document's first bytes (crypto-erase
                            // of the header) without truncating, then delete it.
                            "overwriteAndDelete" -> {
                                val uri = Uri.parse(call.argument<String>("uri")!!)
                                val bytes = call.argument<ByteArray>("bytes")!!
                                val pfd = contentResolver.openFileDescriptor(uri, "rw")
                                    ?: throw IllegalStateException("cannot open $uri read-write")
                                pfd.use {
                                    FileOutputStream(it.fileDescriptor).use { out ->
                                        out.write(bytes)
                                        out.fd.sync()
                                    }
                                }
                                deleteDocumentOrThrow(uri)
                                runOnUiThread { result.success(null) }
                            }
                            // Delete the real document (encrypt's delete-originals).
                            "delete" -> {
                                val uri = Uri.parse(call.argument<String>("uri")!!)
                                deleteDocumentOrThrow(uri)
                                runOnUiThread { result.success(null) }
                            }
                            // Best-effort content URI → filesystem path, so outputs
                            // can default to the folder the original lives in.
                            // Null when the provider doesn't expose a real path.
                            "resolvePath" -> {
                                val uri = Uri.parse(call.argument<String>("uri")!!)
                                val path = resolveToFilePath(uri)
                                runOnUiThread { result.success(path) }
                            }
                            // Ask the user to grant a folder (persistable tree URI)
                            // so the app can CREATE new output files there — the
                            // single-file picker only grants the picked document.
                            // Completes asynchronously via the activity-result
                            // callback; do NOT complete `result` here.
                            "openTree" -> {
                                val initial = call.argument<String>("initialPath")
                                val initialDoc = call.argument<String>("initialDocUri")
                                runOnUiThread { launchOpenTree(initial, initialDoc, result) }
                            }
                            // Filesystem path a granted tree points at, so a grant
                            // can be matched to a source folder. Null for providers
                            // that don't front real files.
                            "treeUriToPath" -> {
                                val uri = Uri.parse(call.argument<String>("uri")!!)
                                runOnUiThread { result.success(treeUriToPath(uri)) }
                            }
                            // A folder grant the user has ALREADY given that covers
                            // a folder — so the app asks only for folders it has no
                            // access to yet. Null when nothing covers it.
                            "existingTreeGrant" -> {
                                val folder = call.argument<String>("folder")!!
                                runOnUiThread { result.success(existingTreeGrant(folder)) }
                            }
                            // Bytes available to this app on the volume holding a real
                            // path, for the pre-flight space check. Null when the path
                            // can't be statted (unresolvable SAF tree, missing folder):
                            // null means "proceed", never "refuse" or another volume's
                            // number. Walks up to the nearest existing ancestor so a
                            // destination that doesn't exist yet still answers.
                            "freeBytes" -> {
                                val path = call.argument<String>("path")!!
                                val free = freeBytes(path)
                                runOnUiThread { result.success(free) }
                            }
                            // Whether Android still holds a writable grant on this
                            // exact tree. Lets the app reuse a destination the user
                            // chose earlier for sources whose folder can't be
                            // resolved, without ever TRUSTING a remembered URI: the
                            // platform's own table is still the authority.
                            "isTreeGrantLive" -> {
                                val uri = call.argument<String>("uri")!!
                                runOnUiThread { result.success(isTreeGrantLive(uri)) }
                            }
                            // Every folder grant the app holds, for the Settings
                            // list that shows them and lets one be revoked. Queried
                            // on this worker thread (display-name lookups hit
                            // providers) and only delivered on the UI thread.
                            "listTreeGrants" -> {
                                val grants = listTreeGrants()
                                runOnUiThread { result.success(grants) }
                            }
                            // Give a folder grant back. The one place the app
                            // shrinks the persisted table it otherwise only grows.
                            "releaseTreeGrant" -> {
                                val uri = call.argument<String>("uri")!!
                                val released = releaseTreeGrant(uri)
                                runOnUiThread { result.success(released) }
                            }
                            // Create a new document in a granted tree and copy the
                            // staged file into it. Returns the new document URI and
                            // a human display path.
                            "createInTree" -> {
                                val treeUri = Uri.parse(call.argument<String>("treeUri")!!)
                                val displayName = call.argument<String>("displayName")!!
                                val mimeType = call.argument<String>("mimeType")
                                    ?: "application/octet-stream"
                                val srcPath = call.argument<String>("srcPath")!!
                                val subPath = call.argument<String>("subPath") ?: ""
                                val created =
                                    createInTree(treeUri, displayName, mimeType, srcPath, subPath)
                                runOnUiThread { result.success(created) }
                            }
                            // Every entry under a granted tree, through the
                            // document provider rather than the filesystem —
                            // scoped storage (API 30+) hides non-media files from
                            // plain file APIs, so a folder walked that way reads
                            // as empty even though the user picked it.
                            "listTree" -> {
                                val treeUri = Uri.parse(call.argument<String>("treeUri")!!)
                                val recursive = call.argument<Boolean>("recursive") ?: false
                                val prefixLength = call.argument<Int>("prefixLength") ?: 0
                                val listing = listTree(treeUri, recursive, prefixLength)
                                runOnUiThread { result.success(listing) }
                            }
                            // Copy one document of a granted tree into app-private
                            // storage, where the crypto worker's plain file I/O can
                            // read it.
                            "copyToCache" -> {
                                val uri = Uri.parse(call.argument<String>("uri")!!)
                                val destPath = call.argument<String>("destPath")!!
                                copyToCache(uri, destPath)
                                runOnUiThread { result.success(null) }
                            }
                            // Open the system file browser at a folder so the
                            // user can see the files they just locked/unlocked.
                            "openFolder" -> {
                                val treeUri = call.argument<String>("treeUri")
                                val path = call.argument<String>("path")
                                runOnUiThread { result.success(openFolder(treeUri, path)) }
                            }
                            else -> runOnUiThread { result.notImplemented() }
                        }
                    } catch (e: Exception) {
                        runOnUiThread { result.error("saf_error", e.message, null) }
                    }
                }.start()
            }
        // Background-job bridge: keeps LatchBackgroundService's notification
        // in step with a batch running in the cached engine.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "latch/background")
            .setMethodCallHandler { call, result ->
                try {
                    val ctx = applicationContext
                    when (call.method) {
                        "start", "update" -> {
                            if (call.method == "start") requestNotificationPermissionIfNeeded()
                            val intent = LatchBackgroundService.intent(
                                ctx,
                                if (call.method == "start") {
                                    LatchBackgroundService.ACTION_START
                                } else {
                                    LatchBackgroundService.ACTION_UPDATE
                                },
                            )
                                .putExtra("title", call.argument<String>("title") ?: "Latch")
                                .putExtra("text", call.argument<String>("text") ?: "")
                                .putExtra("progress", call.argument<Int>("progress") ?: -1)
                            if (call.method == "start" && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                ctx.startForegroundService(intent)
                            } else {
                                ctx.startService(intent)
                            }
                            result.success(null)
                        }
                        "stop" -> {
                            val intent = LatchBackgroundService.intent(
                                ctx,
                                LatchBackgroundService.ACTION_STOP,
                            )
                                .putExtra("finishedTitle", call.argument<String>("finishedTitle"))
                                .putExtra("finishedText", call.argument<String>("finishedText"))
                            runCatching { ctx.startService(intent) }
                                .onFailure { ctx.stopService(intent) }
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("background_error", e.message, null)
                }
            }
    }

    // Only providers that genuinely front filesystem files are mapped;
    // anything else (cloud providers) returns null and the caller falls back
    // to the Downloads default. Paths come from the document's own metadata —
    // the path-shaped externalstorage ids, or the MediaStore row behind
    // Downloads' msf: ids and the picker's media shortcuts — never from a
    // filesystem stat, which scoped storage denies for non-media files on
    // API 30+. Row-id steps query the document's own columns first (backed by
    // the URI grant) and only then the MediaStore table, which scoped storage
    // ownership-filters on API 29+ — the table can miss a file another app
    // owns (e.g. anything downloaded by Chrome). The provider→step decision
    // table lives in DocumentPathResolver (framework-free, JVM-pinned); this
    // executes the returned step.
    private fun resolveToFilePath(uri: Uri): String? {
        if (uri.scheme == "file") return uri.path
        if (!DocumentsContract.isDocumentUri(this, uri)) return null
        val docId = DocumentsContract.getDocumentId(uri)
        val step = DocumentPathResolver.plan(
            authority = uri.authority,
            docId = docId,
            apiLevel = Build.VERSION.SDK_INT,
            primaryRoot = primaryRoot(),
        )
        Log.i(
            "LatchSaf",
            "resolvePath ${uri.authority} / $docId -> ${step.javaClass.simpleName}",
        )
        return when (step) {
            is DocumentPathResolver.Step.Direct -> step.path
            is DocumentPathResolver.Step.QueryDocumentThenById ->
                // The media-documents provider's own document columns (queried
                // directly) don't expose RELATIVE_PATH/DATA — those overlap
                // with DocumentsContract's own columns only in name, not
                // content, so they come back null. MediaStore.getMediaUri()
                // is the documented bridge: it maps this SAME granted
                // document Uri to its underlying MediaStore content Uri,
                // and querying THAT Uri is backed by the per-URI grant, not
                // ownership — unlike a table query by id, which is
                // ownership-filtered on API 29+ and misses files the app
                // doesn't own (e.g. anything downloaded by Chrome).
                queryMediaStoreUriColumns(uri)
                    ?: queryDocumentColumns(uri)
                    ?: queryMediaPath(step.collection, step.id)
            is DocumentPathResolver.Step.QueryDocument -> queryDocumentColumns(uri)
            is DocumentPathResolver.Step.Unknown -> null
        }
    }

    private fun primaryRoot(): String =
        Environment.getExternalStorageDirectory().absolutePath

    private fun collectionUri(collection: DocumentPathResolver.Collection): Uri {
        @Suppress("DEPRECATION") // the string overload is the all-API way here
        return when (collection) {
            DocumentPathResolver.Collection.DOWNLOADS ->
                MediaStore.Downloads.EXTERNAL_CONTENT_URI
            DocumentPathResolver.Collection.IMAGES ->
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            DocumentPathResolver.Collection.VIDEO ->
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            DocumentPathResolver.Collection.AUDIO ->
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
            DocumentPathResolver.Collection.FILES ->
                MediaStore.Files.getContentUri("external")
        }
    }

    // Raw column values of the MediaStore row with this id in [collection], or
    // null when the row is gone or not queryable.
    private fun mediaRow(
        collection: DocumentPathResolver.Collection,
        id: String,
    ): Map<String, String?>? {
        return try {
            contentResolver.query(
                collectionUri(collection),
                arrayOf(
                    MediaStore.MediaColumns.RELATIVE_PATH,
                    MediaStore.MediaColumns.DISPLAY_NAME,
                    MediaStore.MediaColumns.DATA,
                    MediaStore.MediaColumns.VOLUME_NAME,
                ),
                "${MediaStore.MediaColumns._ID}=?",
                arrayOf(id),
                null,
            )?.use { c ->
                if (!c.moveToFirst()) return@use null
                rowColumns(c)
            }
        } catch (e: Exception) {
            null
        }
    }

    // Raw column values of the picked document itself. Backed by the URI grant,
    // so — unlike [mediaRow] — it is not ownership-filtered and works for files
    // the app doesn't own (e.g. anything downloaded by Chrome).
    private fun documentColumns(uri: Uri): Map<String, String?>? {
        return try {
            contentResolver.query(
                uri,
                arrayOf(
                    MediaStore.MediaColumns.RELATIVE_PATH,
                    MediaStore.MediaColumns.DISPLAY_NAME,
                    MediaStore.MediaColumns.DATA,
                    MediaStore.MediaColumns.VOLUME_NAME,
                ),
                null,
                null,
                null,
            )?.use { c ->
                if (!c.moveToFirst()) return@use null
                rowColumns(c)
            }
        } catch (e: Exception) {
            null
        }
    }

    private fun rowColumns(c: android.database.Cursor): Map<String, String?> = mapOf(
        "relative_path" to column(c, MediaStore.MediaColumns.RELATIVE_PATH),
        "display_name" to column(c, MediaStore.MediaColumns.DISPLAY_NAME),
        "data" to column(c, MediaStore.MediaColumns.DATA),
        "volume_name" to column(c, MediaStore.MediaColumns.VOLUME_NAME),
    )

    // A filesystem path from raw column values: RELATIVE_PATH + DISPLAY_NAME
    // (API 29+, where _data is hidden for files the app doesn't own) or _data
    // (older APIs / app-owned rows). Non-primary volumes (SD cards) mount under
    // /storage/<volume>, so VOLUME_NAME is respected when present. Null when no
    // path can be derived — the caller treats the source folder as unknown and
    // asks the user where to save.
    private fun pathFromColumns(cols: Map<String, String?>?): String? {
        if (cols == null) return null
        val rel = cols["relative_path"]
        val name = cols["display_name"]
        if (rel != null && name != null) {
            val root = cols["volume_name"]
                ?.takeIf { it.isNotEmpty() && it != MediaStore.VOLUME_EXTERNAL_PRIMARY }
                ?.let { "/storage/$it" } ?: primaryRoot()
            return DocumentPathResolver.joinPath(root, rel, name)
        }
        return cols["data"]
    }

    // The filesystem path of MediaStore row [id] in [collection]. Null when the
    // row is gone or no path can be derived.
    private fun queryMediaPath(
        collection: DocumentPathResolver.Collection,
        id: String,
    ): String? = pathFromColumns(mediaRow(collection, id))

    // Last resort for providers that front real files but don't encode the path
    // in their document id — unknown/OEM providers, and Downloads' `msf:` ids
    // before Q. Never stats the filesystem — a denied stat proves nothing about
    // the file's existence.
    private fun queryDocumentColumns(uri: Uri): String? =
        pathFromColumns(documentColumns(uri))

    // Maps a granted document Uri to its underlying MediaStore content Uri
    // (API 26+). Querying that Uri is backed by the specific per-Uri grant the
    // picker handed us, not by row ownership, so it works for files the app
    // doesn't own where a direct document-columns query returns nulls.
    //
    // getMediaUri() is documented to accept ExternalStorageProvider and
    // MediaDocumentsProvider Uris ONLY. DownloadsProvider (`msf:` ids) is a
    // different authority and out of contract, so it is not attempted — there
    // is no supported way to recover a path for those, and the caller asks the
    // user where to save instead.
    private fun mediaStoreUri(uri: Uri): Uri? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return null
        if (uri.authority !in MEDIA_URI_AUTHORITIES) return null
        return try {
            MediaStore.getMediaUri(this, uri)
        } catch (e: Exception) {
            null
        }
    }

    private fun queryMediaStoreUriColumns(uri: Uri): String? =
        mediaStoreUri(uri)?.let { pathFromColumns(documentColumns(it)) }

    private fun column(c: android.database.Cursor, name: String): String? {
        val idx = c.getColumnIndex(name)
        return if (idx >= 0) c.getString(idx) else null
    }

    // Launch the folder picker and park [result] for the callback.
    //
    // Seeding, in order: a path we resolved (points the picker straight at that
    // folder), else the picked document's own content:// URI. That second seed
    // is the only one available for the providers whose folder can't be
    // resolved at all (the picker's Downloads/Images/Videos shortcuts), and it
    // works because EXTRA_INITIAL_URI accepts a *document* URI and the system's
    // document navigator resolves its parent for us — DocumentsUI is privileged
    // and holds MANAGE_DOCUMENTS, so it can do the child→parent lookup this app
    // provably cannot. Without it those sources open the picker at the storage
    // root and the user has to find the folder by hand.
    //
    // Both seeds are best-effort by contract ("the initial location is system
    // specific if ... document navigator failed to locate the desired initial
    // location"), and some OEM pickers ignore the extra outright. A seed that
    // is ignored costs nothing — the picker opens where it would have anyway —
    // so nothing here may depend on it having worked.
    private fun launchOpenTree(
        initialPath: String?,
        initialDocUri: String?,
        result: MethodChannel.Result,
    ) {
        if (pendingTreeResult != null) {
            result.error("saf_busy", "a folder picker is already open", null)
            return
        }
        pendingTreeResult = result
        val seed = initialPath?.let { initialTreeUri(it) }
            ?: initialDocUri?.let { runCatching { Uri.parse(it) }.getOrNull() }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
            seed?.let { putExtra(DocumentsContract.EXTRA_INITIAL_URI, it) }
        }
        try {
            openTreeLauncher.launch(intent)
        } catch (e: Exception) {
            pendingTreeResult = null
            result.error("saf_error", e.message, null)
        }
    }

    // Build an externalstorage document URI so the picker opens at [path].
    // Best-effort: null for a path on no volume this provider serves, and the
    // picker then opens unseeded — as it also does on OEM pickers that ignore
    // EXTRA_INITIAL_URI regardless of what we pass.
    private fun initialTreeUri(path: String): Uri? {
        val docId = ExternalStorageDocIds.toDocId(path, primaryRoot()) ?: return null
        return DocumentsContract.buildDocumentUri(ExternalStorageDocIds.AUTHORITY, docId)
    }

    // Open the Documents UI / a file browser at a folder. Prefers a granted
    // tree URI (opens exactly that folder); otherwise builds a primary-storage
    // document URI from a filesystem path. Returns false when no activity can
    // handle it or the folder can't be addressed.
    private fun openFolder(treeUri: String?, path: String?): Boolean {
        val docUri: Uri = when {
            treeUri != null -> {
                val tree = Uri.parse(treeUri)
                DocumentsContract.buildDocumentUriUsingTree(
                    tree,
                    DocumentsContract.getTreeDocumentId(tree),
                )
            }
            path != null -> initialTreeUri(path) ?: return false
            else -> return false
        }
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(docUri, DocumentsContract.Document.MIME_TYPE_DIR)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return try {
            startActivity(intent)
            true
        } catch (e: android.content.ActivityNotFoundException) {
            false
        }
    }

    // Filesystem path a granted tree URI resolves to (same mapping as
    // resolveToFilePath, but on the TREE document id). Null when it doesn't
    // front a real folder. No existence check: scoped storage hides non-media
    // paths from direct stat on API 30+, and a stale grant (folder deleted) is
    // caught anyway at createDocument time — the write fails and the caller
    // falls back to Downloads with a notice.
    private fun treeUriToPath(treeUri: Uri): String? {
        if (treeUri.authority != ExternalStorageDocIds.AUTHORITY) return null
        return ExternalStorageDocIds.toPath(
            DocumentsContract.getTreeDocumentId(treeUri),
            primaryRoot(),
        )
    }

    // A persisted folder grant that already covers [folderPath] — the folder
    // itself, or an ancestor of it (a tree grant can create documents in any
    // descendant). Returns {treeUri, subPath}, where subPath is the path from
    // the granted tree down to the folder ("" when the grant IS the folder), or
    // null when no grant covers it. Lets the app prompt only for folders it has
    // no write access to yet, including grants taken in an earlier session or
    // for a parent folder. The deepest covering grant wins.
    private fun existingTreeGrant(folderPath: String): Map<String, String>? {
        val target = folderPath.trimEnd('/')
        var bestRoot: String? = null
        var best: Map<String, String>? = null
        for (perm in contentResolver.persistedUriPermissions) {
            if (!perm.isWritePermission) continue
            val uri = perm.uri
            if (!DocumentsContract.isTreeUri(uri)) continue
            val root = (
                try {
                    treeUriToPath(uri)
                } catch (e: Exception) {
                    null
                }
                )?.trimEnd('/') ?: continue
            val sub = when {
                root == target -> ""
                target.startsWith("$root/") -> target.substring(root.length + 1)
                else -> continue
            }
            if (bestRoot == null || root.length > bestRoot.length) {
                bestRoot = root
                best = mapOf("treeUri" to uri.toString(), "subPath" to sub)
            }
        }
        return best
    }

    // Whether Android still holds a writable persisted grant on this exact
    // tree URI. The platform table stays the single source of truth, so a
    // remembered URI whose grant the user has since revoked reports false and
    // the app asks again instead of silently failing to write.
    private fun freeBytes(path: String): Long? {
        var dir: java.io.File? = java.io.File(path)
        while (dir != null && !dir.exists()) dir = dir.parentFile
        if (dir == null) return null
        return runCatching { StatFs(dir.path).availableBytes }.getOrNull()
    }

    private fun isTreeGrantLive(treeUri: String): Boolean {
        val target = Uri.parse(treeUri)
        return contentResolver.persistedUriPermissions.any {
            it.isWritePermission && it.uri == target
        }
    }

    // Every writable folder grant the app currently holds, newest first, plus
    // the platform's ceiling on how many it may hold.
    //
    // Only tree grants are listed, and only writable ones: the app takes no
    // other kind, and the question the Settings list answers is "which folders
    // can Latch save into". A grant whose folder can't be named as a path
    // (SD volumes, cloud providers) still gets a label from the tree
    // document's own display name, so it can be recognized and revoked rather
    // than sitting there as an opaque content:// URI.
    private fun listTreeGrants(): Map<String, Any?> {
        val grants = mutableListOf<Map<String, Any?>>()
        for (perm in contentResolver.persistedUriPermissions) {
            if (!perm.isWritePermission) continue
            val uri = perm.uri
            if (!DocumentsContract.isTreeUri(uri)) continue
            val path = runCatching { treeUriToPath(uri) }.getOrNull()
            val docId = runCatching { DocumentsContract.getTreeDocumentId(uri) }.getOrNull()
            grants.add(
                mapOf(
                    "uri" to uri.toString(),
                    "path" to path,
                    "label" to (path ?: treeDisplayName(uri) ?: docId ?: uri.toString()),
                    "grantedAt" to perm.persistedTime,
                ),
            )
        }
        // persistedUriPermissions has no documented order; newest first is what
        // the list wants, and persistedTime is what the platform records.
        grants.sortByDescending { it["grantedAt"] as? Long ?: 0L }
        return mapOf("grants" to grants, "limit" to persistedGrantLimit())
    }

    // MAX_PERSISTED_URI_GRANTS in AOSP's UriGrantsManagerService: 128, raised
    // to 512 in Android 11. It is @hide with no public accessor, so the value
    // is mirrored here — and used only to tell the user how much headroom is
    // left. Nothing gates on it: if a future release changes the number, a
    // slightly wrong "of 512" is the entire consequence.
    private fun persistedGrantLimit(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) 512 else 128

    // The granted folder's own display name, for grants that front no path.
    // Best-effort: a provider that has since gone away just yields null.
    private fun treeDisplayName(treeUri: Uri): String? = runCatching {
        val docUri = DocumentsContract.buildDocumentUriUsingTree(
            treeUri,
            DocumentsContract.getTreeDocumentId(treeUri),
        )
        contentResolver.query(
            docUri,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null, null, null,
        )?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
    }.getOrNull()

    // DocumentsContract.deleteDocument swallows provider failures and returns
    // false; surface that so Dart does not report an original as removed when
    // the document is still there.
    private fun deleteDocumentOrThrow(uri: Uri) {
        if (!DocumentsContract.deleteDocument(contentResolver, uri)) {
            throw IllegalStateException("deleteDocument failed for $uri")
        }
    }

    // Hand a folder grant back to the platform.
    //
    // Reports what persistedUriPermissions says afterwards rather than whether
    // the call threw — same reason existingTreeGrant re-reads that table every
    // batch: the platform's answer is the only one that decides whether the
    // next save prompts. A device that refuses to release still reports the
    // grant, so the UI says so instead of showing a row it failed to remove.
    private fun releaseTreeGrant(treeUri: String): Boolean {
        val uri = Uri.parse(treeUri)
        runCatching {
            contentResolver.releasePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        }
        return contentResolver.persistedUriPermissions.none { it.uri == uri }
    }

    // Create [displayName] in the granted [treeUri] (resolving collisions the
    // same way FileIoDart.resolveNameCollision does), then copy [srcPath] in.
    // [subPath] targets a folder nested inside the grant — empty means the tree
    // root. Returns {uri, displayPath}. Deletes the new doc if the copy fails so
    // a partial file is never left behind.
    private fun createInTree(
        treeUri: Uri,
        displayName: String,
        mimeType: String,
        srcPath: String,
        subPath: String,
    ): Map<String, String> {
        val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
        val parentDocId = ensureFolders(treeUri, treeDocId, SubPathSegments.split(subPath))
        val parent = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocId)
        val names = siblingNames(treeUri, parentDocId)
        val finalName = uniquify(displayName, names)
        val newUri = DocumentsContract.createDocument(contentResolver, parent, mimeType, finalName)
            ?: throw IllegalStateException("createDocument returned null for $finalName")
        names.add(finalName)
        try {
            val out = contentResolver.openOutputStream(newUri, "w")
                ?: throw IllegalStateException("cannot open $newUri for writing")
            out.use { stream ->
                File(srcPath).inputStream().use {
                    it.copyTo(stream, COPY_BUFFER_BYTES)
                }
                if (stream is FileOutputStream) stream.fd.sync()
            }
        } catch (e: Exception) {
            try {
                DocumentsContract.deleteDocument(contentResolver, newUri)
            } catch (_: Exception) {
            }
            throw e
        }
        val treeDir = treeUriToPath(treeUri)
        val dir = when {
            treeDir == null -> null
            subPath.isEmpty() -> treeDir
            else -> "${treeDir.trimEnd('/')}/$subPath"
        }
        return mapOf(
            "uri" to newUri.toString(),
            "displayPath" to (if (dir != null) "$dir/$finalName" else finalName),
        )
    }

    // Walk a granted tree through its document provider. Each entry carries the
    // document's own URI (what delete and copy act on), its path relative to the
    // tree root, size, and — for files that will be classified — the first
    // [prefixLength] bytes, so the container sniff needs no second pass.
    // Without [recursive], subfolders are listed (so they can be counted) but
    // not entered, and files inside them are never opened.
    private fun listTree(
        treeUri: Uri,
        recursive: Boolean,
        prefixLength: Int,
    ): Map<String, Any?> {
        siblingCache.clear()
        val rootId = DocumentsContract.getTreeDocumentId(treeUri)
        val entries = ArrayList<Map<String, Any?>>()
        val prefixTargets = ArrayList<Pair<Int, Uri>>()
        val pending = ArrayDeque<Pair<String, String>>()
        pending.add(rootId to "")
        while (pending.isNotEmpty()) {
            val (parentId, parentRel) = pending.removeFirst()
            val children = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId)
            contentResolver.query(
                children,
                arrayOf(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    DocumentsContract.Document.COLUMN_MIME_TYPE,
                    DocumentsContract.Document.COLUMN_SIZE,
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                ),
                null, null, null,
            )?.use { c ->
                while (c.moveToNext()) {
                    val id = c.getString(0) ?: continue
                    val name = c.getString(1) ?: continue
                    val isDir = c.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR
                    val rel = if (parentRel.isEmpty()) name else "$parentRel/$name"
                    val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, id)
                    val entry = mutableMapOf<String, Any?>(
                        "uri" to docUri.toString(),
                        "rel" to rel,
                        "isDir" to isDir,
                        "size" to (if (c.isNull(3)) 0L else c.getLong(3)),
                        "modified" to (if (c.isNull(4)) 0L else c.getLong(4)),
                    )
                    if (isDir) {
                        pending.add(id to rel)
                    } else if (prefixLength > 0 && (recursive || parentRel.isEmpty())) {
                        prefixTargets.add(entries.size to docUri)
                    }
                    entries.add(entry)
                }
            }
            // Not recursive: the root level is read, and each subfolder is still
            // listed once so its files can be counted as left out.
        }
        // Opening a document through the provider costs a round-trip per file;
        // a handful of readers in parallel keeps a 1000+ file folder from
        // taking minutes while keeping peak open descriptors small.
        if (prefixTargets.isNotEmpty()) {
            val pool = Executors.newFixedThreadPool(minOf(6, prefixTargets.size))
            try {
                val reads = prefixTargets.map { (_, uri) ->
                    pool.submit<ByteArray?> {
                        try {
                            contentResolver.openInputStream(uri)?.use { ins ->
                                val buf = ByteArray(prefixLength)
                                var n = 0
                                while (n < prefixLength) {
                                    val r = ins.read(buf, n, prefixLength - n)
                                    if (r < 0) break
                                    n += r
                                }
                                buf.copyOf(n)
                            }
                        } catch (e: Exception) {
                            null
                        }
                    }
                }
                prefixTargets.forEachIndexed { i, (entryIndex, _) ->
                    @Suppress("UNCHECKED_CAST")
                    val entry = entries[entryIndex] as MutableMap<String, Any?>
                    entry["prefix"] = reads[i].get()
                }
            } finally {
                pool.shutdownNow()
            }
        }
        val rootName = contentResolver.query(
            DocumentsContract.buildDocumentUriUsingTree(treeUri, rootId),
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null, null, null,
        )?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
            ?: rootId.substringAfterLast(':').substringAfterLast('/')
        return mapOf("rootName" to rootName, "entries" to entries)
    }

    private fun copyToCache(uri: Uri, destPath: String) {
        val dest = File(destPath)
        dest.parentFile?.mkdirs()
        val part = File("$destPath.part")
        try {
            val input = contentResolver.openInputStream(uri)
                ?: throw IllegalStateException("cannot open $uri for reading")
            input.use { ins ->
                part.outputStream().use { out -> ins.copyTo(out, COPY_BUFFER_BYTES) }
            }
            if (!part.renameTo(dest)) throw IllegalStateException("cannot place $destPath")
        } finally {
            if (part.exists()) part.delete()
        }
    }

    // Walk [segments] below [startDocId], reusing a folder that already exists
    // and creating the ones that don't. Document ids come from the provider's
    // own answers (the query / createDocument result), never from string
    // concatenation, so this holds for providers whose ids are not path-shaped.
    private fun ensureFolders(treeUri: Uri, startDocId: String, segments: List<String>): String {
        var docId = startDocId
        for (name in segments) {
            val existing = findChildFolder(treeUri, docId, name)
            docId = existing ?: run {
                val parent = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                val made = DocumentsContract.createDocument(
                    contentResolver, parent, DocumentsContract.Document.MIME_TYPE_DIR, name,
                ) ?: throw IllegalStateException("cannot create folder $name")
                DocumentsContract.getDocumentId(made)
            }
        }
        return docId
    }

    private fun findChildFolder(treeUri: Uri, parentDocId: String, name: String): String? {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        contentResolver.query(
            children,
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
            ),
            null, null, null,
        )?.use { c ->
            while (c.moveToNext()) {
                if (c.getString(1) == name &&
                    c.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR
                ) {
                    return c.getString(0)
                }
            }
        }
        return null
    }

    // Existing child display names in a tree folder, for collision detection.
    // Listing a folder on every write is O(n²) for a batch (and the provider
    // query is slow with hundreds of siblings), so keep the set per parent for
    // this activity and add each new name. Cleared whenever the tree is walked
    // again or the activity resumes, so external additions are picked up then.
    private val siblingCache = java.util.concurrent.ConcurrentHashMap<String, MutableSet<String>>()

    private fun siblingNames(treeUri: Uri, treeDocId: String): MutableSet<String> {
        val key = "$treeUri|$treeDocId"
        return siblingCache.getOrPut(key) {
            java.util.Collections.synchronizedSet(childDisplayNames(treeUri, treeDocId).toMutableSet())
        }
    }

    private fun childDisplayNames(treeUri: Uri, treeDocId: String): Set<String> {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, treeDocId)
        val names = mutableSetOf<String>()
        contentResolver.query(
            children,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null, null, null,
        )?.use { c ->
            while (c.moveToNext()) c.getString(0)?.let { names.add(it) }
        }
        return names
    }

    // Same rule as FileIoDart.resolveNameCollision: name, then name_2, name_3,
    // … up to 999, then a timestamp suffix. Extension is the last dot segment.
    private fun uniquify(name: String, taken: Set<String>): String {
        if (!taken.contains(name)) return name
        val dot = name.lastIndexOf('.')
        val base = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        for (n in 2 until 1000) {
            val candidate = "${base}_$n$ext"
            if (!taken.contains(candidate)) return candidate
        }
        return "${base}_${System.currentTimeMillis()}$ext"
    }
}

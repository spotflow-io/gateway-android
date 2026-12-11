package io.spotflow.ble.ota

import io.spotflow.ble.Slog
import io.spotflow.ble.protocol.ArtifactProtocol.Status
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.UUID
import kotlin.concurrent.thread

/**
 * The OTA artifacts the gateway has downloaded for its devices, as files in a directory of their own.
 *
 * A device reads its artifact in small blocks over many minutes, gives up on a request after a while
 * (120 s in the Device SDK), reconnects, and resumes with a new transfer — and the protocol requires the
 * same bytes every time. So an artifact is downloaded once, completely, and served from here:
 * - a download runs in the gateway's [scope], not in the request that started it, so it carries on when the
 *   device times out or disconnects, and a later OPEN finds it done (or joins it);
 * - several devices updating to the same artifact share one download;
 * - a failed download is not remembered: the next OPEN tries again;
 * - nor is an artifact whose file was deleted behind the cache's back (Android clears the cache directory
 *   when storage runs low, and a gateway that replaces this one deletes its directory): the next OPEN
 *   downloads it again, as does the one after a READ that could not read it (see [invalidate]).
 *
 * At most [maxEntries] artifacts are kept; the least recently opened go first. Artifacts are not kept across
 * gateway runs: each cache keeps its files in a directory of its own under the shared [root], which it
 * deletes when it is [cleared][clear], and before its first download it deletes what earlier runs left in
 * [root]. A gateway restarted in place therefore never loses its files to the one it replaces, which may
 * still be cleaning up. No disk I/O happens on the caller's thread.
 */
internal class ArtifactCache(
    /**
     * The directory shared by every run, resolved on first use off the caller's thread
     * (`Context.getCacheDir` does disk I/O).
     */
    rootDirectory: () -> File,
    private val downloader: ArtifactDownloader,
    /** Largest artifact accepted; a larger one is refused with [Status.TOO_LARGE]. */
    val maxArtifactBytes: Long,
    /** Runs the downloads, and the disk I/O: its dispatcher must allow blocking (the gateway's is IO). */
    scope: CoroutineScope,
    private val maxEntries: Int = 4,
) {
    /** A downloaded artifact. */
    class Artifact(val file: File, val size: Long) {
        /**
         * Reads [count] bytes at [offset]; throws [IOException] if the file is gone (evicted, or deleted
         * behind the cache's back).
         */
        fun read(offset: Long, count: Int): ByteArray = RandomAccessFile(file, "r").use { raf ->
            ByteArray(count).also {
                raf.seek(offset)
                raf.readFully(it)
            }
        }
    }

    private class Entry(val download: Deferred<Artifact>, var lastUsed: Long)

    private val root by lazy(rootDirectory)

    /** This cache's own directory under [root]. */
    private val dir by lazy { File(root, "run-${UUID.randomUUID()}") }

    // A failed download fails its Deferred only, never the scope it runs in.
    private val scope = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext[Job]))

    /** The scope's dispatcher, for disk I/O on behalf of a caller, in the caller's job. */
    private val io = scope.coroutineContext.minusKey(Job)
    private val lock = Any()
    private val entries = LinkedHashMap<String, Entry>()
    private var clock = 0L
    private var nextFile = 0L

    /** Deletes what earlier runs left in [root]; every download waits for it, on first use. */
    private val prepared = scope.async(start = CoroutineStart.LAZY) {
        root.listFiles()?.forEach { if (it != dir) it.deleteRecursively() }
    }

    /**
     * Returns the artifact at [url], downloading it unless it is here already or on its way. Throws
     * [ArtifactDownloadException] with the status for the device.
     */
    suspend fun open(url: String, secret: String): Artifact {
        val artifact = openEntry(url, secret)
        // Deleted behind the cache's back: downloaded again rather than handed out to fail every READ.
        if (withContext(io) { artifact.file.exists() }) return artifact
        Slog.w(TAG, "OTA artifact file gone, downloading it again")
        invalidate(artifact)
        return openEntry(url, secret)
    }

    /**
     * Forgets [artifact] and deletes its file, so that the next [open] downloads it again: for an artifact
     * that can no longer be read whole, its file deleted or damaged behind the cache's back. Does nothing if
     * the artifact is no longer here (evicted, or replaced already by a newer download, which stays).
     */
    fun invalidate(artifact: Artifact) {
        val removed = synchronized(lock) {
            val match = entries.entries.firstOrNull { it.value.download.getCompletedOrNull()?.file == artifact.file }
            match?.let { entries.remove(it.key) } != null
        }
        if (removed) scope.launch { artifact.file.delete() }
    }

    private suspend fun openEntry(url: String, secret: String): Artifact {
        val key = keyOf(url, secret)
        val entry = synchronized(lock) {
            val existing = entries[key]?.takeUnless { it.download.isFailed() }
            (existing ?: Entry(startDownload(key, url, secret), 0).also { entries[key] = it })
                .also { it.lastUsed = ++clock }
        }
        return try {
            entry.download.await()
        } catch (c: CancellationException) {
            // Our caller gave up (its session ended); the download itself goes on for the next OPEN.
            if (entry.download.isCancelled) throw ArtifactDownloadException(Status.TRANSIENT_FAILURE, "download canceled")
            throw c
        } catch (e: ArtifactDownloadException) {
            throw e
        } catch (t: Throwable) {
            throw ArtifactDownloadException(Status.TRANSIENT_FAILURE, "download failed: ${t.javaClass.simpleName}", t)
        }
    }

    /** Stops every download and deletes every artifact, in the background. */
    fun clear() {
        synchronized(lock) {
            entries.values.forEach { it.download.cancel() }
            entries.clear()
        }
        thread(name = "spotflow-ota-clear", isDaemon = true) { runCatching { dir.deleteRecursively() } }
    }

    /** Must hold [lock]. */
    private fun startDownload(key: String, url: String, secret: String): Deferred<Artifact> {
        val name = "artifact-${nextFile++}"
        return scope.async {
            prepared.await()
            ensureActive() // cleared: the directory is being deleted
            // Every time: the directory may have been deleted since, with the files in it.
            dir.mkdirs()
            val file = File(dir, name)
            val started = System.currentTimeMillis()
            try {
                val size = downloader.download(url, secret, maxArtifactBytes, file)
                Slog.i(TAG, "OTA artifact downloaded: $size bytes in ${System.currentTimeMillis() - started} ms")
                evictOverflow(key)
                Artifact(file, size)
            } catch (t: Throwable) {
                file.delete() // what a failed download left; resumed downloads stay within one attempt
                if (t !is CancellationException) Slog.w(TAG, "OTA artifact download failed: ${t.message}")
                throw t
            }
        }
    }

    /**
     * Makes room for the artifact [arriving] (whose download is about to complete): keeps at most
     * [maxEntries] downloaded artifacts, dropping the least recently opened.
     */
    private fun evictOverflow(arriving: String) {
        val evicted = synchronized(lock) {
            val done = entries.entries.filter { it.key != arriving && it.value.download.getCompletedOrNull() != null }
            done.sortedBy { it.value.lastUsed }.take((done.size + 1 - maxEntries).coerceAtLeast(0))
                .map { (key, entry) -> entries.remove(key); entry }
        }
        evicted.forEach { entry -> entry.download.getCompletedOrNull()?.file?.delete() }
    }

    private companion object {
        const val TAG = "SpotflowOta"

        /** Identifies an artifact without keeping its URL or secret around in the clear. */
        fun keyOf(url: String, secret: String): String =
            MessageDigest.getInstance("SHA-256").digest("$url\n$secret".toByteArray())
                .joinToString("") { "%02x".format(it) }

        @OptIn(ExperimentalCoroutinesApi::class)
        fun Deferred<*>.isFailed(): Boolean = isCompleted && getCompletionExceptionOrNull() != null

        @OptIn(ExperimentalCoroutinesApi::class)
        fun <T> Deferred<T>.getCompletedOrNull(): T? = if (isCompleted && !isFailed()) getCompleted() else null
    }
}

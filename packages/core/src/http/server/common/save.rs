use crate::crypto;
use crate::http::beam::checkpoint::{CHUNK_SIZE, Checkpoint};
use bytes::Bytes;
use http_body_util::BodyExt;
use hyper::Request;
use hyper::body::Incoming;
use std::future::Future;
use std::path::PathBuf;
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;

/// Channel capacity for file upload chunks (provides backpressure).
const UPLOAD_CHANNEL_CAPACITY: usize = 16;

/// Size of the write buffer that coalesces incoming body chunks (typically one
/// TLS record, ~16 KiB) into larger file writes.
const WRITE_BUFFER_SIZE: usize = 512 * 1024;

/// Where the content of an uploaded file should go, decided by the application.
#[derive(Debug)]
pub enum FileUploadTarget {
    /// The application consumes the binary chunks itself.
    ///
    /// The server forwards chunks into `binary_tx` and closes it at end of file.
    /// The application should compare the number of received bytes with `file.size`
    /// and report the result on the sender side of `result_rx` which determines
    /// the HTTP response (200 on `Ok`, 500 on `Err` or when the sender is dropped).
    ///
    /// Note: the checksum is only verified after the application reported its
    /// result, so a checksum mismatch is not observable by the application here
    /// (unlike [FileUploadTarget::Path] and [FileUploadTarget::Fd]).
    Stream {
        /// Channel the server sends the binary chunks of the file into.
        binary_tx: mpsc::Sender<Bytes>,

        /// Channel on which the application reports whether the file was
        /// processed successfully.
        result_rx: oneshot::Receiver<Result<(), String>>,
    },

    /// The server writes the file to this path (created or truncated)
    /// and reports the result on `result_tx`.
    ///
    /// Timestamps provided in the sender's file metadata are applied to the
    /// written file, so the application does not need to set them itself.
    Path {
        /// The path to write the file to.
        path: PathBuf,

        /// Channel on which the server reports whether the file was saved
        /// successfully, including the checksum verification if one was given.
        result_tx: oneshot::Sender<Result<(), String>>,

        /// Optional channel on which the server reports the number of bytes
        /// written so far. Events are dropped when the channel is full.
        progress_tx: Option<mpsc::Sender<u64>>,
    },

    /// Publishes a new file only after the upload has been verified. An existing
    /// destination is preserved if it appears while the upload is in progress.
    NewPath {
        path: PathBuf,
        result_tx: oneshot::Sender<Result<(), String>>,
        progress_tx: Option<mpsc::Sender<u64>>,
    },

    /// Stages a Beam upload in an app-private, chunk-verified journal. A retry
    /// can replay committed chunks; only a fully verified file is published.
    CheckpointNewPath {
        root: PathBuf,
        destination: PathBuf,
        transfer_id: uuid::Uuid,
        file_id: String,
        result_tx: oneshot::Sender<Result<(), String>>,
        progress_tx: Option<mpsc::Sender<u64>>,
    },

    /// Stages a Beam upload before copying verified bytes to an owned file
    /// descriptor, such as an Android SAF document.
    CheckpointFile {
        root: PathBuf,
        destination: std::fs::File,
        transfer_id: uuid::Uuid,
        file_id: String,
        result_tx: oneshot::Sender<Result<(), String>>,
        progress_tx: Option<mpsc::Sender<u64>>,
    },

    /// The server writes the file to this raw file descriptor (Android only)
    /// and reports the result on `result_tx`.
    ///
    /// Timestamps provided in the sender's file metadata are applied through
    /// the descriptor, which also covers SAF documents that have no path.
    #[cfg(target_os = "android")]
    Fd {
        /// The raw file descriptor to write the file to.
        /// Ownership is transferred; the descriptor is closed after writing.
        fd: std::os::fd::RawFd,

        /// Channel on which the server reports whether the file was saved
        /// successfully, including the checksum verification if one was given.
        result_tx: oneshot::Sender<Result<(), String>>,

        /// Optional channel on which the server reports the number of bytes
        /// written so far. Events are dropped when the channel is full.
        progress_tx: Option<mpsc::Sender<u64>>,
    },
}

/// The sender-provided timestamps of an uploaded file, applied to the written
/// file for [FileUploadTarget::Path] and [FileUploadTarget::Fd].
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct FileTimestamps {
    pub modified: Option<std::time::SystemTime>,
    pub accessed: Option<std::time::SystemTime>,
}

impl FileTimestamps {
    fn is_empty(&self) -> bool {
        self.modified.is_none() && self.accessed.is_none()
    }
}

/// Outcome of receiving an uploaded file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SaveResult {
    /// The file has been received and, if a checksum was given, it matched.
    Success,

    /// The body could not be read or the target failed to process it.
    Failed,

    /// The received bytes do not match the expected SHA-256 checksum.
    HashMismatch,
}

/// Forwards the body of `req` to `target`.
pub(crate) async fn save_req_to_target(
    req: Request<Incoming>,
    target: FileUploadTarget,
    file_size: u64,
    expected_sha256: Option<&str>,
    timestamps: FileTimestamps,
    resume_offset: u64,
    cancel: CancellationToken,
) -> SaveResult {
    use sha2::{Digest, Sha256};

    if resume_offset != 0
        && !matches!(
            &target,
            FileUploadTarget::CheckpointNewPath { .. } | FileUploadTarget::CheckpointFile { .. }
        )
    {
        let error = "Beam resume requires a checkpoint target".to_owned();
        match target {
            FileUploadTarget::Path { result_tx, .. }
            | FileUploadTarget::NewPath { result_tx, .. } => {
                let _ = result_tx.send(Err(error));
            }
            #[cfg(target_os = "android")]
            FileUploadTarget::Fd { result_tx, .. } => {
                let _ = result_tx.send(Err(error));
            }
            FileUploadTarget::Stream { .. } => {}
            FileUploadTarget::CheckpointNewPath { .. }
            | FileUploadTarget::CheckpointFile { .. } => {
                unreachable!()
            }
        }
        return SaveResult::Failed;
    }

    // Resolve the target into a chunk sender and a result receiver.
    // For [FileUploadTarget::Path] and [FileUploadTarget::Fd], the application's
    // result channel is answered by this function once the complete outcome
    // (including the checksum verification) is known.
    let mut staged_path = None;
    let mut verify_request_body = true;
    let mut checkpoint_completion_tx = None;
    let (binary_tx, result_rx, app_result_tx) = match target {
        FileUploadTarget::Stream {
            binary_tx,
            result_rx,
        } => (binary_tx, result_rx, None),
        FileUploadTarget::Path {
            path,
            result_tx,
            progress_tx,
        } => {
            let (binary_tx, result_rx) = spawn_file_writer(
                async move {
                    tokio::fs::File::create(&path)
                        .await
                        .map_err(|e| format!("Failed to create {}: {e}", path.display()))
                },
                file_size,
                progress_tx,
                timestamps,
            );
            (binary_tx, result_rx, Some(result_tx))
        }
        FileUploadTarget::NewPath {
            path,
            result_tx,
            progress_tx,
        } => {
            let parent = path
                .parent()
                .filter(|parent| !parent.as_os_str().is_empty())
                .unwrap_or_else(|| std::path::Path::new("."))
                .to_path_buf();
            let staged = tokio::task::spawn_blocking(move || {
                tempfile::Builder::new()
                    .prefix(".beam-")
                    .suffix(".part")
                    .tempfile_in(parent)
            })
            .await
            .map_err(|error| error.to_string())
            .and_then(|result| result.map_err(|error| error.to_string()));
            let staged = match staged {
                Ok(staged) => staged,
                Err(error) => {
                    let _ =
                        result_tx.send(Err(format!("Failed to create a receive file: {error}")));
                    return SaveResult::Failed;
                }
            };
            let (file, temporary_path) = staged.into_parts();
            staged_path = Some((temporary_path, path));
            let (binary_tx, result_rx) = spawn_file_writer(
                async move { Ok(tokio::fs::File::from_std(file)) },
                file_size,
                progress_tx,
                timestamps,
            );
            (binary_tx, result_rx, Some(result_tx))
        }
        FileUploadTarget::CheckpointNewPath {
            root,
            destination,
            transfer_id,
            file_id,
            result_tx,
            progress_tx,
        } => {
            verify_request_body = false;
            let Some(expected_sha256) = expected_sha256 else {
                let _ = result_tx.send(Err("Beam checkpoint requires a file digest".to_owned()));
                return SaveResult::Failed;
            };
            let (binary_tx, result_rx, completion_tx) = spawn_checkpoint_writer(
                root,
                CheckpointDestination::NewPath(destination),
                transfer_id,
                file_id,
                file_size,
                expected_sha256.to_owned(),
                progress_tx,
                timestamps,
                resume_offset,
                cancel.clone(),
            );
            checkpoint_completion_tx = Some(completion_tx);
            (binary_tx, result_rx, Some(result_tx))
        }
        FileUploadTarget::CheckpointFile {
            root,
            destination,
            transfer_id,
            file_id,
            result_tx,
            progress_tx,
        } => {
            verify_request_body = false;
            let Some(expected_sha256) = expected_sha256 else {
                let _ = result_tx.send(Err("Beam checkpoint requires a file digest".to_owned()));
                return SaveResult::Failed;
            };
            let (binary_tx, result_rx, completion_tx) = spawn_checkpoint_writer(
                root,
                CheckpointDestination::File(destination),
                transfer_id,
                file_id,
                file_size,
                expected_sha256.to_owned(),
                progress_tx,
                timestamps,
                resume_offset,
                cancel.clone(),
            );
            checkpoint_completion_tx = Some(completion_tx);
            (binary_tx, result_rx, Some(result_tx))
        }
        #[cfg(target_os = "android")]
        FileUploadTarget::Fd {
            fd,
            result_tx,
            progress_tx,
        } => {
            let (binary_tx, result_rx) = spawn_file_writer(
                async move {
                    use std::os::fd::FromRawFd;

                    // SAFETY: the descriptor is owned by this transfer; wrapping it in
                    // a File transfers that ownership so it is closed once writing finishes.
                    let std_file = unsafe { std::fs::File::from_raw_fd(fd) };
                    Ok(tokio::fs::File::from_std(std_file))
                },
                file_size,
                progress_tx,
                timestamps,
            );
            (binary_tx, result_rx, Some(result_tx))
        }
    };

    // Forward the request body to the target, hashing it on the way if requested.
    let mut hasher = verify_request_body
        .then(|| expected_sha256.map(|_| Sha256::new()))
        .flatten();
    let mut body = req.into_body();
    let mut stream_error = false;
    loop {
        let frame = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                stream_error = true;
                break;
            }
            frame = body.frame() => frame,
        };
        let Some(frame) = frame else { break };
        match frame {
            Ok(frame) => {
                let Ok(data) = frame.into_data() else {
                    continue; // ignore non-data frames (e.g. trailers)
                };
                if data.is_empty() {
                    continue;
                }
                if let Some(hasher) = &mut hasher {
                    hasher.update(&data);
                }
                let sent = tokio::select! {
                    biased;
                    _ = cancel.cancelled() => {
                        stream_error = true;
                        break;
                    }
                    sent = binary_tx.send(data) => sent,
                };
                if sent.is_err() {
                    // The receiver is gone (dropped by the application or
                    // closed by the file writer after an error).
                    stream_error = true;
                    break;
                }
            }
            Err(err) => {
                tracing::warn!("Error reading upload body of file: {err:#}");
                stream_error = true;
                break;
            }
        }
    }

    // Signal end of file to the receiving side.
    drop(binary_tx);
    // A complete byte count does not prove the HTTP body ended cleanly. The
    // checkpoint writer may publish only after the request stream did so.
    if let Some(completion_tx) = checkpoint_completion_tx {
        if !stream_error && !cancel.is_cancelled() {
            let _ = completion_tx.send(());
        }
    }

    // Determine the outcome; `error` carries the reason for the application.
    let (result, error): (SaveResult, Option<String>) = 'outcome: {
        if stream_error {
            // The file writer (if any) fails with a size mismatch or its own
            // write error once the channel is closed; collect that reason.
            let error = match app_result_tx.is_some() {
                true => match result_rx.await {
                    Ok(Err(err)) => Some(err),
                    _ => None,
                },
                false => None,
            };
            break 'outcome (
                SaveResult::Failed,
                error.or(Some("Upload aborted".to_string())),
            );
        }

        match result_rx.await {
            Ok(Ok(())) => (),
            Ok(Err(err)) => {
                tracing::warn!("Failed to process file: {err}");
                break 'outcome (SaveResult::Failed, Some(err));
            }
            Err(_) => break 'outcome (SaveResult::Failed, Some("Upload aborted".to_string())),
        }

        if let (Some(hasher), Some(expected)) = (hasher, expected_sha256) {
            let actual = crypto::hash::to_hex(&hasher.finalize());
            if !actual.eq_ignore_ascii_case(expected) {
                tracing::warn!("Checksum mismatch: expected {expected}, got {actual}");
                break 'outcome (
                    SaveResult::HashMismatch,
                    Some("Checksum mismatch".to_string()),
                );
            }
        }

        if let Some((staged, destination)) = staged_path {
            let published = tokio::task::spawn_blocking(move || {
                staged
                    .persist_noclobber(destination)
                    .map_err(|error| error.to_string())
            })
            .await
            .map_err(|error| error.to_string())
            .and_then(|result| result);
            if let Err(error) = published {
                break 'outcome (
                    SaveResult::Failed,
                    Some(format!("Failed to publish received file: {error}")),
                );
            }
        }
        (SaveResult::Success, None)
    };

    if let Some(app_result_tx) = app_result_tx {
        let _ = app_result_tx.send(match error {
            None => Ok(()),
            Some(err) => Err(err),
        });
    }

    result
}

enum CheckpointDestination {
    NewPath(PathBuf),
    File(std::fs::File),
}

fn spawn_checkpoint_writer(
    root: PathBuf,
    destination: CheckpointDestination,
    transfer_id: uuid::Uuid,
    file_id: String,
    expected_size: u64,
    expected_sha256: String,
    progress_tx: Option<mpsc::Sender<u64>>,
    timestamps: FileTimestamps,
    resume_offset: u64,
    cancel: CancellationToken,
) -> (
    mpsc::Sender<Bytes>,
    oneshot::Receiver<Result<(), String>>,
    std::sync::mpsc::Sender<()>,
) {
    let (binary_tx, mut binary_rx) = mpsc::channel::<Bytes>(UPLOAD_CHANNEL_CAPACITY);
    let (internal_tx, internal_rx) = oneshot::channel();
    let (completion_tx, completion_rx) = std::sync::mpsc::channel();
    tokio::task::spawn_blocking(move || {
        let result = write_checkpoint_from_receiver(
            &mut binary_rx,
            completion_rx,
            &root,
            destination,
            transfer_id,
            &file_id,
            expected_size,
            &expected_sha256,
            progress_tx,
            timestamps,
            resume_offset,
            cancel,
        )
        .map_err(|error| format!("{error:#}"));
        binary_rx.close();
        let _ = internal_tx.send(result);
    });
    (binary_tx, internal_rx, completion_tx)
}

/// Consumes at most one complete Beam chunk at a time. A truncated request
/// leaves its last partial chunk uncommitted, so the next request can replay
/// it without trusting bytes that were never fully received.
fn write_checkpoint_from_receiver(
    rx: &mut mpsc::Receiver<Bytes>,
    completion_rx: std::sync::mpsc::Receiver<()>,
    root: &std::path::Path,
    destination: CheckpointDestination,
    transfer_id: uuid::Uuid,
    file_id: &str,
    expected_size: u64,
    expected_sha256: &str,
    progress_tx: Option<mpsc::Sender<u64>>,
    timestamps: FileTimestamps,
    resume_offset: u64,
    cancel: CancellationToken,
) -> anyhow::Result<()> {
    use anyhow::{Context, bail};

    let mut checkpoint =
        Checkpoint::open(root, transfer_id, file_id, expected_size, expected_sha256)?;
    if resume_offset != 0 && resume_offset != checkpoint.verified_offset() {
        bail!("Beam resume offset does not match verified progress");
    }
    let mut seen = resume_offset;
    let mut next_offset = resume_offset;
    let mut buffer = Vec::with_capacity(CHUNK_SIZE);
    while let Some(frame) = rx.blocking_recv() {
        if frame.len() as u64 > expected_size.saturating_sub(seen) {
            bail!("Beam upload exceeds the declared file size");
        }
        seen += frame.len() as u64;
        let mut remaining = frame.as_ref();
        while !remaining.is_empty() {
            let target_len = (expected_size - next_offset).min(CHUNK_SIZE as u64) as usize;
            let take = (target_len - buffer.len()).min(remaining.len());
            buffer.extend_from_slice(&remaining[..take]);
            remaining = &remaining[take..];
            if buffer.len() == target_len {
                checkpoint.accept_replayed_chunk(next_offset, &buffer)?;
                next_offset += buffer.len() as u64;
                buffer.clear();
                if let Some(progress_tx) = &progress_tx {
                    let _ = progress_tx.try_send(next_offset);
                }
            }
        }
    }
    if seen != expected_size {
        bail!("Beam upload ended after {seen} of {expected_size} bytes");
    }
    completion_rx
        .recv()
        .context("Beam upload request was aborted")?;
    if cancel.is_cancelled() {
        bail!("Beam upload cancelled");
    }
    checkpoint.verify_complete().context("Verify Beam upload")?;
    if cancel.is_cancelled() {
        bail!("Beam upload cancelled");
    }
    let file = match destination {
        CheckpointDestination::NewPath(path) => {
            checkpoint.publish_new(&path)?;
            std::fs::OpenOptions::new().write(true).open(path)
        }
        CheckpointDestination::File(file) => {
            checkpoint.publish_to_file(&file)?;
            Ok(file)
        }
    };

    if !timestamps.is_empty() {
        let mut times = std::fs::FileTimes::new();
        if let Some(modified) = timestamps.modified {
            times = times.set_modified(modified);
        }
        if let Some(accessed) = timestamps.accessed {
            times = times.set_accessed(accessed);
        }
        match file {
            Ok(file) => {
                if let Err(error) = file.set_times(times) {
                    tracing::warn!("Could not set Beam receive timestamps: {error}");
                }
            }
            Err(error) => {
                tracing::warn!("Could not open Beam receive file for timestamps: {error}")
            }
        }
    }
    if let Some(progress_tx) = &progress_tx {
        let _ = progress_tx.try_send(expected_size);
    }
    Ok(())
}

/// Spawns a task that writes incoming chunks to a file provided by `open`.
///
/// Returns the sender for the binary chunks and a receiver for the final result.
fn spawn_file_writer(
    open: impl Future<Output = Result<tokio::fs::File, String>> + Send + 'static,
    expected_size: u64,
    progress_tx: Option<mpsc::Sender<u64>>,
    timestamps: FileTimestamps,
) -> (mpsc::Sender<Bytes>, oneshot::Receiver<Result<(), String>>) {
    let (binary_tx, mut binary_rx) = mpsc::channel::<Bytes>(UPLOAD_CHANNEL_CAPACITY);
    let (internal_tx, internal_rx) = oneshot::channel::<Result<(), String>>();

    tokio::spawn(async move {
        let result =
            write_file_from_receiver(open, expected_size, &mut binary_rx, progress_tx, timestamps)
                .await;
        // Unblock the request handler if it is still sending chunks.
        binary_rx.close();
        let _ = internal_tx.send(result);
    });

    (binary_tx, internal_rx)
}

/// Writes all chunks received on `rx` to the file provided by `open`.
///
/// Fails if the total number of written bytes does not match `expected_size`
/// (e.g. the sender disconnected mid-transfer).
///
/// The file is truncated to the written size, so that a target that pointed at
/// a longer, pre-existing file cannot keep a tail of the old content.
///
/// The sender-provided `timestamps` are applied to the completely written
/// file. This happens on the still-open handle: an Android file descriptor has
/// no path to address the file by afterwards.
async fn write_file_from_receiver(
    open: impl Future<Output = Result<tokio::fs::File, String>>,
    expected_size: u64,
    rx: &mut mpsc::Receiver<Bytes>,
    progress_tx: Option<mpsc::Sender<u64>>,
    timestamps: FileTimestamps,
) -> Result<(), String> {
    use tokio::io::AsyncWriteExt;

    let mut file = tokio::io::BufWriter::with_capacity(WRITE_BUFFER_SIZE, open.await?);
    let mut written: u64 = 0;
    while let Some(chunk) = rx.recv().await {
        written += chunk.len() as u64;
        if written > expected_size {
            return Err(format!(
                "Expected {expected_size} bytes, received at least {written}"
            ));
        }
        file.write_all(&chunk)
            .await
            .map_err(|e| format!("Failed to write file: {e}"))?;
        if let Some(progress_tx) = &progress_tx {
            // Progress is best-effort: drop the event when the consumer lags.
            let _ = progress_tx.try_send(written);
        }
    }
    file.flush()
        .await
        .map_err(|e| format!("Failed to flush file: {e}"))?;
    let file = file.into_inner();

    if written != expected_size {
        return Err(format!(
            "Expected {expected_size} bytes, received {written}"
        ));
    }

    // Drops content beyond the file that was just written, in case the target
    // pointed at a longer, pre-existing file: opening truncates for paths and
    // for descriptors opened with the SAF "wt" mode, but a document provider is
    // free to ignore that mode. Retries of the same upload are covered by the
    // exact size check above either way.
    //
    // Best-effort: a provider may back the descriptor by something that cannot
    // be truncated (e.g. a pipe), which must not fail the completed transfer.
    if let Err(e) = file.set_len(written).await {
        tracing::warn!("Could not truncate file to {written} bytes: {e}");
    }

    // The timestamps are applied last because the writes and the truncation
    // above update the modification time themselves.
    //
    // Best-effort: the provider backing an Android file descriptor may not
    // support changing timestamps, which must not fail the completed transfer.
    if !timestamps.is_empty() {
        let mut times = std::fs::FileTimes::new();
        if let Some(modified) = timestamps.modified {
            times = times.set_modified(modified);
        }
        if let Some(accessed) = timestamps.accessed {
            times = times.set_accessed(accessed);
        }
        let file = file.into_std().await;
        // Also closes the file, off the async runtime like tokio::fs does.
        let result = tokio::task::spawn_blocking(move || file.set_times(times)).await;
        if let Ok(Err(e)) = result {
            tracing::warn!("Could not set file timestamps: {e}");
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn checkpoint_writer_replays_verified_chunks_after_truncated_upload() {
        let directory = tempfile::tempdir().unwrap();
        let checkpoint_root = directory.path().join("checkpoints");
        let destination = directory.path().join("received.bin");
        let transfer_id = uuid::Uuid::new_v4();
        let data = vec![42; CHUNK_SIZE + 17];
        let digest = crypto::hash::sha256_hex(&data);

        let (tx, result, completion) = spawn_checkpoint_writer(
            checkpoint_root.clone(),
            CheckpointDestination::NewPath(destination.clone()),
            transfer_id,
            "file".to_owned(),
            data.len() as u64,
            digest.clone(),
            None,
            FileTimestamps::default(),
            0,
            CancellationToken::new(),
        );
        tx.send(Bytes::copy_from_slice(&data[..CHUNK_SIZE + 3]))
            .await
            .unwrap();
        drop(tx);
        drop(completion);
        assert!(result.await.unwrap().is_err());
        assert!(!destination.exists());
        let checkpoint = Checkpoint::open(
            &checkpoint_root,
            transfer_id,
            "file",
            data.len() as u64,
            &digest,
        )
        .unwrap();
        assert_eq!(checkpoint.verified_offset(), CHUNK_SIZE as u64);
        drop(checkpoint);

        let (tx, result, completion) = spawn_checkpoint_writer(
            checkpoint_root.clone(),
            CheckpointDestination::NewPath(destination.clone()),
            transfer_id,
            "file".to_owned(),
            data.len() as u64,
            digest.clone(),
            None,
            FileTimestamps::default(),
            0,
            CancellationToken::new(),
        );
        for frame in data.chunks(37_000) {
            tx.send(Bytes::copy_from_slice(frame)).await.unwrap();
        }
        drop(tx);
        drop(completion);
        assert!(result.await.unwrap().is_err());
        assert!(!destination.exists());

        let (tx, result, completion) = spawn_checkpoint_writer(
            checkpoint_root.clone(),
            CheckpointDestination::NewPath(destination.clone()),
            transfer_id,
            "file".to_owned(),
            data.len() as u64,
            digest,
            None,
            FileTimestamps::default(),
            data.len() as u64,
            CancellationToken::new(),
        );
        drop(tx);
        completion.send(()).unwrap();
        result.await.unwrap().unwrap();
        assert_eq!(std::fs::read(destination).unwrap(), data);
        assert_eq!(std::fs::read_dir(checkpoint_root).unwrap().count(), 0);
    }

    #[tokio::test]
    async fn checkpoint_writer_publishes_verified_resume_to_open_file() {
        let directory = tempfile::tempdir().unwrap();
        let checkpoint_root = directory.path().join("checkpoints");
        let destination = directory.path().join("saf-document.bin");
        let transfer_id = uuid::Uuid::new_v4();
        let data = vec![23; CHUNK_SIZE + 17];
        let digest = crypto::hash::sha256_hex(&data);
        let (tx, result, completion) = spawn_checkpoint_writer(
            checkpoint_root.clone(),
            CheckpointDestination::File(std::fs::File::create(&destination).unwrap()),
            transfer_id,
            "file".to_owned(),
            data.len() as u64,
            digest.clone(),
            None,
            FileTimestamps::default(),
            0,
            CancellationToken::new(),
        );
        tx.send(Bytes::copy_from_slice(&data[..CHUNK_SIZE + 3]))
            .await
            .unwrap();
        drop(tx);
        drop(completion);
        assert!(result.await.unwrap().is_err());
        assert_eq!(std::fs::metadata(&destination).unwrap().len(), 0);

        let (tx, result, completion) = spawn_checkpoint_writer(
            checkpoint_root.clone(),
            CheckpointDestination::File(std::fs::File::create(&destination).unwrap()),
            transfer_id,
            "file".to_owned(),
            data.len() as u64,
            digest,
            None,
            FileTimestamps::default(),
            CHUNK_SIZE as u64,
            CancellationToken::new(),
        );
        tx.send(Bytes::copy_from_slice(&data[CHUNK_SIZE..]))
            .await
            .unwrap();
        drop(tx);
        completion.send(()).unwrap();
        result.await.unwrap().unwrap();
        assert_eq!(std::fs::read(destination).unwrap(), data);
        assert_eq!(std::fs::read_dir(checkpoint_root).unwrap().count(), 0);
    }
}

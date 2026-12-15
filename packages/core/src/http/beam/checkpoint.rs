//! Durable, verified partial files for Beam uploads.
//!
//! The journal is written only after the matching file bytes have been
//! flushed. On reopen, every committed chunk is checked again and an
//! uncommitted tail is discarded before the next upload begins.

use crate::crypto::hash::sha256_hex;
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use uuid::Uuid;

pub const CHUNK_SIZE: usize = 1024 * 1024;
const JOURNAL_VERSION: u8 = 1;

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Journal {
    version: u8,
    transfer_id: Uuid,
    file_id: String,
    total_size: u64,
    sha256: String,
    chunks: Vec<String>,
}

/// An app-private partial file. Only the file's owner may open the checkpoint
/// directory; the caller authenticates the sender before using this type.
pub struct Checkpoint {
    root: PathBuf,
    part_path: PathBuf,
    journal_path: PathBuf,
    part: File,
    journal: Journal,
}

impl Checkpoint {
    pub fn open(
        root: &Path,
        transfer_id: Uuid,
        file_id: &str,
        total_size: u64,
        sha256: &str,
    ) -> Result<Self> {
        if file_id.is_empty()
            || sha256.len() != 64
            || !sha256.bytes().all(|byte| byte.is_ascii_hexdigit())
        {
            bail!("Invalid Beam checkpoint identity");
        }
        fs::create_dir_all(root).context("Create Beam checkpoint directory")?;
        let key = Self::key(transfer_id, file_id);
        let part_path = root.join(format!("{key}.part"));
        let journal_path = root.join(format!("{key}.json"));
        let mut journal = if journal_path.exists() {
            serde_json::from_reader(File::open(&journal_path)?)
                .context("Read Beam checkpoint journal")?
        } else {
            Journal {
                version: JOURNAL_VERSION,
                transfer_id,
                file_id: file_id.to_owned(),
                total_size,
                sha256: sha256.to_ascii_lowercase(),
                chunks: Vec::new(),
            }
        };
        if journal.version != JOURNAL_VERSION
            || journal.transfer_id != transfer_id
            || journal.file_id != file_id
            || journal.total_size != total_size
            || !journal.sha256.eq_ignore_ascii_case(sha256)
            || journal.chunks.len() as u64 > total_size.div_ceil(CHUNK_SIZE as u64)
        {
            bail!("Beam checkpoint does not match the transfer manifest");
        }
        let mut part = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .open(&part_path)?;
        let mut verified = 0u64;
        let mut index = 0;
        while index < journal.chunks.len() {
            let digest = &journal.chunks[index];
            let length = (total_size - verified).min(CHUNK_SIZE as u64) as usize;
            let mut bytes = vec![0; length];
            if part.read_exact(&mut bytes).is_err()
                || !sha256_hex(&bytes).eq_ignore_ascii_case(digest)
            {
                journal.chunks.truncate(index);
                break;
            }
            verified += length as u64;
            index += 1;
        }
        part.set_len(verified)?;
        part.seek(SeekFrom::Start(verified))?;
        let checkpoint = Self {
            root: root.to_path_buf(),
            part_path,
            journal_path,
            part,
            journal,
        };
        checkpoint.write_journal()?;
        Ok(checkpoint)
    }

    pub fn verified_offset(&self) -> u64 {
        (self.journal.chunks.len() as u64 * CHUNK_SIZE as u64).min(self.journal.total_size)
    }

    /// Digest of the verified prefix, used by the sender to detect a changed
    /// source before it transmits the remaining bytes.
    pub fn verified_prefix_sha256(&mut self) -> Result<String> {
        self.part.seek(SeekFrom::Start(0))?;
        let mut hasher = Sha256::new();
        let mut remaining = self.verified_offset();
        let mut buffer = [0_u8; 64 * 1024];
        while remaining != 0 {
            let take = remaining.min(buffer.len() as u64) as usize;
            let count = self.part.read(&mut buffer[..take])?;
            if count == 0 {
                bail!("Beam checkpoint ended before the verified offset");
            }
            hasher.update(&buffer[..count]);
            remaining -= count as u64;
        }
        self.part.seek(SeekFrom::Start(self.verified_offset()))?;
        Ok(crate::crypto::hash::to_hex(&hasher.finalize()))
    }

    pub fn append_chunk(
        &mut self,
        offset: u64,
        bytes: &[u8],
        declared_sha256: &str,
    ) -> Result<u64> {
        if offset != self.verified_offset() {
            bail!("Beam chunk offset does not match verified progress");
        }
        let expected_len = (self.journal.total_size - offset).min(CHUNK_SIZE as u64) as usize;
        if expected_len == 0
            || bytes.len() != expected_len
            || !sha256_hex(bytes).eq_ignore_ascii_case(declared_sha256)
        {
            bail!("Beam chunk length or digest is invalid");
        }
        self.part.set_len(offset)?;
        self.part.seek(SeekFrom::Start(offset))?;
        self.part.write_all(bytes)?;
        self.part.sync_data()?;
        self.journal
            .chunks
            .push(declared_sha256.to_ascii_lowercase());
        if let Err(error) = self.write_journal() {
            self.journal.chunks.pop();
            self.part.set_len(offset)?;
            return Err(error);
        }
        Ok(self.verified_offset())
    }

    /// Accepts an in-order chunk from an upload that starts at byte zero.
    /// Already committed chunks are checked against the journal, so retrying
    /// a broken request does not rewrite them or accept changed source bytes.
    pub fn accept_replayed_chunk(&mut self, offset: u64, bytes: &[u8]) -> Result<u64> {
        let expected_len =
            (self.journal.total_size.saturating_sub(offset)).min(CHUNK_SIZE as u64) as usize;
        if offset % CHUNK_SIZE as u64 != 0 || expected_len == 0 || bytes.len() != expected_len {
            bail!("Invalid Beam chunk offset or length");
        }
        let digest = sha256_hex(bytes);
        if offset < self.verified_offset() {
            let index = (offset / CHUNK_SIZE as u64) as usize;
            if !self.journal.chunks[index].eq_ignore_ascii_case(&digest) {
                bail!("Beam source changed after checkpoint");
            }
            return Ok(self.verified_offset());
        }
        self.append_chunk(offset, bytes, &digest)
    }

    pub fn verify_complete(&mut self) -> Result<()> {
        if self.verified_offset() != self.journal.total_size {
            bail!("Beam upload is incomplete");
        }
        self.part.seek(SeekFrom::Start(0))?;
        let mut hasher = Sha256::new();
        let mut buffer = vec![0; 512 * 1024];
        loop {
            let count = self.part.read(&mut buffer)?;
            if count == 0 {
                break;
            }
            hasher.update(&buffer[..count]);
        }
        let actual = crate::crypto::hash::to_hex(&hasher.finalize());
        if !actual.eq_ignore_ascii_case(&self.journal.sha256) {
            bail!("Beam file digest does not match manifest");
        }
        Ok(())
    }

    pub fn part_path(&self) -> &Path {
        &self.part_path
    }

    /// Publishes a verified checkpoint without replacing an existing file.
    /// The destination remains invisible until the staged copy is complete.
    /// A failed copy or name collision leaves the checkpoint available to retry.
    pub fn publish_new(mut self, destination: &Path) -> Result<()> {
        self.verify_complete()?;
        let parent = destination
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        let mut staged = tempfile::Builder::new()
            .prefix(".beam-")
            .suffix(".part")
            .tempfile_in(parent)
            .context("Stage Beam receive file")?;
        self.part.seek(SeekFrom::Start(0))?;
        std::io::copy(&mut self.part, &mut staged).context("Copy verified Beam receive file")?;
        staged.flush()?;
        staged.as_file().sync_all()?;
        staged
            .persist_noclobber(destination)
            .map_err(|error| error.error)
            .context("Publish Beam receive file")?;
        let Self {
            part,
            root,
            journal,
            ..
        } = self;
        drop(part);
        // Publication succeeded. A failed cleanup can be retried later and
        // must not turn the completed transfer into a reported failure.
        if let Err(error) = Self::clear(&root, journal.transfer_id, &journal.file_id) {
            tracing::warn!("Could not clear published Beam checkpoint: {error:#}");
        }
        Ok(())
    }

    /// Copies a verified checkpoint to an already opened destination, such as
    /// an Android SAF document. A failed copy keeps the journal for a retry.
    pub fn publish_to_file(mut self, destination: &File) -> Result<()> {
        self.verify_complete()?;
        self.part.seek(SeekFrom::Start(0))?;
        let mut writer = destination;
        std::io::copy(&mut self.part, &mut writer).context("Copy verified Beam receive file")?;
        writer.flush()?;
        destination.sync_all()?;
        let Self {
            part,
            root,
            journal,
            ..
        } = self;
        drop(part);
        if let Err(error) = Self::clear(&root, journal.transfer_id, &journal.file_id) {
            tracing::warn!("Could not clear published Beam checkpoint: {error:#}");
        }
        Ok(())
    }

    pub fn cancel(self) -> Result<()> {
        let Self {
            part,
            root,
            journal,
            ..
        } = self;
        drop(part);
        Self::clear(&root, journal.transfer_id, &journal.file_id)
    }

    /// Removes a checkpoint even when its journal is unreadable. Safe to call
    /// again after a cancellation or cleanup following a crash.
    pub fn clear(root: &Path, transfer_id: Uuid, file_id: &str) -> Result<()> {
        let key = Self::key(transfer_id, file_id);
        for path in [
            root.join(format!("{key}.part")),
            root.join(format!("{key}.json")),
        ] {
            if let Err(error) = fs::remove_file(path) {
                if error.kind() != std::io::ErrorKind::NotFound {
                    return Err(error.into());
                }
            }
        }
        Ok(())
    }

    fn key(transfer_id: Uuid, file_id: &str) -> String {
        sha256_hex(format!("{transfer_id}:{file_id}").as_bytes())
    }

    fn write_journal(&self) -> Result<()> {
        let mut staged = tempfile::NamedTempFile::new_in(&self.root)?;
        serde_json::to_writer(&mut staged, &self.journal)?;
        staged.flush()?;
        staged.as_file().sync_all()?;
        staged
            .persist(&self.journal_path)
            .map_err(|error| error.error)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restart_keeps_only_verified_chunks() {
        let root = tempfile::tempdir().unwrap();
        let id = Uuid::new_v4();
        let data = vec![23; CHUNK_SIZE + 3];
        let digest = sha256_hex(&data);
        let mut checkpoint =
            Checkpoint::open(root.path(), id, "file", data.len() as u64, &digest).unwrap();
        assert_eq!(
            checkpoint
                .append_chunk(0, &data[..CHUNK_SIZE], &sha256_hex(&data[..CHUNK_SIZE]))
                .unwrap(),
            CHUNK_SIZE as u64
        );
        fs::OpenOptions::new()
            .append(true)
            .open(checkpoint.part_path())
            .unwrap()
            .write_all(b"uncommitted")
            .unwrap();
        drop(checkpoint);
        let mut reopened =
            Checkpoint::open(root.path(), id, "file", data.len() as u64, &digest).unwrap();
        assert_eq!(reopened.verified_offset(), CHUNK_SIZE as u64);
        assert_eq!(
            fs::metadata(reopened.part_path()).unwrap().len(),
            CHUNK_SIZE as u64
        );
        reopened
            .append_chunk(
                CHUNK_SIZE as u64,
                &data[CHUNK_SIZE..],
                &sha256_hex(&data[CHUNK_SIZE..]),
            )
            .unwrap();
        reopened.verify_complete().unwrap();
        reopened.cancel().unwrap();
        Checkpoint::clear(root.path(), id, "file").unwrap();
    }

    #[test]
    fn publish_preserves_existing_file_and_retries_from_checkpoint() {
        let root = tempfile::tempdir().unwrap();
        let id = Uuid::new_v4();
        let bytes = b"verified Beam contents";
        let digest = sha256_hex(bytes);
        let destination = root.path().join("received.txt");
        let mut checkpoint =
            Checkpoint::open(root.path(), id, "file", bytes.len() as u64, &digest).unwrap();
        checkpoint.append_chunk(0, bytes, &digest).unwrap();

        fs::write(&destination, b"existing file").unwrap();
        assert!(checkpoint.publish_new(&destination).is_err());
        assert_eq!(fs::read(&destination).unwrap(), b"existing file");

        let checkpoint =
            Checkpoint::open(root.path(), id, "file", bytes.len() as u64, &digest).unwrap();
        assert_eq!(checkpoint.verified_offset(), bytes.len() as u64);
        let second_destination = root.path().join("received (1).txt");
        checkpoint.publish_new(&second_destination).unwrap();
        assert_eq!(fs::read(&second_destination).unwrap(), bytes);
        let key = Checkpoint::key(id, "file");
        assert!(!root.path().join(format!("{key}.part")).exists());
        assert!(!root.path().join(format!("{key}.json")).exists());
    }

    #[test]
    fn replay_rejects_changed_source_and_preserves_verified_bytes() {
        let root = tempfile::tempdir().unwrap();
        let id = Uuid::new_v4();
        let data = vec![17; CHUNK_SIZE + 1];
        let digest = sha256_hex(&data);
        let mut checkpoint =
            Checkpoint::open(root.path(), id, "file", data.len() as u64, &digest).unwrap();
        checkpoint
            .accept_replayed_chunk(0, &data[..CHUNK_SIZE])
            .unwrap();
        drop(checkpoint);

        let mut checkpoint =
            Checkpoint::open(root.path(), id, "file", data.len() as u64, &digest).unwrap();
        assert!(
            checkpoint
                .accept_replayed_chunk(0, &vec![18; CHUNK_SIZE])
                .is_err()
        );
        assert_eq!(checkpoint.verified_offset(), CHUNK_SIZE as u64);
        checkpoint
            .accept_replayed_chunk(0, &data[..CHUNK_SIZE])
            .unwrap();
        checkpoint
            .accept_replayed_chunk(CHUNK_SIZE as u64, &data[CHUNK_SIZE..])
            .unwrap();
        checkpoint.verify_complete().unwrap();
    }

    #[test]
    fn changed_manifest_and_corrupt_bytes_do_not_resume() {
        let root = tempfile::tempdir().unwrap();
        let id = Uuid::new_v4();
        let data = vec![42; CHUNK_SIZE];
        let digest = sha256_hex(&data);
        let mut checkpoint =
            Checkpoint::open(root.path(), id, "file", data.len() as u64, &digest).unwrap();
        checkpoint.append_chunk(0, &data, &digest).unwrap();
        let part_path = checkpoint.part_path().to_path_buf();
        drop(checkpoint);
        assert!(
            Checkpoint::open(
                root.path(),
                id,
                "file",
                data.len() as u64,
                &sha256_hex(b"changed")
            )
            .is_err()
        );
        fs::write(&part_path, vec![7; CHUNK_SIZE]).unwrap();
        let mut reopened =
            Checkpoint::open(root.path(), id, "file", data.len() as u64, &digest).unwrap();
        assert_eq!(reopened.verified_offset(), 0);
        assert!(reopened.append_chunk(1, &data, &digest).is_err());
        let changed = vec![7; CHUNK_SIZE];
        reopened
            .append_chunk(0, &changed, &sha256_hex(&changed))
            .unwrap();
        assert!(reopened.verify_complete().is_err());
    }
}

use crate::http::dto_v2::PrepareUploadRequestDtoV2;
use crate::util::filename::{self, Rules};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

pub mod checkpoint;

pub const MANIFEST_VERSION: u16 = 1;

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Capabilities {
    pub manifest_versions: Vec<u16>,
}

/// Progress the receiver has verified on disk for an accepted Beam file.
#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UploadStatus {
    pub offset: u64,
    pub size: u64,
    pub chunk_size: u64,
    pub prefix_sha256: String,
}

/// The Beam prepare request carries the v2 file metadata and sender identity.
/// A manifest version adds requirements for paths and checksums without
/// changing the LocalSend wire format.
#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Manifest {
    pub manifest_version: u16,
    pub transfer_id: uuid::Uuid,
    #[serde(flatten)]
    pub upload: PrepareUploadRequestDtoV2,
}

impl Manifest {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.manifest_version != MANIFEST_VERSION {
            return Err("Unsupported manifest version");
        }
        if self.transfer_id.is_nil() {
            return Err("Invalid transfer ID");
        }
        if self.upload.files.is_empty() {
            return Err("Empty transfer manifest");
        }
        let mut total = 0i64;
        let mut paths = HashSet::with_capacity(self.upload.files.len());
        for (id, file) in &self.upload.files {
            if id.is_empty() || id != &file.id {
                return Err("File ID does not match the manifest key");
            }
            if !file.sha256.as_deref().is_some_and(|digest| {
                digest.len() == 64 && digest.bytes().all(|digit| digit.is_ascii_hexdigit())
            }) {
                return Err("Each manifest file requires a SHA-256 digest");
            }
            total = i64::try_from(file.size)
                .ok()
                .and_then(|size| total.checked_add(size))
                .ok_or("Transfer size is too large")?;

            let path = filename::normalize(&file.file_name);
            if path
                .split('/')
                .any(|component| !filename::is_valid(component, Rules::Universal))
            {
                return Err("Invalid relative file path");
            }
            if !paths.insert(path.to_lowercase()) {
                return Err("Duplicate file path");
            }
        }
        for path in &paths {
            for (index, _) in path.match_indices('/') {
                if paths.contains(&path[..index]) {
                    return Err("File path is also used as a directory");
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn manifest(paths: &[&str]) -> Manifest {
        let files: serde_json::Map<String, serde_json::Value> = paths
            .iter()
            .enumerate()
            .map(|(index, path)| {
                let id = index.to_string();
                (
                    id.clone(),
                    json!({
                        "id": id,
                        "fileName": path,
                        "fileType": "application/octet-stream",
                        "sha256": "a".repeat(64),
                        "size": 16
                    }),
                )
            })
            .collect();
        serde_json::from_value(json!({
            "manifestVersion": MANIFEST_VERSION,
            "transferId": uuid::Uuid::new_v4(),
            "info": {
                "alias": "Test peer",
                "version": "2.2",
                "fingerprint": "example",
                "protocol": "https",
                "port": 53317
            },
            "files": files
        }))
        .unwrap()
    }

    #[test]
    fn rejects_unsafe_relative_paths_and_conflicting_entries() {
        assert!(
            manifest(&["one/photo.jpg", "two/photo.jpg"])
                .validate()
                .is_ok()
        );
        for paths in [
            vec!["folder/../escape.txt"],
            vec!["folder\\escape.txt"],
            vec!["/absolute"],
            vec!["folder//empty"],
            vec!["folder/CON.txt"],
            vec!["Folder/name", "folder/NAME"],
            vec!["file", "file/child"],
        ] {
            assert!(manifest(&paths).validate().is_err(), "{paths:?}");
        }
    }

    #[test]
    fn rejects_unsupported_versions_and_missing_integrity_metadata() {
        let mut payload = manifest(&["file"]);
        payload.manifest_version += 1;
        assert!(payload.validate().is_err());
        payload.manifest_version = MANIFEST_VERSION;
        payload.transfer_id = uuid::Uuid::nil();
        assert!(payload.validate().is_err());
        payload.transfer_id = uuid::Uuid::new_v4();
        payload.upload.files.get_mut("0").unwrap().sha256 = None;
        assert!(payload.validate().is_err());
    }
}

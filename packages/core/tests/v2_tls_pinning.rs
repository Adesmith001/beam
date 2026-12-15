#![cfg(feature = "http")]

//! Verifies that the client authenticates the peer certificate during the TLS
//! handshake, i.e. before any request data is written.

use bytes::Bytes;
use futures_util::StreamExt;
use localsend::http::client::{ClientError, LsHttpClientV2};
use localsend::http::dto_v2::{PrepareUploadRequestDtoV2, RegisterDtoV2};
use localsend::http::server::common::save::FileUploadTarget;
use localsend::http::server::internal::InternalConfig;
use localsend::http::server::v2::{PrepareUploadDecisionV2, ServerEventV2};
use localsend::http::server::web::{WebConfig, WebMode};
use localsend::http::server::{ServerConfigV2, ServerHandle, TlsConfig, start_with_port};
use localsend::http::state::ClientInfo;
use localsend::model::discovery::ProtocolType;
use localsend::model::transfer::FileDto;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tokio::sync::{Mutex, mpsc, oneshot};
use tokio_stream::wrappers::ReceiverStream;
use tokio_util::sync::CancellationToken;

/// A generated self-signed certificate, as LocalSend peers use them.
struct Identity {
    cert: String,
    private_key: String,
    /// Uppercase-hex SHA-256 of the certificate in DER format.
    fingerprint: String,
}

fn generate_identity() -> Identity {
    let cert = localsend::crypto::cert::generate_self_signed().unwrap();

    Identity {
        cert: cert.certificate_pem,
        private_key: cert.private_key_pem,
        fingerprint: cert.fingerprint,
    }
}

#[tokio::test]
async fn wrong_certificate_does_not_consume_the_single_use_invitation() {
    let server = generate_identity();
    let client = generate_identity();
    let (stop_tx, stop_rx) = oneshot::channel();
    let (internal_tx, _internal_rx) = mpsc::channel(1);
    let (event_tx, _event_rx) = mpsc::channel(1);
    let handle = start_with_port(
        0,
        Some(TlsConfig {
            cert: server.cert.clone(),
            private_key: server.private_key,
        }),
        ClientInfo {
            alias: "Inviting peer".to_string(),
            version: "2.2".to_string(),
            device_model: None,
            device_type: None,
            token: server.fingerprint.clone(),
        },
        Some(InternalConfig {
            show_token: uuid::Uuid::new_v4().to_string(),
            event_tx: internal_tx,
        }),
        Some(ServerConfigV2 {
            pin: None,
            verify_checksums: true,
            event_tx,
        }),
        WebConfig::default(),
        stop_rx,
    )
    .await
    .unwrap();
    let token = handle.issue_invitation().await.unwrap();
    let redeem = |fingerprint| {
        LsHttpClientV2::redeem_invitation(
            &client.private_key,
            &client.cert,
            fingerprint,
            "127.0.0.1",
            handle.port(),
            token,
            std::time::Duration::from_secs(2),
        )
    };
    assert!(
        redeem(client.fingerprint.clone())
            .await
            .unwrap_err()
            .is_unreachable()
    );
    assert_eq!(
        redeem(server.fingerprint.clone()).await.unwrap().alias,
        "Inviting peer"
    );
    assert!(matches!(
        redeem(server.fingerprint).await,
        Err(ClientError::StatusCode(_))
    ));
    let _ = stop_tx.send(());
    handle.wait_stopped().await;
}

struct TestServer {
    port: u16,
    handle: ServerHandle,
    checkpoint_root: tempfile::TempDir,
    /// Requests that reached the application layer.
    prepare_uploads: Arc<Mutex<Vec<String>>>,
    prepared_paths: Arc<Mutex<Vec<String>>>,
    beam_transfer_ids: Arc<Mutex<Vec<Option<uuid::Uuid>>>>,
    upload_transfer_ids: Arc<Mutex<Vec<Option<uuid::Uuid>>>>,
    /// The `sender_fingerprint` of every `PrepareUpload` event.
    sender_fingerprints: Arc<Mutex<Vec<Option<String>>>>,
    /// The claimed fingerprint of every `Register` event.
    registers: Arc<Mutex<Vec<String>>>,
    /// Uploaded file contents, mapped by file ID.
    received: Arc<Mutex<Vec<(String, Vec<u8>)>>>,
    _stop_tx: oneshot::Sender<()>,
}

/// Starts a test server over TLS using the given identity.
async fn start_tls_server(identity: &Identity) -> TestServer {
    start_tls_server_with_web(identity, WebConfig::default()).await
}

/// Starts a test server over TLS, optionally with the web pages enabled
/// (which makes the client certificate optional).
async fn start_tls_server_with_web(identity: &Identity, web: WebConfig) -> TestServer {
    start_tls_server_with_capabilities(identity, web, false, true).await
}

async fn start_tls_server_with_capabilities(
    identity: &Identity,
    web: WebConfig,
    beam: bool,
    verify_checksums: bool,
) -> TestServer {
    start_tls_server_with_checkpoint_root(identity, web, beam, verify_checksums, None).await
}

async fn start_tls_server_with_checkpoint_root(
    identity: &Identity,
    web: WebConfig,
    beam: bool,
    verify_checksums: bool,
    checkpoint_override: Option<PathBuf>,
) -> TestServer {
    let _ = tracing_subscriber::fmt().with_test_writer().try_init();
    let prepare_uploads: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let prepared_paths: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let beam_transfer_ids: Arc<Mutex<Vec<Option<uuid::Uuid>>>> = Arc::new(Mutex::new(Vec::new()));
    let upload_transfer_ids: Arc<Mutex<Vec<Option<uuid::Uuid>>>> = Arc::new(Mutex::new(Vec::new()));
    let sender_fingerprints: Arc<Mutex<Vec<Option<String>>>> = Arc::new(Mutex::new(Vec::new()));
    let registers: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let received: Arc<Mutex<Vec<(String, Vec<u8>)>>> = Arc::new(Mutex::new(Vec::new()));
    let checkpoint_root = tempfile::tempdir().unwrap();
    let checkpoint_path =
        checkpoint_override.unwrap_or_else(|| checkpoint_root.path().to_path_buf());

    let (event_tx, mut event_rx) = mpsc::channel::<ServerEventV2>(16);
    let (internal_tx, _internal_rx) = mpsc::channel(1);

    tokio::spawn({
        let prepare_uploads = prepare_uploads.clone();
        let prepared_paths = prepared_paths.clone();
        let beam_transfer_ids = beam_transfer_ids.clone();
        let upload_transfer_ids = upload_transfer_ids.clone();
        let sender_fingerprints = sender_fingerprints.clone();
        let registers = registers.clone();
        let received = received.clone();
        let checkpoint_path = checkpoint_path.clone();
        async move {
            while let Some(event) = event_rx.recv().await {
                match event {
                    ServerEventV2::Register { info, .. } => {
                        registers.lock().await.push(info.fingerprint);
                    }
                    ServerEventV2::PrepareUpload {
                        beam_transfer_id,
                        sender_fingerprint,
                        files,
                        decision_tx,
                        ..
                    } => {
                        sender_fingerprints.lock().await.push(sender_fingerprint);
                        beam_transfer_ids.lock().await.push(beam_transfer_id);
                        prepare_uploads
                            .lock()
                            .await
                            .extend(files.keys().cloned().collect::<Vec<_>>());
                        prepared_paths
                            .lock()
                            .await
                            .extend(files.values().map(|file| file.file_name.clone()));
                        let _ = decision_tx.send(PrepareUploadDecisionV2::Accept(
                            files.keys().cloned().collect(),
                        ));
                    }
                    ServerEventV2::FileUpload {
                        beam_transfer_id,
                        file_id,
                        file,
                        target_tx,
                        ..
                    } => {
                        upload_transfer_ids.lock().await.push(beam_transfer_id);
                        if file_id == "checkpoint-resume" {
                            let (result_tx, _result_rx) = oneshot::channel();
                            let _ = target_tx.send(FileUploadTarget::CheckpointNewPath {
                                root: checkpoint_path.clone(),
                                destination: checkpoint_path.join("received.bin"),
                                transfer_id: beam_transfer_id.expect("Beam transfer ID"),
                                file_id,
                                result_tx,
                                progress_tx: None,
                            });
                            continue;
                        }
                        let received = received.clone();
                        let (binary_tx, mut binary_rx) = mpsc::channel(16);
                        let (result_tx, result_rx) = oneshot::channel();
                        let _ = target_tx.send(FileUploadTarget::Stream {
                            binary_tx,
                            result_rx,
                        });
                        tokio::spawn(async move {
                            let mut bytes = Vec::new();
                            while let Some(chunk) = binary_rx.recv().await {
                                bytes.extend_from_slice(&chunk);
                            }
                            let complete = bytes.len() as u64 == file.size;
                            received.lock().await.push((file_id, bytes));
                            let _ = result_tx.send(if complete {
                                Ok(())
                            } else {
                                Err("Upload ended before all bytes arrived".to_owned())
                            });
                        });
                    }
                    _ => {}
                }
            }
        }
    });

    let (stop_tx, stop_rx) = oneshot::channel::<()>();

    // Port 0 lets the OS pick a free port, avoiding collisions between tests.
    let handle = start_with_port(
        0,
        Some(TlsConfig {
            cert: identity.cert.clone(),
            private_key: identity.private_key.clone(),
        }),
        ClientInfo {
            alias: "Test Server".to_string(),
            version: "2.2".to_string(),
            device_model: Some("Rust".to_string()),
            device_type: None,
            token: identity.fingerprint.clone(),
        },
        beam.then_some(InternalConfig {
            show_token: uuid::Uuid::new_v4().to_string(),
            event_tx: internal_tx,
        }),
        Some(ServerConfigV2 {
            pin: None,
            verify_checksums,
            event_tx,
        }),
        web,
        stop_rx,
    )
    .await
    .expect("Failed to start server");

    if beam {
        assert!(handle.set_beam_checkpoint_root(checkpoint_path));
    }

    TestServer {
        port: handle.port(),
        handle,
        checkpoint_root,
        prepare_uploads,
        prepared_paths,
        beam_transfer_ids,
        upload_transfer_ids,
        sender_fingerprints,
        registers,
        received,
        _stop_tx: stop_tx,
    }
}

fn client(sender: &Identity, expected_fingerprint: Option<&str>) -> LsHttpClientV2 {
    LsHttpClientV2::try_new(
        &sender.private_key,
        &sender.cert,
        expected_fingerprint.map(|f| f.to_string()),
        None,
    )
    .unwrap()
}

fn sender_info(fingerprint: &str) -> RegisterDtoV2 {
    RegisterDtoV2 {
        alias: "Test Sender".to_string(),
        version: "2.2".to_string(),
        device_model: Some("Rust".to_string()),
        device_type: None,
        fingerprint: fingerprint.to_string(),
        port: 53317,
        protocol: ProtocolType::Https,
        download: false,
    }
}

fn file_dto(id: &str, size: u64) -> FileDto {
    FileDto {
        id: id.to_string(),
        file_name: format!("{id}.bin"),
        size,
        file_type: "application/octet-stream".to_string(),
        sha256: None,
        preview: None,
        metadata: None,
    }
}

fn prepare_upload_request(sender: &Identity, files: &[FileDto]) -> PrepareUploadRequestDtoV2 {
    PrepareUploadRequestDtoV2 {
        info: sender_info(&sender.fingerprint),
        files: files
            .iter()
            .map(|file| (file.id.clone(), file.clone()))
            .collect(),
    }
}

#[tokio::test]
async fn beam_negotiation_requires_integrity_and_falls_back_for_stock_peers() {
    let identity = generate_identity();
    let sender = generate_identity();
    let other_sender = generate_identity();
    for beam in [false, true] {
        let server =
            start_tls_server_with_capabilities(&identity, WebConfig::default(), beam, false).await;
        let pinned = client(&sender, Some(&identity.fingerprint));
        let app_session_id = uuid::Uuid::new_v4();
        pinned.set_beam_transfer_id(app_session_id);
        let mut file = file_dto("file-a", 5);
        file.file_name = "folder/file.bin".to_owned();
        file.sha256 = Some(localsend::crypto::hash::sha256_hex(b"hello"));
        let response = pinned
            .prepare_upload(
                ProtocolType::Https,
                "127.0.0.1",
                server.port,
                None,
                prepare_upload_request(&sender, &[file]),
                None,
                CancellationToken::new(),
            )
            .await
            .unwrap()
            .response
            .unwrap();
        assert_eq!(
            server.beam_transfer_ids.lock().await.as_slice(),
            &[beam.then_some(app_session_id)]
        );
        let token = &response.files["file-a"];
        if beam {
            let other = client(&other_sender, Some(&identity.fingerprint));
            let (result, _) = upload_bytes(
                &other,
                server.port,
                &response.session_id,
                "file-a",
                token,
                b"hello",
            )
            .await;
            assert!(matches!(result, Err(ClientError::StatusCode(error)) if error.status == 403));
        }
        let (result, _) = upload_bytes(
            &pinned,
            server.port,
            &response.session_id,
            "file-a",
            token,
            b"world",
        )
        .await;
        if beam {
            assert!(matches!(result, Err(ClientError::StatusCode(error)) if error.status == 422));
            let (result, _) = upload_bytes(
                &pinned,
                server.port,
                &response.session_id,
                "file-a",
                token,
                b"hello",
            )
            .await;
            result.unwrap();
        } else {
            result.unwrap();
        }
        let expected = beam.then_some(app_session_id);
        let attempts = if beam { 2 } else { 1 };
        assert_eq!(
            server.upload_transfer_ids.lock().await.as_slice(),
            vec![expected; attempts].as_slice()
        );
    }
}

#[tokio::test]
async fn beam_upload_status_reports_only_authenticated_verified_bytes() {
    let receiver = generate_identity();
    let sender = generate_identity();
    let other_sender = generate_identity();
    let server =
        start_tls_server_with_capabilities(&receiver, WebConfig::default(), true, false).await;
    let pinned = client(&sender, Some(&receiver.fingerprint));
    let transfer_id = uuid::Uuid::new_v4();
    pinned.set_beam_transfer_id(transfer_id);
    let bytes = vec![19; localsend::http::beam::checkpoint::CHUNK_SIZE + 3];
    let digest = localsend::crypto::hash::sha256_hex(&bytes);
    let mut file = file_dto("file-a", bytes.len() as u64);
    file.sha256 = Some(digest.clone());
    let response = pinned
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file.clone()]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    let token = &response.files["file-a"];
    let status = pinned
        .upload_status(
            "127.0.0.1",
            server.port,
            &response.session_id,
            "file-a",
            token,
        )
        .await
        .unwrap();
    assert_eq!(status.offset, 0);
    assert_eq!(
        status.prefix_sha256,
        localsend::crypto::hash::sha256_hex(b"")
    );
    assert_eq!(status.size, bytes.len() as u64);
    assert_eq!(
        status.chunk_size,
        localsend::http::beam::checkpoint::CHUNK_SIZE as u64
    );

    let mut checkpoint = localsend::http::beam::checkpoint::Checkpoint::open(
        server.checkpoint_root.path(),
        transfer_id,
        "file-a",
        bytes.len() as u64,
        &digest,
    )
    .unwrap();
    checkpoint
        .accept_replayed_chunk(0, &bytes[..localsend::http::beam::checkpoint::CHUNK_SIZE])
        .unwrap();
    drop(checkpoint);
    let status = pinned
        .upload_status(
            "127.0.0.1",
            server.port,
            &response.session_id,
            "file-a",
            token,
        )
        .await
        .unwrap();
    assert_eq!(
        status.offset,
        localsend::http::beam::checkpoint::CHUNK_SIZE as u64
    );
    assert_eq!(
        status.prefix_sha256,
        localsend::crypto::hash::sha256_hex(
            &bytes[..localsend::http::beam::checkpoint::CHUNK_SIZE]
        )
    );

    assert!(matches!(
        pinned.upload_status("127.0.0.1", server.port, &response.session_id, "file-a", "wrong").await,
        Err(ClientError::StatusCode(error)) if error.status == 403
    ));
    let other = client(&other_sender, Some(&receiver.fingerprint));
    assert!(matches!(
        other.upload_status("127.0.0.1", server.port, &response.session_id, "file-a", token).await,
        Err(ClientError::StatusCode(error)) if error.status == 403
    ));
}

#[tokio::test]
async fn beam_upload_resumes_from_verified_offset_and_publishes_once() {
    let receiver = generate_identity();
    let sender = generate_identity();
    let server =
        start_tls_server_with_capabilities(&receiver, WebConfig::default(), true, false).await;
    let client = client(&sender, Some(&receiver.fingerprint));
    let transfer_id = uuid::Uuid::new_v4();
    client.set_beam_transfer_id(transfer_id);
    let data = vec![37; localsend::http::beam::checkpoint::CHUNK_SIZE + 17];
    let mut file = file_dto("checkpoint-resume", data.len() as u64);
    file.sha256 = Some(localsend::crypto::hash::sha256_hex(&data));
    let response = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file.clone()]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    let token = &response.files["checkpoint-resume"];
    let cutoff = localsend::http::beam::checkpoint::CHUNK_SIZE + 3;
    let (first, _) = upload_bytes(
        &client,
        server.port,
        &response.session_id,
        "checkpoint-resume",
        token,
        &data[..cutoff],
    )
    .await;
    assert!(first.is_err());
    let mut changed_manifest = file.clone();
    changed_manifest.sha256 = Some(localsend::crypto::hash::sha256_hex(b"different"));
    let changed_prepare = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[changed_manifest]),
            None,
            CancellationToken::new(),
        )
        .await;
    assert!(matches!(changed_prepare, Err(ClientError::StatusCode(error)) if error.status == 409));
    let other_sender = generate_identity();
    let other_client = LsHttpClientV2::try_new(
        &other_sender.private_key,
        &other_sender.cert,
        Some(receiver.fingerprint.clone()),
        None,
    )
    .unwrap();
    other_client.set_beam_transfer_id(transfer_id);
    let other_prepare = other_client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&other_sender, &[file.clone()]),
            None,
            CancellationToken::new(),
        )
        .await;
    assert!(matches!(other_prepare, Err(ClientError::StatusCode(error)) if error.status == 409));
    let resumed = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    assert_eq!(resumed.session_id, response.session_id);
    assert_eq!(resumed.files["checkpoint-resume"], *token);
    assert_eq!(server.prepare_uploads.lock().await.len(), 1);
    let status = client
        .upload_status(
            "127.0.0.1",
            server.port,
            &response.session_id,
            "checkpoint-resume",
            token,
        )
        .await
        .unwrap();
    assert_eq!(
        status.offset,
        localsend::http::beam::checkpoint::CHUNK_SIZE as u64
    );
    assert!(!server.checkpoint_root.path().join("received.bin").exists());

    let source = server.checkpoint_root.path().join("source.bin");
    let mut changed = data.clone();
    changed[0] ^= 1;
    std::fs::write(&source, changed).unwrap();
    let transport = localsend::http::client::LsHttpClient::V2(client);
    let changed_result = transport
        .upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            &response.session_id,
            "checkpoint-resume",
            token,
            localsend::model::transfer::FileContent::Path(source.clone()),
            |_| {},
            CancellationToken::new(),
        )
        .await;
    assert!(changed_result.is_err());
    assert!(!server.checkpoint_root.path().join("received.bin").exists());
    std::fs::write(&source, &data).unwrap();
    let progress = Arc::new(AtomicU64::new(0));
    let observed = progress.clone();
    transport
        .upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            &response.session_id,
            "checkpoint-resume",
            token,
            localsend::model::transfer::FileContent::Path(source),
            move |sent| observed.store(sent, Ordering::Relaxed),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(progress.load(Ordering::Relaxed), data.len() as u64);
    assert_eq!(
        std::fs::read(server.checkpoint_root.path().join("received.bin")).unwrap(),
        data
    );
}

#[tokio::test]
async fn beam_upload_resumes_after_receiver_and_sender_restart() {
    let receiver = generate_identity();
    let sender = generate_identity();
    let durable_root = tempfile::tempdir().unwrap();
    let server = start_tls_server_with_checkpoint_root(
        &receiver,
        WebConfig::default(),
        true,
        false,
        Some(durable_root.path().to_path_buf()),
    )
    .await;
    let initial_client = client(&sender, Some(&receiver.fingerprint));
    let transfer_id = uuid::Uuid::new_v4();
    initial_client.set_beam_transfer_id(transfer_id);
    let data = vec![71; localsend::http::beam::checkpoint::CHUNK_SIZE + 23];
    let mut file = file_dto("checkpoint-resume", data.len() as u64);
    file.sha256 = Some(localsend::crypto::hash::sha256_hex(&data));
    let first = initial_client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file.clone()]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    let (partial, _) = upload_bytes(
        &initial_client,
        server.port,
        &first.session_id,
        "checkpoint-resume",
        &first.files["checkpoint-resume"],
        &data[..localsend::http::beam::checkpoint::CHUNK_SIZE + 3],
    )
    .await;
    assert!(partial.is_err());
    assert!(!durable_root.path().join("received.bin").exists());
    drop(server);
    drop(initial_client);

    let restarted = start_tls_server_with_checkpoint_root(
        &receiver,
        WebConfig::default(),
        true,
        false,
        Some(durable_root.path().to_path_buf()),
    )
    .await;
    let restarted_client = client(&sender, Some(&receiver.fingerprint));
    restarted_client.set_beam_transfer_id(transfer_id);
    let prepared = restarted_client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            restarted.port,
            None,
            prepare_upload_request(&sender, &[file]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    let status = restarted_client
        .upload_status(
            "127.0.0.1",
            restarted.port,
            &prepared.session_id,
            "checkpoint-resume",
            &prepared.files["checkpoint-resume"],
        )
        .await
        .unwrap();
    assert_eq!(
        status.offset,
        localsend::http::beam::checkpoint::CHUNK_SIZE as u64
    );
    let source = durable_root.path().join("source.bin");
    std::fs::write(&source, &data).unwrap();
    localsend::http::client::LsHttpClient::V2(restarted_client)
        .upload(
            ProtocolType::Https,
            "127.0.0.1",
            restarted.port,
            None,
            &prepared.session_id,
            "checkpoint-resume",
            &prepared.files["checkpoint-resume"],
            localsend::model::transfer::FileContent::Path(source),
            |_| {},
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(
        std::fs::read(durable_root.path().join("received.bin")).unwrap(),
        data
    );
    assert_eq!(std::fs::read_dir(durable_root.path()).unwrap().count(), 2);
    assert_eq!(restarted.prepare_uploads.lock().await.len(), 1);
}

#[tokio::test]
async fn beam_cancel_stops_an_active_writer_and_removes_its_checkpoint() {
    let receiver = generate_identity();
    let sender = generate_identity();
    let server =
        start_tls_server_with_capabilities(&receiver, WebConfig::default(), true, false).await;
    let uploader = client(&sender, Some(&receiver.fingerprint));
    let transfer_id = uuid::Uuid::new_v4();
    uploader.set_beam_transfer_id(transfer_id);
    let data = vec![61; localsend::http::beam::checkpoint::CHUNK_SIZE + 17];
    let mut file = file_dto("checkpoint-resume", data.len() as u64);
    file.sha256 = Some(localsend::crypto::hash::sha256_hex(&data));
    let response = uploader
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file.clone()]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    let token = response.files["checkpoint-resume"].clone();
    let session_id = response.session_id;
    let (body_tx, body_rx) = mpsc::channel::<Bytes>(2);
    let upload_session = session_id.clone();
    let port = server.port;
    let upload = tokio::spawn(async move {
        let body = localsend::reqwest::Body::wrap_stream(
            ReceiverStream::new(body_rx).map(|chunk| Ok::<Bytes, std::io::Error>(chunk)),
        );
        uploader
            .upload(
                ProtocolType::Https,
                "127.0.0.1",
                port,
                None,
                &upload_session,
                "checkpoint-resume",
                &token,
                body,
                0,
                CancellationToken::new(),
            )
            .await
    });
    body_tx
        .send(Bytes::copy_from_slice(
            &data[..localsend::http::beam::checkpoint::CHUNK_SIZE],
        ))
        .await
        .unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        loop {
            if std::fs::read_dir(server.checkpoint_root.path())
                .unwrap()
                .count()
                >= 2
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let other_sender = generate_identity();
    let other = client(&other_sender, Some(&receiver.fingerprint));
    other
        .cancel(ProtocolType::Https, "127.0.0.1", server.port, &session_id)
        .await
        .unwrap();
    assert!(
        std::fs::read_dir(server.checkpoint_root.path())
            .unwrap()
            .count()
            >= 2
    );
    let canceller = client(&sender, Some(&receiver.fingerprint));
    canceller.set_beam_transfer_id(transfer_id);
    tokio::time::timeout(
        std::time::Duration::from_secs(5),
        canceller.cancel(ProtocolType::Https, "127.0.0.1", server.port, &session_id),
    )
    .await
    .unwrap()
    .unwrap();
    drop(body_tx);
    assert!(upload.await.unwrap().is_err());
    assert_eq!(
        std::fs::read_dir(server.checkpoint_root.path())
            .unwrap()
            .count(),
        0
    );
    assert!(!server.checkpoint_root.path().join("received.bin").exists());
    let retry = canceller
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    let status = canceller
        .upload_status(
            "127.0.0.1",
            server.port,
            &retry.session_id,
            "checkpoint-resume",
            &retry.files["checkpoint-resume"],
        )
        .await
        .unwrap();
    assert_eq!(status.offset, 0);
}

#[tokio::test]
async fn beam_receiver_cancel_clears_a_saved_checkpoint_idempotently() {
    let receiver = generate_identity();
    let sender = generate_identity();
    let server =
        start_tls_server_with_capabilities(&receiver, WebConfig::default(), true, false).await;
    let client = client(&sender, Some(&receiver.fingerprint));
    let transfer_id = uuid::Uuid::new_v4();
    client.set_beam_transfer_id(transfer_id);
    let data = vec![31; localsend::http::beam::checkpoint::CHUNK_SIZE + 9];
    let digest = localsend::crypto::hash::sha256_hex(&data);
    let mut file = file_dto("saved", data.len() as u64);
    file.sha256 = Some(digest.clone());
    let response = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    let mut checkpoint = localsend::http::beam::checkpoint::Checkpoint::open(
        server.checkpoint_root.path(),
        transfer_id,
        "saved",
        data.len() as u64,
        &digest,
    )
    .unwrap();
    checkpoint
        .accept_replayed_chunk(0, &data[..localsend::http::beam::checkpoint::CHUNK_SIZE])
        .unwrap();
    drop(checkpoint);
    assert!(server.handle.cancel_v2_session(&response.session_id).await);
    assert_eq!(
        std::fs::read_dir(server.checkpoint_root.path())
            .unwrap()
            .count(),
        0
    );
    assert!(!server.handle.cancel_v2_session(&response.session_id).await);
}

#[tokio::test]
async fn beam_manifest_streams_mixed_files_and_preserves_relative_paths() {
    let receiver = generate_identity();
    let sender = generate_identity();
    let server =
        start_tls_server_with_capabilities(&receiver, WebConfig::default(), true, false).await;
    let client = client(&sender, Some(&receiver.fingerprint));
    let cases = [
        ("photo", "Pictures/Trip/photo.jpg", b"jpeg bytes".to_vec()),
        ("empty", "Documents/empty.txt", Vec::new()),
        (
            "large",
            "Documents/archive/data.bin",
            (0..4 * 1024 * 1024)
                .map(|index| (index % 251) as u8)
                .collect(),
        ),
    ];
    let files: Vec<FileDto> = cases
        .iter()
        .map(|(id, path, bytes)| {
            let mut file = file_dto(id, bytes.len() as u64);
            file.file_name = (*path).to_owned();
            file.sha256 = Some(localsend::crypto::hash::sha256_hex(bytes));
            file
        })
        .collect();
    let response = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &files),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();

    for (id, _, bytes) in &cases {
        let token = &response.files[*id];
        upload_bytes(&client, server.port, &response.session_id, id, token, bytes)
            .await
            .0
            .unwrap();
    }
    let mut paths = server.prepared_paths.lock().await.clone();
    paths.sort();
    let mut expected_paths: Vec<String> = cases
        .iter()
        .map(|(_, path, _)| (*path).to_owned())
        .collect();
    expected_paths.sort();
    assert_eq!(paths, expected_paths);
    let received = server.received.lock().await;
    for (id, _, bytes) in &cases {
        assert_eq!(
            received
                .iter()
                .find(|(actual_id, _)| actual_id == id)
                .unwrap()
                .1,
            *bytes
        );
    }
}

#[tokio::test]
async fn beam_peer_never_downgrades_an_invalid_manifest() {
    let receiver = generate_identity();
    let sender = generate_identity();
    let server =
        start_tls_server_with_capabilities(&receiver, WebConfig::default(), true, false).await;
    let client = client(&sender, Some(&receiver.fingerprint));
    let mut file = file_dto("missing-hash", 5);
    file.file_name = "folder/file.txt".to_owned();
    let result = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file]),
            None,
            CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Err(ClientError::Other(_))));
    assert!(server.prepare_uploads.lock().await.is_empty());
}

#[tokio::test]
async fn beam_session_retries_a_broken_upload_without_new_consent() {
    let receiver = generate_identity();
    let sender = generate_identity();
    let server =
        start_tls_server_with_capabilities(&receiver, WebConfig::default(), true, false).await;
    let client = client(&sender, Some(&receiver.fingerprint));
    let mut file = file_dto("retry", 5);
    file.sha256 = Some(localsend::crypto::hash::sha256_hex(b"hello"));
    let response = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &[file]),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap()
        .response
        .unwrap();
    let token = &response.files["retry"];
    let (first, _) = upload_bytes(
        &client,
        server.port,
        &response.session_id,
        "retry",
        token,
        b"he",
    )
    .await;
    assert!(first.is_err());
    let (second, _) = upload_bytes(
        &client,
        server.port,
        &response.session_id,
        "retry",
        token,
        b"hello",
    )
    .await;
    second.unwrap();
    assert_eq!(server.received.lock().await.last().unwrap().1, b"hello");
}

/// Uploads `bytes` and returns how many bytes were actually read from the
/// source stream, so a test can assert that nothing left the machine.
async fn upload_bytes(
    client: &LsHttpClientV2,
    port: u16,
    session_id: &str,
    file_id: &str,
    token: &str,
    bytes: &[u8],
) -> (Result<(), ClientError>, u64) {
    let (tx, rx) = mpsc::channel::<Bytes>(4);
    let chunks: Vec<Vec<u8>> = bytes.chunks(1024).map(|chunk| chunk.to_vec()).collect();
    tokio::spawn(async move {
        for chunk in chunks {
            if tx.send(Bytes::from(chunk)).await.is_err() {
                break;
            }
        }
    });

    let sent = Arc::new(AtomicU64::new(0));
    let progress = sent.clone();
    let body =
        localsend::reqwest::Body::wrap_stream(ReceiverStream::new(rx).map(move |chunk: Bytes| {
            progress.fetch_add(chunk.len() as u64, Ordering::Relaxed);
            Ok::<Bytes, std::io::Error>(chunk)
        }));

    let result = client
        .upload(
            ProtocolType::Https,
            "127.0.0.1",
            port,
            None,
            session_id,
            file_id,
            token,
            body,
            0,
            CancellationToken::new(),
        )
        .await;

    (result, sent.load(Ordering::Relaxed))
}

/// The happy path: the pinned fingerprint matches, so the transfer works.
/// This also covers that mTLS still functions with the hand-built TLS config.
#[tokio::test]
async fn test_transfer_with_matching_fingerprint() {
    let server_identity = generate_identity();
    let sender = generate_identity();
    let server = start_tls_server(&server_identity).await;
    let client = client(&sender, Some(&server_identity.fingerprint));

    let content = b"hello localsend".repeat(100);
    let files = vec![file_dto("file-1", content.len() as u64)];

    let result = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &files),
            None,
            CancellationToken::new(),
        )
        .await
        .expect("prepare-upload should succeed");

    let response = result.response.expect("expected a session");
    let token = response.files.get("file-1").unwrap();

    let (upload_result, sent) = upload_bytes(
        &client,
        server.port,
        &response.session_id,
        "file-1",
        token,
        &content,
    )
    .await;

    upload_result.expect("upload should succeed");
    assert_eq!(sent, content.len() as u64);

    let received = server.received.lock().await;
    assert_eq!(received.len(), 1);
    assert_eq!(received[0].1, content);

    // The sender is identified by its client certificate.
    assert_eq!(
        *server.sender_fingerprints.lock().await,
        vec![Some(sender.fingerprint.clone())]
    );
}

/// The peer presents a valid self-signed certificate, but not the one that was
/// discovered. The handshake must fail, and the request must never reach the
/// application layer of the impostor.
#[tokio::test]
async fn test_prepare_upload_rejected_on_fingerprint_mismatch() {
    let server_identity = generate_identity();
    let sender = generate_identity();
    let server = start_tls_server(&server_identity).await;

    // Pin some other device, e.g. the one the user actually picked.
    let expected = generate_identity();
    let client = client(&sender, Some(&expected.fingerprint));

    let files = vec![file_dto("file-1", 10)];
    let result = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&sender, &files),
            None,
            CancellationToken::new(),
        )
        .await;

    // A transport error, not a status code: the peer never got to answer.
    assert!(
        matches!(result, Err(ClientError::Reqwest(_))),
        "expected the handshake to fail, got {:?}",
        result.err()
    );

    // The decisive assertion: the request body never reached the peer.
    assert!(
        server.prepare_uploads.lock().await.is_empty(),
        "the impostor must not receive the file metadata"
    );
}

/// The file content must not be streamed to a peer that fails the pin check.
#[tokio::test]
async fn test_upload_body_not_sent_on_fingerprint_mismatch() {
    let server_identity = generate_identity();
    let sender = generate_identity();
    let server = start_tls_server(&server_identity).await;

    let expected = generate_identity();
    let client = client(&sender, Some(&expected.fingerprint));

    let content = b"secret".repeat(10_000);
    let (result, sent) = upload_bytes(
        &client,
        server.port,
        "some-session",
        "file-1",
        "some-token",
        &content,
    )
    .await;

    assert!(
        matches!(result, Err(ClientError::Reqwest(_))),
        "expected the handshake to fail, got {:?}",
        result.err()
    );
    assert_eq!(sent, 0, "no file content may be read or sent");
    assert!(server.received.lock().await.is_empty());
}

/// Without the web pages, the client certificate stays mandatory: a client
/// without one (e.g. a browser) must fail the handshake.
#[tokio::test]
async fn test_client_without_cert_rejected() {
    let server_identity = generate_identity();
    let server = start_tls_server(&server_identity).await;
    let client = LsHttpClientV2::try_new_without_cert().unwrap();

    let result = client
        .info(ProtocolType::Https, "127.0.0.1", server.port)
        .await;

    assert!(
        matches!(result, Err(ClientError::Reqwest(_))),
        "expected the handshake to fail, got {:?}",
        result.err()
    );
}

/// With the web pages served, the client certificate is optional so that
/// browsers can connect; a presented certificate is still verified (mTLS
/// clients keep working).
#[tokio::test]
async fn test_client_without_cert_allowed_in_web_mode() {
    let server_identity = generate_identity();
    let sender = generate_identity();
    let server = start_tls_server_with_web(
        &server_identity,
        WebConfig {
            mode: WebMode::Upload,
            ..WebConfig::default()
        },
    )
    .await;

    // A browser-like client: no client certificate, self-signed server cert accepted.
    let browser = localsend::reqwest::Client::builder()
        .use_rustls_tls()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();
    let response = browser
        .get(format!("https://127.0.0.1:{}/", server.port))
        .send()
        .await
        .expect("browser without client certificate should be able to connect");
    assert_eq!(response.status().as_u16(), 200);
    assert!(response.text().await.unwrap().contains("prepare-upload"));

    // A LocalSend peer still authenticates with its certificate.
    let client = client(&sender, Some(&server_identity.fingerprint));
    let response = client
        .register(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            sender_info(&sender.fingerprint),
        )
        .await
        .expect("register with client certificate should succeed");
    assert!(response.public_key.is_some());
}

/// Discovery has no fingerprint to pin yet, so any valid certificate is
/// accepted and the public key is read from the response.
#[tokio::test]
async fn test_register_without_pin_returns_public_key() {
    let server_identity = generate_identity();
    let sender = generate_identity();
    let server = start_tls_server(&server_identity).await;
    let client = client(&sender, None);

    let response = client
        .register(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            sender_info(&sender.fingerprint),
        )
        .await
        .expect("register should succeed");

    assert!(response.public_key.is_some());
    assert_eq!(response.body.fingerprint, server_identity.fingerprint);
}

/// A browser-like client without a client certificate while the web pages are
/// served. It must not be able to pass itself off as a known device by
/// claiming that device's fingerprint (GHSA-hxmj-fjxh-v795).
#[tokio::test]
async fn test_client_without_cert_cannot_claim_fingerprint() {
    let server_identity = generate_identity();
    let favorite = generate_identity();
    let server = start_tls_server_with_web(
        &server_identity,
        WebConfig {
            mode: WebMode::Upload,
            ..WebConfig::default()
        },
    )
    .await;

    let attacker = localsend::reqwest::Client::builder()
        .use_rustls_tls()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();
    let base = format!("https://127.0.0.1:{}/api/localsend/v2", server.port);

    // A register claiming the favorite's fingerprint is answered, but ignored.
    let response = attacker
        .post(format!("{base}/register"))
        .body(serde_json::to_string(&sender_info(&favorite.fingerprint)).unwrap())
        .send()
        .await
        .unwrap();
    assert_eq!(response.status().as_u16(), 200);

    // Register events are delivered in order: once the authenticated one
    // arrives, the anonymous one would have arrived before it.
    let peer = generate_identity();
    client(&peer, Some(&server_identity.fingerprint))
        .register(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            sender_info(&peer.fingerprint),
        )
        .await
        .expect("register with client certificate should succeed");
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        while server.registers.lock().await.is_empty() {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the authenticated register should arrive");
    assert_eq!(
        *server.registers.lock().await,
        vec![peer.fingerprint.clone()]
    );

    // A prepare-upload still reaches the application (browsers upload this
    // way), but as an anonymous sender, not as the claimed favorite.
    let files = vec![file_dto("file-1", 10)];
    let response = attacker
        .post(format!("{base}/prepare-upload"))
        .body(serde_json::to_string(&prepare_upload_request(&favorite, &files)).unwrap())
        .send()
        .await
        .unwrap();
    assert_eq!(response.status().as_u16(), 200);
    assert_eq!(*server.sender_fingerprints.lock().await, vec![None]);
}

/// A sender with a valid client certificate that claims another device's
/// fingerprint in its payload: the claim is disproven by the certificate, so
/// the request is rejected instead of passing `info` on as that device.
#[tokio::test]
async fn test_prepare_upload_rejected_when_claim_disagrees_with_cert() {
    let server_identity = generate_identity();
    let sender = generate_identity();
    let impersonated = generate_identity();
    let server = start_tls_server(&server_identity).await;
    let client = client(&sender, Some(&server_identity.fingerprint));

    let files = vec![file_dto("file-1", 10)];
    let result = client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            prepare_upload_request(&impersonated, &files),
            None,
            CancellationToken::new(),
        )
        .await;

    match result {
        Err(ClientError::StatusCode(err)) => assert_eq!(err.status, 403),
        Err(err) => panic!("expected 403, got {err:?}"),
        Ok(_) => panic!("expected 403, got success"),
    }
    assert!(server.prepare_uploads.lock().await.is_empty());

    // The claim is compared case-insensitively.
    let mut request = prepare_upload_request(&sender, &files);
    request.info.fingerprint = sender.fingerprint.to_lowercase();
    client
        .prepare_upload(
            ProtocolType::Https,
            "127.0.0.1",
            server.port,
            None,
            request,
            None,
            CancellationToken::new(),
        )
        .await
        .expect("a lowercase claim of the own fingerprint should be accepted");
}

use crate::http::beam::checkpoint::{Checkpoint, CHUNK_SIZE};
use crate::http::beam::UploadStatus;
use crate::http::dto_v2::{
    InfoResponseDtoV2, PrepareUploadRequestDtoV2, PrepareUploadResponseDtoV2, RegisterDtoV2,
    RegisterResponseDtoV2,
};
use crate::http::server::common::collect_to_json::{
    CollectToJson, PREPARE_UPLOAD_BODY_LIMIT, SMALL_JSON_BODY_LIMIT,
};
use crate::http::server::common::error::AppError;
use crate::http::server::common::pin::check_pin;
use crate::http::server::common::query::parse_query;
use crate::http::server::common::response::{empty_body, BoxedBody, JsonResponse};
use crate::http::server::common::save::{FileTimestamps, FileUploadTarget, SaveResult};
use crate::http::server::common::session::{
    FileStatusV2, PendingSessionV2, SessionFileV2, SessionStateV2, UploadSessionV2,
};
use crate::http::server::PeerIp;
use crate::http::server::{common, AppState, RequestClientInfo, V2State};
use crate::model::discovery::PROTOCOL_VERSION_V2;
use crate::model::transfer::FileDto;
use crate::util::filename;
use hyper::body::Incoming;
use hyper::{Request, Response, StatusCode};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

/// Events emitted by the v2 HTTP server that must be handled by the application.
#[derive(Debug)]
pub enum ServerEventV2 {
    /// A device registered itself via `POST /api/localsend/v2/register`.
    ///
    /// On TLS, this event is only emitted when `info.fingerprint` matches the
    /// SHA-256 fingerprint of the client certificate verified during the mTLS
    /// handshake, so the fingerprint cannot be spoofed. Clients without a
    /// certificate are ignored.
    Register {
        /// The IP address of the remote device.
        ip: PeerIp,

        /// The device information sent by the remote device.
        info: RegisterDtoV2,
    },

    /// A sender requests to upload files via `POST /api/localsend/v2/prepare-upload`.
    ///
    /// The application must answer on `decision_tx`.
    /// Dropping `decision_tx` results in a 500 response.
    PrepareUpload {
        /// The session ID the upload session will have when the request is
        /// accepted. Pre-generated so the application can track the session
        /// consistently from the start.
        session_id: String,
        /// Stable Beam send-session ID, absent for stock LocalSend requests.
        beam_transfer_id: Option<uuid::Uuid>,

        /// The IP address of the sender.
        ip: PeerIp,

        /// The device information of the sender.
        ///
        /// On TLS with a client certificate, `info.fingerprint` matches
        /// `sender_fingerprint` (up to case): the request is rejected
        /// otherwise. Without one, `info` is self-reported.
        info: RegisterDtoV2,

        /// The fingerprint identifying the sender. Use this instead of
        /// `info.fingerprint`, which is self-reported.
        ///
        /// On TLS, the SHA-256 fingerprint (uppercase hex) of the sender's
        /// client certificate verified during the mTLS handshake, so it cannot
        /// be spoofed. Without TLS, the self-reported `info.fingerprint`.
        ///
        /// `None` when the sender presented no client certificate on TLS (e.g. a
        /// browser while the web pages are served): the sender is anonymous and
        /// must not be treated as a known device.
        sender_fingerprint: Option<String>,

        /// The offered files, mapped by file ID.
        files: HashMap<String, FileDto>,

        /// Channel to send the decision (accept all, a subset, or decline).
        decision_tx: oneshot::Sender<PrepareUploadDecisionV2>,
    },

    /// An accepted file is being uploaded via `POST /api/localsend/v2/upload`.
    ///
    /// The application must answer on `target_tx` with where the file content
    /// should go (a stream to consume itself, a path, or a file descriptor).
    /// Dropping `target_tx` results in a 500 response.
    FileUpload {
        /// The session ID of the upload session.
        session_id: String,

        /// Stable Beam transfer ID, absent for standard LocalSend uploads.
        beam_transfer_id: Option<uuid::Uuid>,

        /// The ID of the file being uploaded.
        file_id: String,

        /// The metadata of the file being uploaded.
        file: FileDto,

        /// Channel to send the target the file content should be written to.
        target_tx: oneshot::Sender<FileUploadTarget>,
    },

    /// An upload session ended.
    SessionEnd {
        /// The session ID of the ended session.
        session_id: String,

        /// Why the session ended.
        reason: SessionEndReasonV2,
    },

    /// A prepare-upload request was aborted before a session was created,
    /// e.g. the sender disconnected while the application was still deciding.
    /// The `decision_tx` of the [ServerEventV2::PrepareUpload] with the same
    /// session ID is dead; answering it has no effect.
    PrepareUploadAborted {
        /// The session ID of the aborted prepare-upload request.
        session_id: String,
    },

    /// `POST /api/localsend/v2/cancel` was received for a session this server
    /// does not manage. This happens when the remote device cancels a transfer
    /// that this application is currently *sending* to it: the session ID is
    /// the one issued by the remote device during prepare-upload.
    ///
    /// The application must verify that `ip` matches the target of the
    /// send session before cancelling it.
    CancelReceived {
        /// The IP address of the remote device requesting the cancellation.
        ip: PeerIp,

        /// The session ID as known by the remote device.
        session_id: String,
    },

    /// The listening socket failed permanently, e.g. because the OS
    /// invalidated it while the application was suspended (iOS reclaims the
    /// sockets of suspended apps). The server has stopped itself; the
    /// application must restart it to become reachable again.
    ListenerFailed {
        /// Description of the failure.
        error: String,
    },
}

/// The application's decision for a prepare-upload request.
#[derive(Debug)]
pub enum PrepareUploadDecisionV2 {
    /// Accept the given file IDs (a subset of the offered files).
    /// An empty set responds with 204 (no file transfer needed).
    Accept(HashSet<String>),

    /// Decline the request (403).
    Decline,
}

/// Why an upload session ended.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SessionEndReasonV2 {
    /// All accepted files reached a final state (finished or failed).
    Finished,

    /// The sender cancelled the session via `POST /api/localsend/v2/cancel`.
    Cancelled,
}

pub(crate) async fn register(
    body: Incoming,
    state: AppState,
    client_info: RequestClientInfo,
) -> Result<JsonResponse<RegisterResponseDtoV2>, AppError> {
    let payload = body
        .collect_to_json::<RegisterDtoV2>(SMALL_JSON_BODY_LIMIT)
        .await?;

    // On TLS, only trust registrations whose claimed fingerprint is proven
    // by the client certificate of the mTLS handshake.
    let fingerprint_valid = match client_info.sender_fingerprint(&payload.fingerprint) {
        Some(fingerprint) => payload.fingerprint.eq_ignore_ascii_case(&fingerprint),
        None => false,
    };

    if let Some(v2) = &state.v2 {
        if fingerprint_valid {
            // Not awaited: registrations arrive in bursts (every device on the
            // network answers an announcement, and a peer scanning its subnet
            // registers with everyone), so the channel fills up easily. Waiting
            // would block this request handler — and every later one — until
            // the application catches up, which is what makes the device stop
            // answering `register` altogether.
            //
            // The event carries no responder, and peers repeat their
            // announcement, so a dropped registration is recoverable.
            if let Err(err) = v2.event_tx.try_send(ServerEventV2::Register {
                ip: client_info.ip,
                info: payload,
            }) {
                tracing::debug!("Dropped a register event: {err}");
            }
        } else {
            tracing::warn!(
                "Ignoring register from {}: claimed fingerprint is not proven by a client certificate",
                client_info.ip
            );
        }
    }

    let info = state.info.lock().await.clone();
    let download = state.web.share.download().is_some();

    Ok(JsonResponse {
        status: StatusCode::OK,
        body: RegisterResponseDtoV2 {
            alias: info.alias,
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: info.device_model,
            device_type: info.device_type,
            fingerprint: info.token,
            download,
        },
    })
}

pub(crate) async fn info(state: AppState) -> Result<JsonResponse<InfoResponseDtoV2>, AppError> {
    let info = state.info.lock().await.clone();
    let download = state.web.share.download().is_some();

    Ok(JsonResponse {
        status: StatusCode::OK,
        body: InfoResponseDtoV2 {
            alias: info.alias,
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: info.device_model,
            device_type: info.device_type,
            fingerprint: info.token,
            download,
        },
    })
}

pub(crate) async fn prepare_upload(
    req: Request<Incoming>,
    state: AppState,
    client_info: RequestClientInfo,
    use_beam_manifest: bool,
) -> Result<Response<BoxedBody>, AppError> {
    if client_info.cert.is_none() && state.web.share.upload_expired() {
        return Err(AppError::Status(StatusCode::FORBIDDEN));
    }
    let v2 = require_v2(&state)?;
    let query = parse_query(req.uri().query());

    check_pin(
        v2.pin.as_deref(),
        &v2.pin_attempts,
        &query,
        client_info.ip.ip,
    )
    .await?;

    let beam_sender_cert = if use_beam_manifest {
        Some(
            client_info
                .cert
                .clone()
                .ok_or(AppError::Status(StatusCode::FORBIDDEN))?,
        )
    } else {
        None
    };
    let (mut payload, beam_transfer_id) = if use_beam_manifest {
        let manifest = req
            .into_body()
            .collect_to_json::<crate::http::beam::Manifest>(PREPARE_UPLOAD_BODY_LIMIT)
            .await?;
        manifest
            .validate()
            .map_err(|message| AppError::BadRequest(message.to_owned()))?;
        (manifest.upload, Some(manifest.transfer_id))
    } else {
        (
            req.into_body()
                .collect_to_json::<PrepareUploadRequestDtoV2>(PREPARE_UPLOAD_BODY_LIMIT)
                .await?,
            None,
        )
    };

    if payload.files.is_empty() {
        return Err(AppError::BadRequest("No files provided".to_string()));
    }

    // Senders on macOS send NFD names (e.g. Korean as separate jamo). Normalize
    // once here so every consumer (UI, history, save path) sees NFC.
    for file in payload.files.values_mut() {
        file.file_name = filename::normalize(&file.file_name);
    }
    let beam_manifest_digest = if beam_transfer_id.is_some() {
        let ordered: std::collections::BTreeMap<_, _> = payload.files.iter().collect();
        Some(crate::crypto::hash::sha256_hex(
            &serde_json::to_vec(&ordered)
                .map_err(|_| AppError::Status(StatusCode::INTERNAL_SERVER_ERROR))?,
        ))
    } else {
        None
    };

    // Like `register`: a sender with a client certificate must claim the
    // fingerprint of that certificate, so that `info` cannot pass itself off
    // as another device. Plain HTTP and anonymous senders have nothing to
    // check the claim against.
    let sender_fingerprint = client_info.sender_fingerprint(&payload.info.fingerprint);
    if sender_fingerprint
        .as_deref()
        .is_some_and(|fingerprint| !payload.info.fingerprint.eq_ignore_ascii_case(fingerprint))
    {
        return Err(AppError::Message(
            StatusCode::FORBIDDEN,
            "Fingerprint does not match the client certificate".to_string(),
        ));
    }

    let session_id = Uuid::new_v4().to_string();
    let cancelled = CancellationToken::new();

    // Claim the single session slot.
    {
        let mut slot = v2.session.lock().await;
        if let Some(SessionStateV2::Active(session)) = slot.as_mut() {
            if beam_transfer_id.is_some()
                && session.beam_transfer_id == beam_transfer_id
                && session.beam_sender_cert == beam_sender_cert
                && session.beam_manifest_digest == beam_manifest_digest
                && !session.cancel.is_cancelled()
                && session
                    .files
                    .values()
                    .all(|file| file.status != FileStatusV2::InProgress)
            {
                session.sender_ip = client_info.ip;
                return Ok(JsonResponse {
                    status: StatusCode::OK,
                    body: PrepareUploadResponseDtoV2 {
                        session_id: session.session_id.clone(),
                        files: session
                            .files
                            .iter()
                            .filter(|(_, file)| file.status == FileStatusV2::Pending)
                            .map(|(id, file)| (id.clone(), file.token.clone()))
                            .collect(),
                    },
                }
                .into_response());
            }
        }
        if slot.is_some() {
            return Err(AppError::Message(
                StatusCode::CONFLICT,
                "Blocked by another session".to_string(),
            ));
        }
        *slot = Some(SessionStateV2::Pending(PendingSessionV2 {
            session_id: session_id.clone(),
            sender_ip: client_info.ip,
            beam_sender_cert: beam_sender_cert.clone(),
            cancel: cancelled.clone(),
        }));
    }

    // Frees the slot again if this request is aborted before a session is created.
    let mut pending_guard = PendingSessionGuard::new(v2.clone(), session_id.clone());

    let (decision_tx, decision_rx) = oneshot::channel();
    let event = ServerEventV2::PrepareUpload {
        session_id: session_id.clone(),
        beam_transfer_id,
        ip: client_info.ip,
        info: payload.info,
        sender_fingerprint,
        files: payload.files.clone(),
        decision_tx,
    };
    if v2.event_tx.send(event).await.is_err() {
        return Err(AppError::Status(StatusCode::INTERNAL_SERVER_ERROR));
    }

    // The sender may cancel the request while the application is deciding.
    // Returning with the guard still armed frees the slot and emits
    // [ServerEventV2::PrepareUploadAborted], like a dropped connection.
    let decision = tokio::select! {
        decision = decision_rx => {
            decision.map_err(|_| AppError::Status(StatusCode::INTERNAL_SERVER_ERROR))?
        }
        _ = cancelled.cancelled() => {
            return Err(AppError::Message(
                StatusCode::FORBIDDEN,
                "Cancelled by sender".to_string(),
            ));
        }
    };

    let accepted_ids = match decision {
        PrepareUploadDecisionV2::Decline => {
            pending_guard.clear().await;
            return Err(AppError::Message(
                StatusCode::FORBIDDEN,
                "Rejected".to_string(),
            ));
        }
        PrepareUploadDecisionV2::Accept(ids) => ids,
    };

    let files: HashMap<String, SessionFileV2> = payload
        .files
        .into_iter()
        .filter(|(id, _)| accepted_ids.contains(id))
        .map(|(id, dto)| {
            let file = SessionFileV2 {
                dto,
                token: Uuid::new_v4().to_string(),
                status: FileStatusV2::Pending,
                attempts: 0,
            };
            (id, file)
        })
        .collect();

    if files.is_empty() {
        // Nothing to transfer.
        pending_guard.clear().await;
        let mut res = Response::new(empty_body());
        *res.status_mut() = StatusCode::NO_CONTENT;
        return Ok(res);
    }

    let tokens: HashMap<String, String> = files
        .iter()
        .map(|(id, file)| (id.clone(), file.token.clone()))
        .collect();

    {
        let mut slot = v2.session.lock().await;
        *slot = Some(SessionStateV2::Active(UploadSessionV2 {
            session_id: session_id.clone(),
            beam_transfer_id,
            beam_manifest_digest,
            cancel: CancellationToken::new(),
            sender_ip: client_info.ip,
            beam_sender_cert,
            files,
        }));
    }
    pending_guard.disarm();

    tracing::info!("Upload session created: {session_id}, Beam transfer: {beam_transfer_id:?}");

    Ok(JsonResponse {
        status: StatusCode::OK,
        body: PrepareUploadResponseDtoV2 {
            session_id,
            files: tokens,
        },
    }
    .into_response())
}

pub(crate) async fn upload(
    req: Request<Incoming>,
    state: AppState,
    client_info: RequestClientInfo,
) -> Result<Response<BoxedBody>, AppError> {
    if client_info.cert.is_none() && state.web.share.upload_expired() {
        return Err(AppError::Status(StatusCode::FORBIDDEN));
    }
    let v2 = require_v2(&state)?;
    let query = parse_query(req.uri().query());

    let (Some(session_id), Some(file_id), Some(token)) = (
        query.get("sessionId"),
        query.get("fileId"),
        query.get("token"),
    ) else {
        return Err(AppError::Message(
            StatusCode::BAD_REQUEST,
            "Missing parameters".to_string(),
        ));
    };
    let resume_offset = query
        .get("offset")
        .map(|value| value.parse::<u64>())
        .transpose()
        .map_err(|_| AppError::BadRequest("Invalid upload offset".to_owned()))?
        .unwrap_or(0);

    // Validate the request and mark the file as in progress.
    let (file_dto, verify_checksums, beam_transfer_id, session_cancel) = {
        let mut slot = v2.session.lock().await;
        let Some(SessionStateV2::Active(session)) = slot.as_mut() else {
            return Err(invalid_token_error());
        };
        if session.session_id != *session_id
            || session.sender_ip != client_info.ip
            || !client_info.matches_beam_certificate(session.beam_sender_cert.as_deref())
            || session.cancel.is_cancelled()
        {
            return Err(invalid_token_error());
        }
        tracing::debug!(beam_transfer_id = ?session.beam_transfer_id, file_id, "Upload authorized");
        let Some(file) = session.files.get_mut(file_id) else {
            return Err(invalid_token_error());
        };
        if file.token != *token || file.status != FileStatusV2::Pending {
            return Err(invalid_token_error());
        }
        file.status = FileStatusV2::InProgress;
        file.attempts = file.attempts.saturating_add(1);
        (
            file.dto.clone(),
            v2.verify_checksums || session.beam_sender_cert.is_some(),
            session.beam_transfer_id,
            session.cancel.clone(),
        )
    };

    // Marks the file as failed if this request is aborted mid-transfer.
    let mut upload_guard = UploadGuard::new(v2.clone(), session_id.clone(), file_id.clone());

    let file_size = file_dto.size;
    if resume_offset > file_size || (resume_offset != 0 && beam_transfer_id.is_none()) {
        upload_guard.finish(SaveResult::Failed).await;
        return Err(AppError::BadRequest("Invalid upload offset".to_owned()));
    }
    let expected_sha256 = match verify_checksums {
        true => file_dto.sha256.clone(),
        false => None,
    };
    let timestamps = match &file_dto.metadata {
        Some(metadata) => FileTimestamps {
            modified: metadata.modified_time(),
            accessed: metadata.accessed_time(),
        },
        None => FileTimestamps::default(),
    };
    let (target_tx, target_rx) = oneshot::channel::<FileUploadTarget>();

    let event = ServerEventV2::FileUpload {
        session_id: session_id.clone(),
        beam_transfer_id,
        file_id: file_id.clone(),
        file: file_dto,
        target_tx,
    };
    if v2.event_tx.send(event).await.is_err() {
        upload_guard.finish(SaveResult::Failed).await;
        return Err(AppError::Status(StatusCode::INTERNAL_SERVER_ERROR));
    }

    let target = tokio::select! {
        biased;
        _ = session_cancel.cancelled() => None,
        result = target_rx => result.ok(),
    };
    let Some(target) = target else {
        upload_guard.finish(SaveResult::Failed).await;
        return Err(AppError::Status(StatusCode::INTERNAL_SERVER_ERROR));
    };

    let result = common::save::save_req_to_target(
        req,
        target,
        file_size,
        expected_sha256.as_deref(),
        timestamps,
        resume_offset,
        session_cancel,
    )
    .await;

    upload_guard.finish(result).await;

    match result {
        SaveResult::Success => Ok(Response::new(empty_body())),
        SaveResult::Failed => Err(AppError::Status(StatusCode::INTERNAL_SERVER_ERROR)),
        SaveResult::HashMismatch => Err(AppError::Message(
            StatusCode::UNPROCESSABLE_ENTITY,
            "Checksum mismatch".to_string(),
        )),
    }
}

/// Returns only progress verified on disk for the active authenticated Beam
/// file. A new prepare request after a restart grants a fresh session token;
/// the stable manifest transfer ID locates the same checkpoint.
pub(crate) async fn upload_status(
    req: Request<Incoming>,
    state: AppState,
    client_info: RequestClientInfo,
) -> Result<JsonResponse<UploadStatus>, AppError> {
    let v2 = require_v2(&state)?;
    let query = parse_query(req.uri().query());
    let (Some(session_id), Some(file_id), Some(token)) = (
        query.get("sessionId"),
        query.get("fileId"),
        query.get("token"),
    ) else {
        return Err(AppError::BadRequest("Missing parameters".to_owned()));
    };
    let (transfer_id, size, digest) = {
        let slot = v2.session.lock().await;
        let Some(SessionStateV2::Active(session)) = slot.as_ref() else {
            return Err(invalid_token_error());
        };
        if session.session_id != *session_id
            || session.sender_ip != client_info.ip
            || !client_info.matches_beam_certificate(session.beam_sender_cert.as_deref())
            || session.cancel.is_cancelled()
        {
            return Err(invalid_token_error());
        }
        let Some(transfer_id) = session.beam_transfer_id else {
            return Err(invalid_token_error());
        };
        let Some(file) = session.files.get(file_id) else {
            return Err(invalid_token_error());
        };
        if file.token != *token {
            return Err(invalid_token_error());
        }
        if file.status != FileStatusV2::Pending {
            return Err(AppError::Status(StatusCode::CONFLICT));
        }
        let digest = file
            .dto
            .sha256
            .clone()
            .ok_or(AppError::Status(StatusCode::INTERNAL_SERVER_ERROR))?;
        (transfer_id, file.dto.size, digest)
    };
    let root = v2
        .beam_checkpoint_root
        .get()
        .cloned()
        .ok_or(AppError::Status(StatusCode::NOT_FOUND))?;
    let file_id = file_id.clone();
    let (offset, prefix_sha256) = tokio::task::spawn_blocking(move || {
        Checkpoint::open(&root, transfer_id, &file_id, size, &digest).and_then(|mut checkpoint| {
            Ok((
                checkpoint.verified_offset(),
                checkpoint.verified_prefix_sha256()?,
            ))
        })
    })
    .await
    .map_err(|_| AppError::Status(StatusCode::INTERNAL_SERVER_ERROR))?
    .map_err(|error| {
        tracing::warn!("Beam upload checkpoint is unavailable: {error:#}");
        AppError::Status(StatusCode::CONFLICT)
    })?;
    Ok(JsonResponse {
        status: StatusCode::OK,
        body: UploadStatus {
            offset,
            size,
            chunk_size: CHUNK_SIZE as u64,
            prefix_sha256,
        },
    })
}

pub(crate) async fn cancel(
    req: Request<Incoming>,
    state: AppState,
    client_info: RequestClientInfo,
) -> Result<Response<BoxedBody>, AppError> {
    let v2 = require_v2(&state)?;
    let query = parse_query(req.uri().query());
    let session_id = query.get("sessionId");

    // A pending prepare-upload request: the sender does not know the session
    // ID yet (it is part of the response), so a cancel from the pending
    // sender's address is accepted without one.
    let pending_cancelled = {
        let slot = v2.session.lock().await;
        match slot.as_ref() {
            Some(SessionStateV2::Pending(pending))
                if pending.sender_ip == client_info.ip
                    && client_info
                        .matches_beam_certificate(pending.beam_sender_cert.as_deref())
                    && session_id.is_none_or(|id| *id == pending.session_id) =>
            {
                tracing::info!(
                    "Pending upload session cancelled by sender: {}",
                    pending.session_id
                );
                // The waiting prepare-upload handler frees the slot and
                // notifies the application.
                pending.cancel.cancel();
                true
            }
            _ => false,
        }
    };

    if pending_cancelled {
        return Ok(Response::new(empty_body()));
    }

    if let Some(session_id) = session_id {
        let cancelled = cancel_active_session(&v2, session_id, Some(&client_info)).await;

        if cancelled {
            tracing::info!("Upload session cancelled by sender: {session_id}");
            let _ = v2
                .event_tx
                .send(ServerEventV2::SessionEnd {
                    session_id: session_id.clone(),
                    reason: SessionEndReasonV2::Cancelled,
                })
                .await;
        } else {
            let active_match = {
                let slot = v2.session.lock().await;
                match slot.as_ref() {
                    Some(SessionStateV2::Active(session)) if session.session_id == *session_id => {
                        Some(
                            session.sender_ip == client_info.ip
                                && client_info
                                    .matches_beam_certificate(session.beam_sender_cert.as_deref()),
                        )
                    }
                    _ => None,
                }
            };
            if let Some(authorized) = active_match {
                return if authorized {
                    Ok(Response::new(empty_body()))
                } else {
                    Err(invalid_token_error())
                };
            }
            // Not one of our upload sessions: the remote device may be
            // cancelling a transfer this application is sending to it.
            let _ = v2
                .event_tx
                .send(ServerEventV2::CancelReceived {
                    ip: client_info.ip,
                    session_id: session_id.clone(),
                })
                .await;
        }
    }

    Ok(Response::new(empty_body()))
}

/// Stops outstanding uploads before removing their durable checkpoint files.
/// The slot stays claimed until writers finish, so a new session cannot race
/// with checkpoint cleanup.
pub(crate) async fn cancel_active_session(
    v2: &Arc<V2State>,
    session_id: &str,
    client_info: Option<&RequestClientInfo>,
) -> bool {
    let (transfer_id, file_ids) = {
        let mut slot = v2.session.lock().await;
        let Some(SessionStateV2::Active(session)) = slot.as_mut() else {
            return false;
        };
        if session.session_id != session_id
            || session.cancel.is_cancelled()
            || client_info.is_some_and(|client| {
                client.ip != session.sender_ip
                    || !client.matches_beam_certificate(session.beam_sender_cert.as_deref())
            })
        {
            return false;
        }
        session.cancel.cancel();
        (
            session.beam_transfer_id,
            session.files.keys().cloned().collect::<Vec<_>>(),
        )
    };
    let v2 = v2.clone();
    let session_id = session_id.to_owned();
    // This task must finish even if the cancelling HTTP connection closes.
    let cleanup_task = tokio::spawn(async move {
        loop {
            let still_uploading = {
                let slot = v2.session.lock().await;
                matches!(slot.as_ref(), Some(SessionStateV2::Active(session)) if session.session_id == session_id && session.files.values().any(|file| file.status == FileStatusV2::InProgress))
            };
            if !still_uploading {
                break;
            }
            v2.session_changed.notified().await;
        }
        if let (Some(transfer_id), Some(root)) =
            (transfer_id, v2.beam_checkpoint_root.get().cloned())
        {
            let cleanup = tokio::task::spawn_blocking(move || {
                for file_id in file_ids {
                    Checkpoint::clear(&root, transfer_id, &file_id)?;
                }
                anyhow::Ok(())
            })
            .await;
            if let Err(error) = cleanup.unwrap_or_else(|error| Err(error.into())) {
                tracing::warn!("Could not clear cancelled Beam checkpoints: {error:#}");
            }
        }
        let mut slot = v2.session.lock().await;
        if matches!(slot.as_ref(), Some(SessionStateV2::Active(session)) if session.session_id == session_id)
        {
            *slot = None;
        }
    });
    let _ = cleanup_task.await;
    true
}

fn require_v2(state: &AppState) -> Result<Arc<V2State>, AppError> {
    state
        .v2
        .clone()
        .ok_or(AppError::Status(StatusCode::NOT_FOUND))
}

fn invalid_token_error() -> AppError {
    AppError::Message(
        StatusCode::FORBIDDEN,
        "Invalid token or IP address".to_string(),
    )
}

/// Frees a claimed `Pending` session slot unless a session was created.
///
/// The cleanup also runs on drop so the slot is not leaked
/// when the request future is cancelled (e.g. the sender disconnected
/// while the application was still deciding).
struct PendingSessionGuard {
    v2: Arc<V2State>,
    session_id: String,
    armed: bool,
}

impl PendingSessionGuard {
    fn new(v2: Arc<V2State>, session_id: String) -> Self {
        Self {
            v2,
            session_id,
            armed: true,
        }
    }

    /// Disarms the guard after the pending slot was replaced by an active session.
    fn disarm(&mut self) {
        self.armed = false;
    }

    /// Frees the pending slot immediately.
    async fn clear(&mut self) {
        self.armed = false;
        clear_pending_session(&self.v2).await;
    }
}

impl Drop for PendingSessionGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let v2 = self.v2.clone();
        let session_id = std::mem::take(&mut self.session_id);
        tokio::spawn(async move {
            clear_pending_session(&v2).await;
            // The application may still be waiting for a decision; tell it
            // that answering is pointless now.
            let _ = v2
                .event_tx
                .send(ServerEventV2::PrepareUploadAborted { session_id })
                .await;
        });
    }
}

async fn clear_pending_session(v2: &V2State) {
    let mut slot = v2.session.lock().await;
    if matches!(*slot, Some(SessionStateV2::Pending(_))) {
        *slot = None;
    }
}

/// Sets the final status of a file after an upload attempt.
///
/// The cleanup also runs on drop (as a failure) so the file is not stuck
/// in progress when the request future is cancelled mid-transfer.
struct UploadGuard {
    v2: Arc<V2State>,
    session_id: String,
    file_id: String,
    armed: bool,
}

impl UploadGuard {
    fn new(v2: Arc<V2State>, session_id: String, file_id: String) -> Self {
        Self {
            v2,
            session_id,
            file_id,
            armed: true,
        }
    }

    async fn finish(&mut self, result: SaveResult) {
        self.armed = false;
        finalize_file(&self.v2, &self.session_id, &self.file_id, result).await;
    }
}

impl Drop for UploadGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let v2 = self.v2.clone();
        let session_id = std::mem::take(&mut self.session_id);
        let file_id = std::mem::take(&mut self.file_id);
        tokio::spawn(async move {
            finalize_file(&v2, &session_id, &file_id, SaveResult::Failed).await;
        });
    }
}

/// How often an upload of the same file may be started, i.e. how often a
/// sender may retry a file after a checksum mismatch.
/// Senders must not retry more often than this (see the upload isolate).
const MAX_UPLOAD_ATTEMPTS: u8 = 3;

/// Sets the final status of a file and ends the session once all files are done.
///
/// A checksum mismatch resets the file to [FileStatusV2::Pending] (as long as
/// [MAX_UPLOAD_ATTEMPTS] is not exhausted) so the sender can retry the upload
/// with the same token; the session stays active in that case.
async fn finalize_file(v2: &V2State, session_id: &str, file_id: &str, result: SaveResult) {
    let session_ended = {
        let mut slot = v2.session.lock().await;
        let Some(SessionStateV2::Active(session)) = slot.as_mut() else {
            return;
        };
        if session.session_id != session_id {
            return;
        }
        let enhanced = session.beam_sender_cert.is_some();
        if let Some(file) = session.files.get_mut(file_id) {
            if file.status == FileStatusV2::InProgress {
                file.status = match result {
                    SaveResult::Success => FileStatusV2::Finished,
                    SaveResult::HashMismatch if file.attempts < MAX_UPLOAD_ATTEMPTS => {
                        FileStatusV2::Pending
                    }
                    // Beam senders can retry after a broken connection using
                    // the same authenticated session and verified checkpoint.
                    SaveResult::Failed if enhanced && file.attempts < MAX_UPLOAD_ATTEMPTS => {
                        FileStatusV2::Pending
                    }
                    SaveResult::Failed | SaveResult::HashMismatch => FileStatusV2::Failed,
                };
            }
        }
        match !session.cancel.is_cancelled() && session.is_complete() {
            true => {
                *slot = None;
                true
            }
            false => false,
        }
    };

    v2.session_changed.notify_one();

    if session_ended {
        tracing::info!("Upload session finished: {session_id}");
        let _ = v2
            .event_tx
            .send(ServerEventV2::SessionEnd {
                session_id: session_id.to_string(),
                reason: SessionEndReasonV2::Finished,
            })
            .await;
    }
}

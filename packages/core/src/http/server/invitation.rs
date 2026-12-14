use super::common::{collect_to_json::CollectToJson, error::AppError, response::BoxedBody};
use super::{v2, AppState, RequestClientInfo};
use hyper::{body::Incoming, Request, Response, StatusCode};
use std::time::{Duration, Instant};
use tokio::sync::Mutex;
use uuid::Uuid;

pub const LIFETIME: Duration = Duration::from_secs(120);

#[derive(Default)]
pub(crate) struct Invitations(Mutex<Option<(Uuid, Instant)>>);

impl Invitations {
    pub(crate) async fn issue(&self) -> Uuid {
        let token = Uuid::new_v4();
        *self.0.lock().await = Some((token, Instant::now() + LIFETIME));
        token
    }

    pub(crate) async fn revoke(&self, token: Uuid) {
        let mut invitation = self.0.lock().await;
        if invitation
            .as_ref()
            .is_some_and(|(issued, _)| *issued == token)
        {
            invitation.take();
        }
    }

    async fn accept(&self, token: Uuid, now: Instant) -> bool {
        let mut invitation = self.0.lock().await;
        match *invitation {
            Some((_, expires)) if expires <= now => {
                invitation.take();
                false
            }
            Some((issued, _)) if issued == token => {
                invitation.take();
                true
            }
            _ => false,
        }
    }
}

pub(crate) async fn redeem(
    request: Request<Incoming>,
    state: AppState,
    client: RequestClientInfo,
) -> Result<Response<BoxedBody>, AppError> {
    let Some(internal) = &state.internal else {
        return Err(AppError::Status(StatusCode::NOT_FOUND));
    };
    if state.v2.is_none() {
        return Err(AppError::Status(StatusCode::NOT_FOUND));
    }
    if !client.tls || client.cert.is_none() {
        return Err(AppError::Status(StatusCode::FORBIDDEN));
    }
    let body = request.into_body().collect_limited(36).await?;
    let token =
        Uuid::try_parse_ascii(&body).map_err(|_| AppError::Status(StatusCode::BAD_REQUEST))?;
    if !internal.invitations.accept(token, Instant::now()).await {
        return Err(AppError::Status(StatusCode::GONE));
    }
    Ok(v2::info(state).await?.into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn only_one_concurrent_redemption_succeeds() {
        let invitations = Invitations::default();
        let token = invitations.issue().await;
        let now = Instant::now();
        let (first, second) = tokio::join!(
            invitations.accept(token, now),
            invitations.accept(token, now)
        );
        assert_ne!(first, second);
        assert!(!invitations.accept(token, now).await);
    }

    #[tokio::test]
    async fn expiry_replacement_and_revocation_invalidate_the_correct_token() {
        let invitations = Invitations::default();
        let expired = invitations.issue().await;
        assert!(!invitations.accept(expired, Instant::now() + LIFETIME).await);
        let replaced = invitations.issue().await;
        let latest = invitations.issue().await;
        invitations.revoke(replaced).await;
        assert!(!invitations.accept(replaced, Instant::now()).await);
        assert!(invitations.accept(latest, Instant::now()).await);
        let revoked = invitations.issue().await;
        invitations.revoke(revoked).await;
        assert!(!invitations.accept(revoked, Instant::now()).await);
    }
}

use anyhow::Result;

use crate::models::generate_pairing_host_token;
use crate::storage::current_epoch_seconds;

const TOKEN_TTL_SECONDS: i64 = 5 * 60;

#[derive(Clone)]
pub struct RelayTokenManager {
    public_base_url: String,
}

#[derive(Debug, Clone)]
pub struct RelayTokenIssue {
    pub expires_at_epoch_seconds: i64,
    pub authorization_token: String,
    pub websocket_url: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RelayTokenKind {
    AppSession,
    ConnectorControl,
    ConnectorSession,
}

impl RelayTokenKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AppSession => "app_session",
            Self::ConnectorControl => "connector_control",
            Self::ConnectorSession => "connector_session",
        }
    }
}

impl RelayTokenManager {
    pub fn new(public_base_url: &str) -> Result<Self> {
        Ok(Self {
            public_base_url: normalize_public_base_url(public_base_url)?,
        })
    }

    pub fn issue_app_session(&self, relay_session_id: &str) -> RelayTokenIssue {
        self.issue(&format!("/v1/ssh-relay-sessions/{relay_session_id}/ws"))
    }

    pub fn issue_connector_control(&self) -> RelayTokenIssue {
        self.issue("/v1/connectors/ws")
    }

    pub fn issue_connector_session(&self, relay_session_id: &str) -> RelayTokenIssue {
        self.issue(&format!("/v1/connectors/sessions/{relay_session_id}/ws"))
    }

    fn issue(&self, websocket_path: &str) -> RelayTokenIssue {
        let expires_at_epoch_seconds = current_epoch_seconds() + TOKEN_TTL_SECONDS;
        RelayTokenIssue {
            expires_at_epoch_seconds,
            authorization_token: generate_pairing_host_token(),
            websocket_url: format!(
                "{}{}",
                websocket_base_url(&self.public_base_url),
                websocket_path
            ),
        }
    }
}

fn normalize_public_base_url(public_base_url: &str) -> Result<String> {
    let trimmed = public_base_url.trim().trim_end_matches('/');
    if trimmed.starts_with("https://") || trimmed.starts_with("http://") {
        return Ok(trimmed.to_owned());
    }
    anyhow::bail!("public relay base URL must start with http:// or https://");
}

fn websocket_base_url(public_base_url: &str) -> String {
    if let Some(suffix) = public_base_url.strip_prefix("https://") {
        return format!("wss://{suffix}");
    }
    if let Some(suffix) = public_base_url.strip_prefix("http://") {
        return format!("ws://{suffix}");
    }
    public_base_url.to_owned()
}

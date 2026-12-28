use anyhow::{Context, Result};

use crate::models::generate_pairing_host_token;
use crate::storage::current_epoch_seconds;

const TOKEN_TTL_SECONDS: i64 = 5 * 60;

#[derive(Clone)]
pub struct RelayTokenManager {
    websocket_base_url: String,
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
        let host = public_base_url
            .strip_prefix("http")
            .context("public relay base URL must start with http:// or https://")?;
        Ok(Self {
            websocket_base_url: format!("ws{host}"),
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
            websocket_url: format!("{}{websocket_path}", self.websocket_base_url),
        }
    }
}

use anyhow::Error as AnyhowError;
use axum::Json;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use serde::Serialize;
use thiserror::Error;

use crate::models::{AnalyticsValidationDiagnostic, InternalRequestValidationError};

#[derive(Debug, Error)]
pub enum PushSendError {
    #[error("failed to send APNs request")]
    Request(#[source] reqwest::Error),
    #[error("failed to encode APNs auth token")]
    AuthToken(#[source] jsonwebtoken::errors::Error),
    #[error("APNs rejected notification with status {status}")]
    Rejected {
        status: StatusCode,
        apns_id: Option<String>,
        apns_reason: Option<String>,
        detail: String,
    },
}

#[derive(Debug, Error)]
pub enum ApiError {
    #[error("{detail}")]
    ResourceLimit {
        code: &'static str,
        detail: &'static str,
    },
    #[error("{detail}")]
    CodedForbidden {
        code: &'static str,
        detail: &'static str,
    },
    #[error("{detail}")]
    Http { status: StatusCode, detail: String },
    #[error("{detail}")]
    AnalyticsRejected {
        detail: String,
        diagnostic: AnalyticsValidationDiagnostic,
    },
    #[error("relay capacity is busy")]
    Busy,
    #[error("relay request timed out")]
    TimedOut,
    #[error("{detail}")]
    DictationQuotaExceeded {
        detail: &'static str,
        remaining_seconds_this_week: i64,
        quota_resets_at_epoch_seconds: i64,
    },
    #[error("APNs rejected notification with status {status}")]
    PushRejected {
        status: StatusCode,
        detail: String,
        apns_reason: Option<String>,
        apns_id: Option<String>,
    },
    #[error("internal server error")]
    Internal(#[from] AnyhowError),
}

#[derive(Debug, Default, Serialize)]
struct ErrorBody {
    detail: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    remaining_seconds_this_week: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    quota_resets_at_epoch_seconds: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    apns_status: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    apns_reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    apns_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    event_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    event_type: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    field: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    rule: Option<&'static str>,
}

impl ErrorBody {
    fn respond(self, status: StatusCode) -> Response {
        (status, Json(self)).into_response()
    }
}

impl ApiError {
    pub fn bad_request(detail: impl Into<String>) -> Self {
        Self::Http {
            status: StatusCode::BAD_REQUEST,
            detail: detail.into(),
        }
    }

    pub fn unauthorized(detail: impl Into<String>) -> Self {
        Self::Http {
            status: StatusCode::UNAUTHORIZED,
            detail: detail.into(),
        }
    }

    pub fn forbidden(detail: impl Into<String>) -> Self {
        Self::Http {
            status: StatusCode::FORBIDDEN,
            detail: detail.into(),
        }
    }

    pub fn too_many_requests_dictation(
        remaining_seconds_this_week: i64,
        quota_resets_at_epoch_seconds: i64,
    ) -> Self {
        Self::DictationQuotaExceeded {
            detail: "Weekly dictation limit reached.",
            remaining_seconds_this_week,
            quota_resets_at_epoch_seconds,
        }
    }

    pub fn not_found(detail: impl Into<String>) -> Self {
        Self::Http {
            status: StatusCode::NOT_FOUND,
            detail: detail.into(),
        }
    }
}

impl From<PushSendError> for ApiError {
    fn from(error: PushSendError) -> Self {
        match error {
            PushSendError::Rejected {
                status,
                detail,
                apns_reason,
                apns_id,
            } => Self::PushRejected {
                status,
                detail,
                apns_reason,
                apns_id,
            },
            other => Self::Internal(other.into()),
        }
    }
}

impl From<InternalRequestValidationError> for ApiError {
    fn from(error: InternalRequestValidationError) -> Self {
        Self::bad_request(format!("{error}."))
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        match self {
            Self::CodedForbidden { code, detail } => coded(StatusCode::FORBIDDEN, code, detail),
            Self::ResourceLimit { code, detail } => {
                coded(StatusCode::TOO_MANY_REQUESTS, code, detail)
            }
            Self::Busy => coded(
                StatusCode::SERVICE_UNAVAILABLE,
                "relay_busy",
                "Dictation or relay capacity is busy. Please try again shortly.",
            ),
            Self::TimedOut => ErrorBody {
                detail: "Relay request timed out.".to_owned(),
                ..Default::default()
            }
            .respond(StatusCode::GATEWAY_TIMEOUT),
            Self::Http { status, detail } => ErrorBody {
                detail,
                ..Default::default()
            }
            .respond(status),
            Self::AnalyticsRejected { detail, diagnostic } => ErrorBody {
                detail,
                event_id: diagnostic.failed_event_id,
                event_type: diagnostic.failed_event_type,
                field: diagnostic.validation_field,
                rule: diagnostic.validation_rule,
                ..Default::default()
            }
            .respond(StatusCode::BAD_REQUEST),
            Self::DictationQuotaExceeded {
                detail,
                remaining_seconds_this_week,
                quota_resets_at_epoch_seconds,
            } => ErrorBody {
                detail: detail.to_owned(),
                remaining_seconds_this_week: Some(remaining_seconds_this_week),
                quota_resets_at_epoch_seconds: Some(quota_resets_at_epoch_seconds),
                ..Default::default()
            }
            .respond(StatusCode::TOO_MANY_REQUESTS),
            Self::PushRejected {
                status,
                detail,
                apns_reason,
                apns_id,
            } => ErrorBody {
                detail,
                apns_status: Some(status.as_u16()),
                apns_reason,
                apns_id,
                ..Default::default()
            }
            .respond(status),
            Self::Internal(error) => {
                if let Some(capacity) = error
                    .chain()
                    .find_map(|cause| cause.downcast_ref::<crate::storage::RelayCapacityError>())
                {
                    return Self::ResourceLimit {
                        code: capacity.0,
                        detail: "Relay capacity reached. Please try again later.",
                    }
                    .into_response();
                }
                if error.chain().any(|cause| matches!(cause.downcast_ref::<rusqlite::Error>(), Some(rusqlite::Error::SqliteFailure(error, _)) if error.code == rusqlite::ErrorCode::DiskFull)) {
                    tracing::error!("relay database capacity reached; operator must archive retained analytics or raise the storage cap");
                    return Self::ResourceLimit { code: "relay_storage", detail: "Relay storage capacity reached. Please try again later." }.into_response();
                }
                tracing::error!("agentty_backend internal_error detail={error:#}");
                ErrorBody {
                    detail: "Internal server error.".to_owned(),
                    ..Default::default()
                }
                .respond(StatusCode::INTERNAL_SERVER_ERROR)
            }
        }
    }
}

fn coded(status: StatusCode, code: &str, detail: &str) -> Response {
    (
        status,
        Json(serde_json::json!({"detail": detail, "code": code})),
    )
        .into_response()
}

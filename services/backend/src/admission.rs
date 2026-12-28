use crate::{
    AppState,
    config::AdmissionPolicy,
    credentials::{bearer_token, internal_client},
    error::ApiError,
};
use axum::{
    extract::{Request, State},
    middleware::Next,
    response::{IntoResponse, Response},
};
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::sync::Semaphore;

pub struct Admission {
    pub policy: AdmissionPolicy,
    requests: Semaphore,
    dictation: Semaphore,
    windows: Mutex<[(Instant, u32); 2]>,
    devices: Mutex<HashMap<String, (Instant, u32)>>,
    sockets: Arc<Semaphore>,
    dictation_streams: Arc<Semaphore>,
    active_dictation_subjects: Arc<Mutex<HashSet<String>>>,
}

pub struct DictationStreamPermit {
    _permit: tokio::sync::OwnedSemaphorePermit,
    subject: String,
    active: Arc<Mutex<HashSet<String>>>,
}

impl Drop for DictationStreamPermit {
    fn drop(&mut self) {
        self.active
            .lock()
            .expect("dictation stream lock poisoned")
            .remove(&self.subject);
    }
}

impl Admission {
    pub fn new(policy: AdmissionPolicy) -> Self {
        Self {
            requests: Semaphore::new(32),
            sockets: Arc::new(Semaphore::new(128)),
            dictation_streams: Arc::new(Semaphore::new(32)),
            active_dictation_subjects: Arc::new(Mutex::new(HashSet::new())),
            dictation: Semaphore::new(policy.dictation_concurrency),
            policy,
            devices: Mutex::new(HashMap::new()),
            windows: Mutex::new([(Instant::now(), 0); 2]),
        }
    }

    pub fn socket_permit(&self) -> Result<tokio::sync::OwnedSemaphorePermit, ApiError> {
        self.sockets
            .clone()
            .try_acquire_owned()
            .map_err(|_| ApiError::ResourceLimit {
                code: "relay_socket_capacity",
                detail: "Relay socket capacity reached. Please try again shortly.",
            })
    }

    pub fn begin_dictation_stream(&self, subject: &str) -> Option<DictationStreamPermit> {
        let permit = self.dictation_streams.clone().try_acquire_owned().ok()?;
        if !self
            .active_dictation_subjects
            .lock()
            .expect("dictation stream lock poisoned")
            .insert(subject.to_owned())
        {
            return None;
        }
        Some(DictationStreamPermit {
            _permit: permit,
            subject: subject.to_owned(),
            active: self.active_dictation_subjects.clone(),
        })
    }

    pub fn admit_device(&self, device_id: &str) -> bool {
        let now = Instant::now();
        let mut devices = self.devices.lock().expect("device admission lock poisoned");
        devices.retain(|_, (started, _)| now.duration_since(*started) < Duration::from_secs(60));
        if devices.len() >= 10_000 && !devices.contains_key(device_id) {
            return false;
        }
        let (_, count) = devices.entry(device_id.to_owned()).or_insert((now, 0));
        if *count >= 120 {
            return false;
        }
        *count += 1;
        true
    }

    fn admit_rate(&self, provision: bool) -> bool {
        let mut windows = self.windows.lock().expect("admission lock poisoned");
        let now = Instant::now();
        for (started, count) in windows.iter_mut() {
            if now.duration_since(*started) >= Duration::from_secs(60) {
                *started = now;
                *count = 0;
            }
        }
        if windows[0].1 >= 600 || (provision && windows[1].1 >= 60) {
            return false;
        }
        windows[0].1 += 1;
        if provision {
            windows[1].1 += 1;
        }
        true
    }
}

pub async fn limit(State(state): State<AppState>, request: Request, next: Next) -> Response {
    let admission = &state.admission;
    let path = request.uri().path();
    let trusted_internal = path.starts_with("/v1/internal/")
        && bearer_token(request.headers())
            .is_some_and(|token| internal_client(&state.internal_clients, token).is_some());
    if path == "/healthz" || trusted_internal {
        return next.run(request).await;
    }
    let provision = matches!(
        path,
        "/v1/pairing-sessions"
            | "/v1/pairing-sessions/claim"
            | "/v1/devices/ensure"
            | "/v1/devices/register"
            | "/v1/relay-sessions"
            | "/v1/dictation/sessions"
    );
    if !admission.admit_rate(provision) {
        if path == crate::api::DICTATION_STREAM_PATH {
            return crate::api::StreamRejection::Busy.into_response();
        }
        return ApiError::ResourceLimit {
            code: "relay_request_limit",
            detail: "Relay request limit reached. Please try again shortly.",
        }
        .into_response();
    }
    if path == crate::api::DICTATION_STREAM_PATH {
        return next.run(request).await;
    }
    let Ok(_request_permit) = admission.requests.try_acquire() else {
        return ApiError::Busy.into_response();
    };
    let _dictation_permit = if path == "/v1/dictation/transcriptions" {
        match admission.dictation.try_acquire() {
            Ok(permit) => Some(permit),
            Err(_) => return ApiError::Busy.into_response(),
        }
    } else {
        None
    };
    match tokio::time::timeout(Duration::from_secs(150), next.run(request)).await {
        Ok(response) => response,
        Err(_) => ApiError::TimedOut.into_response(),
    }
}

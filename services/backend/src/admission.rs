use crate::{AppState, config::DictationLimits};
use axum::{
    extract::{ConnectInfo, Request, State},
    http::StatusCode,
    middleware::Next,
    response::{IntoResponse, Response},
};
use std::{
    collections::{HashMap, HashSet},
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use subtle::ConstantTimeEq;
use tokio::sync::Semaphore;

pub struct Admission {
    pub dictation_limits: DictationLimits,
    requests: Semaphore,
    dictation: Semaphore,
    windows: Mutex<RequestWindows>,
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
    pub fn new(limits: DictationLimits) -> Self {
        Self {
            requests: Semaphore::new(32),
            sockets: Arc::new(Semaphore::new(128)),
            dictation_streams: Arc::new(Semaphore::new(32)),
            active_dictation_subjects: Arc::new(Mutex::new(HashSet::new())),
            dictation: Semaphore::new(limits.concurrency),
            dictation_limits: limits,
            devices: Mutex::new(HashMap::new()),
            windows: Mutex::new(RequestWindows::new(Instant::now())),
        }
    }

    pub fn socket_permit(
        &self,
    ) -> Result<tokio::sync::OwnedSemaphorePermit, crate::error::ApiError> {
        self.sockets.clone().try_acquire_owned().map_err(|_| {
            crate::error::ApiError::ResourceLimit {
                code: "relay_socket_capacity",
                detail: "Relay socket capacity reached. Please try again shortly.",
            }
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

    fn admit_rate(&self, request: &Request) -> bool {
        self.windows
            .lock()
            .expect("admission lock poisoned")
            .admit(request, Instant::now())
    }
}

#[derive(Clone, Copy)]
pub(crate) struct CloudflareTunnel;

fn client_ip(request: &Request) -> Option<IpAddr> {
    if request.extensions().get::<CloudflareTunnel>().is_some() {
        let mut values = request.headers().get_all("cf-connecting-ip").iter();
        if let (Some(value), None) = (values.next(), values.next())
            && let Some(ip) = value
                .to_str()
                .ok()
                .and_then(|value| value.parse::<IpAddr>().ok())
        {
            return Some(ip.to_canonical());
        }
    }
    request
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map(|peer| peer.0.ip().to_canonical())
}

struct RequestWindows {
    started: Instant,
    requests: u32,
    provisioning: HashMap<Option<IpAddr>, (Instant, u32)>,
}

impl RequestWindows {
    fn new(started: Instant) -> Self {
        Self {
            started,
            requests: 0,
            provisioning: HashMap::new(),
        }
    }

    fn admit(&mut self, request: &Request, now: Instant) -> bool {
        const MINUTE: Duration = Duration::from_secs(60);
        if now.duration_since(self.started) >= MINUTE {
            self.started = now;
            self.requests = 0;
            self.provisioning
                .retain(|_, (start, _)| now.duration_since(*start) < MINUTE);
        }
        if self.requests >= 600 {
            return false;
        }
        if matches!(
            request.uri().path(),
            "/v1/pairing-sessions"
                | "/v1/pairing-sessions/claim"
                | "/v1/devices/ensure"
                | "/v1/devices/register"
                | "/v1/relay-sessions"
                | "/v1/dictation/sessions"
        ) {
            let window = self
                .provisioning
                .entry(client_ip(request))
                .or_insert((now, 0));
            if now.duration_since(window.0) >= MINUTE {
                *window = (now, 0);
            }
            if window.1 >= 60 {
                return false;
            }
            window.1 += 1;
        }
        self.requests += 1;
        true
    }
}

pub async fn limit(State(state): State<AppState>, request: Request, next: Next) -> Response {
    let admission = &state.admission;
    let path = request.uri().path();
    let trusted_internal = path.starts_with("/v1/internal/")
        && request
            .headers()
            .get("authorization")
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.strip_prefix("Bearer "))
            .is_some_and(|token| {
                state
                    .internal_clients
                    .iter()
                    .any(|client| client.token.as_bytes().ct_eq(token.as_bytes()).unwrap_u8() == 1)
            });
    if path == "/healthz" || trusted_internal {
        return next.run(request).await;
    }
    if !admission.admit_rate(&request) {
        if path == crate::api::DICTATION_STREAM_PATH {
            return crate::api::StreamRejection::Busy.into_response();
        }
        return (StatusCode::TOO_MANY_REQUESTS, axum::Json(serde_json::json!({"code":"relay_request_limit","detail":"Relay request limit reached. Please try again shortly."}))).into_response();
    }
    if path == crate::api::DICTATION_STREAM_PATH {
        return next.run(request).await;
    }
    let Ok(_request_permit) = admission.requests.try_acquire() else {
        return busy();
    };
    let _dictation_permit = if path == "/v1/dictation/transcriptions" {
        match admission.dictation.try_acquire() {
            Ok(permit) => Some(permit),
            Err(_) => return busy(),
        }
    } else {
        None
    };
    match tokio::time::timeout(Duration::from_secs(150), next.run(request)).await {
        Ok(response) => response,
        Err(_) => (
            StatusCode::GATEWAY_TIMEOUT,
            axum::Json(serde_json::json!({"detail":"Relay request timed out."})),
        )
            .into_response(),
    }
}

fn busy() -> Response {
    (StatusCode::SERVICE_UNAVAILABLE, axum::Json(serde_json::json!({"code":"relay_busy","detail":"Dictation or relay capacity is busy. Please try again shortly."}))).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Body;

    fn pairing(peer: &str) -> Request {
        axum::http::Request::builder()
            .uri("/v1/pairing-sessions")
            .extension(ConnectInfo(peer.parse::<SocketAddr>().unwrap()))
            .body(Body::empty())
            .unwrap()
    }

    #[test]
    fn provisioning_windows_follow_client_addresses_and_expire_independently() {
        let start = Instant::now();
        let mut windows = RequestWindows::new(start);
        let first = pairing("192.0.2.1:1234");
        let second = pairing("192.0.2.2:1234");
        for _ in 0..60 {
            assert!(windows.admit(&first, start));
        }
        let later = start + Duration::from_secs(20);
        let mut registration = pairing("[::ffff:192.0.2.1]:5678");
        *registration.uri_mut() = "/v1/devices/register".parse().unwrap();
        assert!(!windows.admit(&registration, later));
        for _ in 0..60 {
            assert!(windows.admit(&second, later));
        }
        let next = start + Duration::from_secs(60);
        assert!(windows.admit(&first, next));
        assert!(!windows.admit(&second, next));
        assert!(windows.admit(&second, later + Duration::from_secs(60)));
    }

    #[test]
    fn only_a_configured_tunnel_uses_a_single_valid_client_address() {
        let mut request = pairing("127.0.0.1:1234");
        let peer = Some("127.0.0.1".parse().unwrap());
        request
            .headers_mut()
            .insert("cf-connecting-ip", "2001:db8::1".parse().unwrap());
        assert_eq!(client_ip(&request), peer);
        request.extensions_mut().insert(CloudflareTunnel);
        let now = Instant::now();
        let mut windows = RequestWindows::new(now);
        for _ in 0..60 {
            assert!(windows.admit(&request, now));
        }
        assert!(!windows.admit(&request, now));
        request
            .headers_mut()
            .insert("cf-connecting-ip", "2001:db8::2".parse().unwrap());
        assert!(windows.admit(&request, now));
        request
            .headers_mut()
            .append("cf-connecting-ip", "192.0.2.1".parse().unwrap());
        assert_eq!(client_ip(&request), peer);
        request
            .headers_mut()
            .insert("cf-connecting-ip", "invalid".parse().unwrap());
        assert_eq!(client_ip(&request), peer);
    }
}

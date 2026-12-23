//! An HTTP media source: ranged fetches into a shared buffer, read and
//! seeked like a file.

use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::JoinHandle;
use symphonia::core::io::MediaSource;

/// The app-wide HTTP proxy, set from the Swift/Kotlin layer via
/// [`set_http_proxy`]. `None` means direct connections.
///
/// The native decoder fetches stream media over ureq, which does not share
/// the platform URLSession the rest of the app uses. Without this hook the
/// media path would connect direct even when the user configured a proxy —
/// the exact bypass the proxy setting exists to prevent.
///
/// The URL may be `http://[user:pass@]host:port` (HTTP CONNECT), `socks5://`
/// (SOCKS5, destination resolved locally) or `socks5h://` (SOCKS5 with the
/// hostname handed to the proxy, which resolves it there — the scheme to use
/// when the proxy should do the DNS). ureq is built with its `socks-proxy`
/// feature, so a SOCKS URL is honored; a URL that cannot be parsed or used
/// fails the fetch at agent build rather than connecting direct.
///
/// Per-source overrides are resolved app-side before the URL reaches the
/// decoder; the decoder only needs the endpoint that applies to the URL it
/// is fetching.
static HTTP_PROXY: OnceLock<Mutex<Option<String>>> = OnceLock::new();

fn proxy_cell() -> &'static Mutex<Option<String>> {
    HTTP_PROXY.get_or_init(|| Mutex::new(None))
}

/// Sets the app-wide proxy URL (e.g. `http://user:pass@host:port`,
/// `socks5://host:port` or `socks5h://host:port`), or `None` to connect
/// directly. Called from the app layer whenever the global proxy setting
/// changes. Per-source overrides are resolved app-side before the URL
/// reaches the decoder; the decoder only needs the endpoint that applies to
/// the URL it is fetching.
pub fn set_http_proxy(proxy_url: Option<String>) {
    if let Ok(mut guard) = proxy_cell().lock() {
        *guard = proxy_url;
    }
}

/// The current proxy URL, if any.
fn current_proxy() -> Option<String> {
    proxy_cell().lock().ok()?.clone()
}

pub(super) struct StreamBuffer {
    pub(super) data: Vec<u8>,
    /// File offset of `data[0]`.
    pub(super) start: u64,
    pub(super) read_pos: u64,
    pub(super) total_len: Option<u64>,
    pub(super) fetch_dead: bool,
    pub(super) fetch_error: Option<String>,
}

impl StreamBuffer {
    pub(super) fn end(&self) -> u64 {
        self.start + self.data.len() as u64
    }

    /// Bytes already fetched that sit at or after `read_pos`. Zero when the
    /// cursor has been left behind `start` (a seek restarted the window
    /// without moving the cursor — the old `loaded()` treated that as a
    /// huge positive length and the read path underflowed).
    pub(super) fn loaded(&self) -> u64 {
        if self.read_pos < self.start {
            0
        } else {
            self.end().saturating_sub(self.read_pos)
        }
    }

    /// Index of `read_pos` inside `data`, if it still lands in the window.
    pub(super) fn cursor(&self) -> Option<usize> {
        let rel = self.read_pos.checked_sub(self.start)?;
        let rel = usize::try_from(rel).ok()?;
        (rel <= self.data.len()).then_some(rel)
    }
}

pub(super) fn lock_buf(mutex: &Mutex<StreamBuffer>) -> std::sync::MutexGuard<'_, StreamBuffer> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

pub(super) fn lock_handle(
    mutex: &Mutex<Option<JoinHandle<()>>>,
) -> std::sync::MutexGuard<'_, Option<JoinHandle<()>>> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

pub(super) struct FetchState {
    pub(super) buffer: Mutex<StreamBuffer>,
    pub(super) cond: Condvar,
    /// Generation counter — incremented on every range restart so a stale
    /// fetcher from a superseded request cannot keep writing.
    pub(super) generation: AtomicU64,
    pub(super) kill: AtomicBool,
}

/// `MediaSource` backed by a background ranged HTTP fetcher.
pub(super) struct HttpMediaSource {
    pub(super) url: String,
    pub(super) headers: HashMap<String, String>,
    pub(super) state: Arc<FetchState>,
    pub(super) fetcher: Mutex<Option<JoinHandle<()>>>,
}

impl HttpMediaSource {
    pub(super) fn open(url: &str, headers: &HashMap<String, String>) -> Result<Self, String> {
        let state = Arc::new(FetchState {
            buffer: Mutex::new(StreamBuffer {
                data: Vec::with_capacity(1 << 20),
                start: 0,
                read_pos: 0,
                total_len: None,
                fetch_dead: false,
                fetch_error: None,
            }),
            cond: Condvar::new(),
            generation: AtomicU64::new(0),
            kill: AtomicBool::new(false),
        });
        let source = Self {
            url: url.to_string(),
            headers: headers.clone(),
            state: state.clone(),
            fetcher: Mutex::new(None),
        };
        source.spawn_fetch(0);
        Ok(source)
    }

    pub(super) fn spawn_fetch(&self, from: u64) {
        let generation = self.state.generation.fetch_add(1, Ordering::SeqCst) + 1;
        {
            let mut buf = lock_buf(&self.state.buffer);
            buf.fetch_dead = false;
            buf.fetch_error = None;
            // Keep an overlapping tail when the new origin still sits inside
            // the current window; otherwise drop it — appending onto stale
            // bytes would desync `start` from the HTTP range.
            if from >= buf.start && from <= buf.end() {
                let cut = (from - buf.start) as usize;
                let cut = cut.min(buf.data.len());
                buf.data.drain(..cut);
            } else {
                buf.data.clear();
            }
            buf.start = from;
            buf.read_pos = from;
        }
        self.state.kill.store(false, Ordering::SeqCst);
        let url = self.url.clone();
        let headers = self.headers.clone();
        let state = self.state.clone();
        let handle = std::thread::Builder::new()
            .name("native-core-http".into())
            .spawn(move || fetch_loop(url, headers, state, from, generation))
            .expect("spawn fetch thread");
        *lock_handle(&self.fetcher) = Some(handle);
    }
}

/// googlevideo throttles an open-ended `Range: bytes=N-` down to playback
/// speed (~15 kB/s). Bounded 1 MiB ranges arrive at line rate — same as
/// upstream `ChunkedDataSource` (2 MiB there; 1 MiB here because some
/// networks 403 a first range larger than that).
pub(super) const HTTP_CHUNK: u64 = 1 * 1024 * 1024;

pub(super) fn fetch_loop(
    url: String,
    headers: HashMap<String, String>,
    state: Arc<FetchState>,
    from: u64,
    generation: u64,
) {
    let result = (|| -> Result<(), String> {
        // ureq 3.x: timeouts live on the Agent, not the request builder.
        // One agent per fetch loop; each ranged chunk reuses it.
        let mut config_builder = ureq::Agent::config_builder()
            .tls_config(ureq::tls::TlsConfig::builder()
                .provider(ureq::tls::TlsProvider::NativeTls)
                .root_certs(ureq::tls::RootCerts::PlatformVerifier)
                .build())
            .timeout_global(Some(std::time::Duration::from_secs(20)));
        // Honour the app-wide proxy setting: a configured proxy is routed
        // through, and a proxy URL that fails to parse fails the fetch rather
        // than silently connecting direct. SOCKS URLs are honored through
        // ureq's socks-proxy feature; `socks5h://` additionally delegates
        // destination DNS to the proxy.
        if let Some(proxy_url) = current_proxy() {
            match ureq::Proxy::new(&proxy_url) {
                Ok(proxy) => {
                    config_builder = config_builder.proxy(Some(proxy));
                }
                Err(e) => {
                    return Err(format!("proxy URL invalid: {e}"));
                }
            }
        }
        let agent: ureq::Agent = config_builder.build().into();
        let mut pos = from;
        loop {
            if state.kill.load(Ordering::SeqCst)
                || state.generation.load(Ordering::SeqCst) != generation
            {
                return Ok(());
            }
            let known_total = lock_buf(&state.buffer).total_len;
            if known_total.is_some_and(|t| pos >= t) {
                return Ok(());
            }
            let end = known_total
                .map(|t| (pos + HTTP_CHUNK - 1).min(t.saturating_sub(1)))
                .unwrap_or(pos + HTTP_CHUNK - 1);
            let range = format!("bytes={pos}-{end}");
            // ureq 3.x: `.set()` was renamed to `.header()`.
            let mut req = agent.get(&url).header("Range", &range);
            for (key, value) in &headers {
                req = req.header(key, value);
            }
            let response = match req.call() {
                Ok(r) => r,
                // Past EOF (MP4 probe seeking to moov, or a CDN that does not
                // honour a range past Content-Length). Same as a clean end.
                // ureq 3.x: `Error::Status(code, response)` became
                // `Error::StatusCode(code)` — the response is no longer carried.
                Err(ureq::Error::StatusCode(416)) => return Ok(()),
                Err(e) => return Err(format!("GET: {e}")),
            };

            {
                let mut buf = lock_buf(&state.buffer);
                if buf.total_len.is_none() {
                    // ureq 3.x: responses are `http::Response<Body>`; headers
                    // are read through the `http` crate's HeaderMap.
                    if let Some(range) = response
                        .headers()
                        .get("content-range")
                        .and_then(|v| v.to_str().ok())
                    {
                        if let Some(total) =
                            range.rsplit('/').next().and_then(|t| t.parse::<u64>().ok())
                        {
                            if total > 0 {
                                buf.total_len = Some(total);
                            }
                        }
                    } else if let Some(len) = response
                        .headers()
                        .get("content-length")
                        .and_then(|v| v.to_str().ok())
                        .and_then(|l| l.parse::<u64>().ok())
                    {
                        buf.total_len = Some(pos + len);
                    }
                }
            }

            // ureq 3.x: `response.into_reader()` became
            // `response.into_body().into_reader()`.
            let mut reader = response.into_body().into_reader();
            let mut chunk = [0u8; 64 * 1024];
            let mut got: u64 = 0;
            loop {
                if state.kill.load(Ordering::SeqCst)
                    || state.generation.load(Ordering::SeqCst) != generation
                {
                    return Ok(());
                }
                let n = reader.read(&mut chunk).map_err(|e| format!("read: {e}"))?;
                if n == 0 {
                    break;
                }
                got += n as u64;
                {
                    let mut buf = lock_buf(&state.buffer);
                    buf.data.extend_from_slice(&chunk[..n]);
                    state.cond.notify_all();
                }
                loop {
                    if state.kill.load(Ordering::SeqCst)
                        || state.generation.load(Ordering::SeqCst) != generation
                    {
                        return Ok(());
                    }
                    let buffered = {
                        let buf = lock_buf(&state.buffer);
                        buf.loaded() as i64
                    };
                    if buffered < 32 * 1024 * 1024 {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            }
            if got == 0 {
                return Ok(());
            }
            pos += got;
            let total = lock_buf(&state.buffer).total_len;
            if got < HTTP_CHUNK || total.is_some_and(|t| pos >= t) {
                return Ok(());
            }
        }
    })();

    let mut buf = lock_buf(&state.buffer);
    if let Err(e) = result {
        log::error!("HttpMediaSource fetch failed: {e}");
        buf.fetch_error = Some(e);
    }
    buf.fetch_dead = true;
    state.cond.notify_all();
}

impl Read for HttpMediaSource {
    fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
        let mut buf = lock_buf(&self.state.buffer);
        loop {
            if let Some(err) = &buf.fetch_error {
                if buf.loaded() == 0 {
                    return Err(std::io::Error::other(err.clone()));
                }
                // Serve what remains before surfacing the failure.
            }
            if let Some(offset) = buf.cursor() {
                let available = buf.data.len().saturating_sub(offset);
                if available > 0 {
                    let take = out.len().min(available);
                    out[..take].copy_from_slice(&buf.data[offset..offset + take]);
                    buf.read_pos += take as u64;
                    // Drop consumed bytes behind a 4 MB window so the buffer does
                    // not grow without bound on long tracks.
                    const KEEP_BEHIND: usize = 4 * 1024 * 1024;
                    let consumed = buf
                        .read_pos
                        .saturating_sub(buf.start)
                        .min(buf.data.len() as u64) as usize;
                    if consumed > KEEP_BEHIND {
                        let cut = consumed - KEEP_BEHIND;
                        buf.data.drain(..cut);
                        buf.start += cut as u64;
                    }
                    return Ok(take);
                }
            }
            if buf.fetch_dead {
                return Ok(0); // clean EOF
            }
            buf = self.state.cond.wait(buf).unwrap_or_else(|e| e.into_inner());
        }
    }
}

impl Seek for HttpMediaSource {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        let total = lock_buf(&self.state.buffer).total_len;
        let mut buf = lock_buf(&self.state.buffer);
        let target = match pos {
            SeekFrom::Start(offset) => offset as i64,
            SeekFrom::Current(delta) => buf.read_pos as i64 + delta,
            SeekFrom::End(delta) => {
                let end = total
                    .ok_or_else(|| std::io::Error::other("seek from end with unknown length"))?
                    as i64;
                end + delta
            }
        };
        if target < 0 {
            return Err(std::io::Error::other("negative seek"));
        }
        let target = target as u64;

        // MP4 probe commonly seeks to the moov atom past the first range, or
        // back into bytes already dropped by KEEP_BEHIND. Either side of the
        // window needs a fresh ranged fetch — and `read_pos` must move with
        // `start` or the next read underflows.
        if target < buf.start || target > buf.end() {
            drop(buf);
            self.state.kill.store(true, Ordering::SeqCst);
            if let Some(handle) = lock_handle(&self.fetcher).take() {
                let _ = handle.join();
            }
            self.spawn_fetch(target);
        } else {
            buf.read_pos = target;
        }
        Ok(target)
    }
}

impl MediaSource for HttpMediaSource {
    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        lock_buf(&self.state.buffer).total_len
    }
}

impl Drop for HttpMediaSource {
    fn drop(&mut self) {
        self.state.kill.store(true, Ordering::SeqCst);
        self.state.cond.notify_all();
        if let Some(handle) = lock_handle(&self.fetcher).take() {
            let _ = handle.join();
        }
    }
}

#[cfg(test)]
mod proxy_tests {
    use super::*;

    #[test]
    fn proxy_defaults_to_none() {
        // The cell starts empty; a fresh process connects direct.
        // (Other tests may have set it, so we only assert the setter round-trips.)
        set_http_proxy(None);
        assert!(current_proxy().is_none());
    }

    #[test]
    fn proxy_set_and_clear_round_trips() {
        set_http_proxy(Some("http://proxy.example:8080".to_string()));
        assert_eq!(
            current_proxy().as_deref(),
            Some("http://proxy.example:8080")
        );
        set_http_proxy(None);
        assert!(current_proxy().is_none());
    }

    #[test]
    fn proxy_with_credentials_round_trips() {
        let url = "http://user:p%40ss%3Aword@proxy.example:8080";
        set_http_proxy(Some(url.to_string()));
        assert_eq!(current_proxy().as_deref(), Some(url));
        set_http_proxy(None);
    }

    #[test]
    fn socks5_proxy_url_round_trips() {
        let url = "socks5://proxy.example:1080";
        set_http_proxy(Some(url.to_string()));
        assert_eq!(current_proxy().as_deref(), Some(url));
        set_http_proxy(None);
    }

    #[test]
    fn socks5_proxy_url_parses_with_local_dns() {
        // ureq is built with the socks-proxy feature, so a socks5:// URL is
        // honored rather than rejected. Plain socks5:// resolves the
        // destination locally and sends the proxy an IP address.
        let proxy = ureq::Proxy::new("socks5://proxy.example:1080").expect("socks5 URL parses");
        assert_eq!(proxy.protocol(), ureq::ProxyProtocol::Socks5);
        assert!(proxy.resolve_target());
        assert_eq!(proxy.host(), "proxy.example");
        assert_eq!(proxy.port(), 1080);
    }

    #[test]
    fn socks5h_proxy_url_delegates_dns_to_the_proxy() {
        // socks5h:// hands the hostname to the proxy, which resolves it
        // there — the scheme the app layer should emit when the proxy is
        // expected to do the DNS.
        let proxy = ureq::Proxy::new("socks5h://proxy.example:1080").expect("socks5h URL parses");
        assert_eq!(proxy.protocol(), ureq::ProxyProtocol::Socks5h);
        assert!(!proxy.resolve_target());
    }

    #[test]
    fn socks5_proxy_url_with_credentials_parses() {
        let proxy =
            ureq::Proxy::new("socks5://user:p%40ss@proxy.example:1080").expect("credentials parse");
        assert_eq!(proxy.protocol(), ureq::ProxyProtocol::Socks5);
        assert_eq!(proxy.username(), Some("user"));
        assert_eq!(proxy.password(), Some("p@ss"));
    }

    #[test]
    fn invalid_proxy_url_fails_at_agent_build() {
        // A URL with no scheme and no host is rejected by ureq::Proxy::new.
        // The fetch loop turns that into an error rather than falling back
        // to a direct connection.
        assert!(ureq::Proxy::new("://missing-scheme-and-host").is_err());
    }
}

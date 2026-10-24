//! C exports for the Epic, GOG and Amazon download engines in `gn-download`.
//!
//! Each `*_start` mirrors its store's JNI `nativeStart` (see `store_dl/*/jni.rs` in the engine
//! crate): it validates the request, spawns the run on its own thread and returns a handle, or
//! null when nothing was started (the callbacks then never fire). `gn_cancel` flips the run's
//! cancel flag; `gn_release` frees the handle once `on_complete` has fired.
//!
//! Callbacks run on engine threads. `on_progress` is throttled here to about five a second, the
//! same cadence the JNI side delivers, with the final value always passed through.

use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use gndownload::store_dl::amazon::run_download as amazon_run;
use gndownload::store_dl::epic::driver::{build_plan, run_plan, EpicRequest};
use gndownload::store_dl::gog::engine::{self as gog, GogEvents, GogRequest, PlanKind};

#[repr(C)]
#[derive(Clone, Copy)]
pub struct GNCallbacks {
    pub ctx: *mut c_void,
    /// (bytes done, bytes total, items done, items total). Items are chunks for Epic and files
    /// for GOG and Amazon.
    pub on_progress: Option<extern "C" fn(*mut c_void, u64, u64, u64, u64)>,
    pub on_log: Option<extern "C" fn(*mut c_void, *const c_char)>,
    /// (success, cancelled, link expired, error, bytes written).
    pub on_complete: Option<extern "C" fn(*mut c_void, bool, bool, bool, *const c_char, u64)>,
}

// The context pointer belongs to the caller, who keeps it alive until `on_complete`.
unsafe impl Send for GNCallbacks {}
unsafe impl Sync for GNCallbacks {}

impl GNCallbacks {
    fn log(&self, line: &str) {
        if let (Some(f), Ok(text)) = (self.on_log, CString::new(line.replace('\0', " "))) {
            f(self.ctx, text.as_ptr());
        }
    }

    fn progress(&self, bytes_done: u64, bytes_total: u64, items_done: u64, items_total: u64) {
        if let Some(f) = self.on_progress {
            f(self.ctx, bytes_done, bytes_total, items_done, items_total);
        }
    }

    fn complete(&self, success: bool, cancelled: bool, link_expiry: bool, error: &str, bytes: u64) {
        if let Some(f) = self.on_complete {
            let text = CString::new(error.replace('\0', " ")).unwrap_or_default();
            f(self.ctx, success, cancelled, link_expiry, text.as_ptr(), bytes);
        }
    }
}

/// Lets through one progress event per 200 ms, and always the one that reaches the total.
struct Throttle(Mutex<Instant>);

impl Throttle {
    fn new() -> Self {
        Throttle(Mutex::new(Instant::now() - Duration::from_secs(1)))
    }

    fn pass(&self, done: u64, total: u64) -> bool {
        let mut last = self.0.lock().unwrap();
        if done >= total || last.elapsed() >= Duration::from_millis(200) {
            *last = Instant::now();
            return true;
        }
        false
    }
}

pub struct GNHandle {
    cancel: Arc<AtomicBool>,
}

fn handle(cancel: Arc<AtomicBool>) -> *mut GNHandle {
    Box::into_raw(Box::new(GNHandle { cancel }))
}

unsafe fn string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    CStr::from_ptr(ptr).to_string_lossy().into_owned()
}

unsafe fn strings(ptr: *const *const c_char, count: usize) -> Vec<String> {
    if ptr.is_null() || count == 0 {
        return Vec::new();
    }
    std::slice::from_raw_parts(ptr, count).iter().map(|p| string(*p)).collect()
}

/// Epic: the raw manifest the manifest API served, the CDN prefixes (`baseUrl + cloudDir`), and
/// the indices of the files still to fetch. `expected_*` < 0 skips the plan cross-check.
///
/// # Safety
/// Pointers must be valid for the given lengths for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn gn_epic_start(
    manifest: *const u8,
    manifest_len: usize,
    install_dir: *const c_char,
    cdn_prefixes: *const *const c_char,
    cdn_count: usize,
    pending_files: *const i32,
    pending_count: usize,
    expected_chunks: i64,
    expected_bytes: i64,
    max_workers: u32,
    callbacks: GNCallbacks,
) -> *mut GNHandle {
    if manifest.is_null() || manifest_len == 0 {
        return std::ptr::null_mut();
    }
    let install_dir = string(install_dir);
    let label = format!(
        "epic app={}",
        std::path::Path::new(&install_dir).file_name().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default()
    );
    let pending = if pending_files.is_null() || pending_count == 0 {
        Vec::new()
    } else {
        std::slice::from_raw_parts(pending_files, pending_count).iter().map(|i| (*i).max(0) as usize).collect()
    };
    let req = EpicRequest {
        manifest_bytes: std::slice::from_raw_parts(manifest, manifest_len).to_vec(),
        install_dir,
        cdn_prefixes: strings(cdn_prefixes, cdn_count),
        pending_file_indices: pending,
        expected_chunks: (expected_chunks >= 0).then_some(expected_chunks as u64),
        expected_bytes: (expected_bytes >= 0).then_some(expected_bytes as u64),
        ca_bundle_path: String::new(),
        max_workers: max_workers.max(1) as usize,
        process_workers: 4,
        label,
    };
    let plan = match build_plan(&req) {
        Ok(plan) => plan,
        Err(err) => {
            callbacks.log(&format!("not started: {err}"));
            return std::ptr::null_mut();
        }
    };
    let cancel = Arc::new(AtomicBool::new(false));
    let run_cancel = Arc::clone(&cancel);
    thread::spawn(move || {
        let bytes_total = plan.total_bytes;
        let chunks_total = plan.job_count() as u64;
        let throttle = Throttle::new();
        let progress = |bytes_done: u64, chunks_done: u64| {
            if throttle.pass(chunks_done, chunks_total) {
                callbacks.progress(bytes_done, bytes_total, chunks_done, chunks_total);
            }
        };
        let log = |line: &str| callbacks.log(line);
        let outcome = run_plan(&plan, &req, run_cancel.as_ref(), &progress, &|_| {}, &log, &|_, _, _| {});
        callbacks.complete(outcome.success, outcome.cancelled, false, &outcome.error, outcome.bytes_credited);
    });
    handle(cancel)
}

struct GogBridge {
    callbacks: GNCallbacks,
    throttle: Throttle,
    totals: Mutex<(u64, u64, u64, u64)>,
}

impl GogEvents for GogBridge {
    fn on_file_done(&self, _rel: &str, _bytes: u64, _verified: bool, files_done: u32, files_total: u32,
                    bytes_done: u64, bytes_total: u64) {
        let mut totals = self.totals.lock().unwrap();
        *totals = (totals.0.max(bytes_done), bytes_total, files_done as u64, files_total as u64);
        let t = *totals;
        drop(totals);
        if self.throttle.pass(t.2, t.3) {
            self.callbacks.progress(t.0, t.1, t.2, t.3);
        }
    }

    fn on_bytes(&self, bytes_fetched: u64) {
        let mut totals = self.totals.lock().unwrap();
        totals.0 = totals.0.max(bytes_fetched);
        let t = *totals;
        drop(totals);
        if t.1 > 0 && self.throttle.pass(0, 1) {
            self.callbacks.progress(t.0, t.1, t.2, t.3);
        }
    }

    fn on_log(&self, line: &str) {
        self.callbacks.log(line);
    }
}

/// GOG: `kind` 0 = gen2 depot chunks (`manifests` are inflated depot manifests), 1 = gen1 range
/// GETs (`manifests` holds the inflated build manifest). `cdn_bases` are the secure-link bases;
/// `skip_paths` are files an earlier run of the same download already finished.
///
/// # Safety
/// Pointers must be valid for the given lengths for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn gn_gog_start(
    kind: i32,
    manifests: *const *const c_char,
    manifest_count: usize,
    cdn_bases: *const *const c_char,
    cdn_count: usize,
    install_dir: *const c_char,
    skip_paths: *const *const c_char,
    skip_count: usize,
    max_workers: u32,
    callbacks: GNCallbacks,
) -> *mut GNHandle {
    let request = GogRequest {
        kind: PlanKind::from_i32(kind),
        depot_manifests: strings(manifests, manifest_count),
        cdn_bases: strings(cdn_bases, cdn_count).into_iter().filter(|b| !b.is_empty()).collect(),
        install_dir: string(install_dir),
        skip_paths: strings(skip_paths, skip_count),
        ca_bundle_path: String::new(),
        max_workers: max_workers.max(1) as usize,
        process_workers: 4,
        sort_largest_first: true,
        label: "gog".to_string(),
    };
    if (request.kind == PlanKind::Gen2Chunks && request.cdn_bases.is_empty())
        || request.install_dir.is_empty()
        || request.depot_manifests.is_empty()
    {
        return std::ptr::null_mut();
    }
    let cancel = Arc::new(AtomicBool::new(false));
    let run_cancel = Arc::clone(&cancel);
    thread::spawn(move || {
        let bridge = GogBridge { callbacks, throttle: Throttle::new(), totals: Mutex::new((0, 0, 0, 0)) };
        let result = gog::run(&request, run_cancel.as_ref(), &bridge);
        let t = *bridge.totals.lock().unwrap();
        callbacks.progress(t.0.max(result.bytes_written), t.1, result.files_done as u64, result.files_total as u64);
        callbacks.complete(result.success, result.cancelled, result.link_expiry, &result.error, result.bytes_written);
    });
    handle(cancel)
}

/// Amazon: the plan JSON `AmazonDownloadManager.buildRustPlan` serialises.
///
/// # Safety
/// Pointers must be valid C strings for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn gn_amazon_start(
    plan_json: *const c_char,
    install_dir: *const c_char,
    max_workers: u32,
    callbacks: GNCallbacks,
) -> *mut GNHandle {
    let plan_json = string(plan_json);
    let install_dir = string(install_dir);
    if plan_json.is_empty() || install_dir.is_empty() {
        return std::ptr::null_mut();
    }
    let cancel = Arc::new(AtomicBool::new(false));
    let run_cancel = Arc::clone(&cancel);
    thread::spawn(move || {
        let throttle = Throttle::new();
        let progress = |bytes_done: u64, bytes_total: u64, files_done: u64, files_total: u64| {
            if throttle.pass(bytes_done, bytes_total) {
                callbacks.progress(bytes_done, bytes_total, files_done, files_total);
            }
        };
        let log = |line: &str| callbacks.log(line);
        let result = amazon_run(&plan_json, &install_dir, "", max_workers as usize, 4, run_cancel,
                                &progress, &log);
        callbacks.complete(result.success, result.cancelled, false, &result.error, result.bytes_written);
    });
    handle(cancel)
}

/// Requests cancellation; `on_complete` follows with `cancelled`. Null is a no-op.
///
/// # Safety
/// `handle` must come from a `*_start` call and not yet be released.
#[no_mangle]
pub unsafe extern "C" fn gn_cancel(handle: *mut GNHandle) {
    if let Some(h) = handle.as_ref() {
        h.cancel.store(true, Ordering::Relaxed);
    }
}

/// Frees a handle. Safe while a cancelled run is still winding down: the run keeps its own
/// reference to the cancel flag.
///
/// # Safety
/// `handle` must come from a `*_start` call and be released once.
#[no_mangle]
pub unsafe extern "C" fn gn_release(handle: *mut GNHandle) {
    if !handle.is_null() {
        drop(Box::from_raw(handle));
    }
}

/// Epic: which files of a manifest still need fetching, as GameNative's `EpicDownloadManager`
/// decides it before starting the engine. A file is wanted when it has no install tags or one
/// of `tags` (falling back to the untagged files when the tags match nothing), and pending when
/// it is not already on disk with the manifest's size and SHA-1.
///
/// Returns a JSON object `{"pending":[index…],"files":n,"bytes":pending_bytes,"total":all_bytes}`
/// to free with `gn_string_free`, or null when the manifest does not parse.
///
/// # Safety
/// Pointers must be valid for the given lengths for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn gn_epic_pending(
    manifest: *const u8,
    manifest_len: usize,
    install_dir: *const c_char,
    tags: *const *const c_char,
    tag_count: usize,
) -> *mut c_char {
    use gndownload::store_dl::epic::manifest::parse_manifest;
    use sha1::{Digest, Sha1};
    use std::io::Read;

    if manifest.is_null() || manifest_len == 0 {
        return std::ptr::null_mut();
    }
    let Ok(parsed) = parse_manifest(std::slice::from_raw_parts(manifest, manifest_len)) else {
        return std::ptr::null_mut();
    };
    let install_dir = std::path::PathBuf::from(string(install_dir));
    let tags = strings(tags, tag_count);

    let required: Vec<usize> = (0..parsed.files.len()).filter(|&i| parsed.files[i].install_tags.is_empty()).collect();
    let mut wanted: Vec<usize> = (0..parsed.files.len())
        .filter(|&i| {
            let f = &parsed.files[i];
            f.install_tags.is_empty() || f.install_tags.iter().any(|t| tags.contains(t))
        })
        .collect();
    if tags.is_empty() || wanted.is_empty() {
        wanted = required;
    }

    let on_disk = |i: usize| -> bool {
        let f = &parsed.files[i];
        let path = install_dir.join(f.filename.replace('\\', "/"));
        let Ok(meta) = std::fs::metadata(&path) else { return false };
        if meta.len() != f.file_size() {
            return false;
        }
        let Some(expected) = f.sha1 else { return true };
        let Ok(mut file) = std::fs::File::open(&path) else { return false };
        let mut hasher = Sha1::new();
        let mut buf = vec![0u8; 1 << 20];
        loop {
            match file.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => hasher.update(&buf[..n]),
                Err(_) => return false,
            }
        }
        hasher.finalize().as_slice() == expected
    };

    let total: u64 = wanted.iter().map(|&i| parsed.files[i].file_size()).sum();
    let pending: Vec<usize> = wanted.iter().copied().filter(|&i| !on_disk(i)).collect();
    let bytes: u64 = pending.iter().map(|&i| parsed.files[i].file_size()).sum();
    let json = serde_json::json!({ "pending": pending, "files": wanted.len(), "bytes": bytes, "total": total });
    CString::new(json.to_string()).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// Frees a string returned by this library.
///
/// # Safety
/// `s` must come from this library and be freed once.
#[no_mangle]
pub unsafe extern "C" fn gn_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}

/// Amazon: turns `manifest.proto` into the plan `gn_amazon_start` takes, as GameNative's
/// `AmazonManifest.parse` + `AmazonDownloadManager` do. Files are fetched from
/// `<download_url>/files/<hash hex>`, keeping the signed query string.
///
/// Returns JSON `{"plan":"<plan json>","files":n,"bytes":total}` to free with `gn_string_free`,
/// or JSON `{"error":"…"}` when the manifest cannot be read.
///
/// # Safety
/// Pointers must be valid for the given lengths for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn gn_amazon_plan(
    manifest: *const u8,
    manifest_len: usize,
    download_url: *const c_char,
) -> *mut c_char {
    let result = if manifest.is_null() {
        Err("empty manifest".to_string())
    } else {
        amazon_manifest::plan(std::slice::from_raw_parts(manifest, manifest_len), &string(download_url))
    };
    let json = match result {
        Ok((plan, files, bytes)) => serde_json::json!({ "plan": plan, "files": files, "bytes": bytes }),
        Err(error) => serde_json::json!({ "error": error }),
    };
    CString::new(json.to_string()).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// `AmazonManifest.kt`: a big-endian header length, a protobuf header naming the compression,
/// then the (optionally LZMA/XZ) protobuf body of packages → files.
mod amazon_manifest {
    struct Reader<'a> {
        bytes: &'a [u8],
        pos: usize,
    }

    impl<'a> Reader<'a> {
        fn new(bytes: &'a [u8]) -> Self {
            Reader { bytes, pos: 0 }
        }

        fn done(&self) -> bool {
            self.pos >= self.bytes.len()
        }

        fn varint(&mut self) -> Result<u64, String> {
            let mut result = 0u64;
            let mut shift = 0;
            loop {
                let b = *self.bytes.get(self.pos).ok_or("EOF in varint")?;
                self.pos += 1;
                result |= ((b & 0x7F) as u64) << shift;
                if b & 0x80 == 0 {
                    return Ok(result);
                }
                shift += 7;
                if shift > 63 {
                    return Err("varint too large".into());
                }
            }
        }

        fn bytes(&mut self) -> Result<&'a [u8], String> {
            let len = self.varint()? as usize;
            let end = self.pos.checked_add(len).filter(|e| *e <= self.bytes.len()).ok_or("EOF in field")?;
            let out = &self.bytes[self.pos..end];
            self.pos = end;
            Ok(out)
        }

        fn skip(&mut self, wire: u64) -> Result<(), String> {
            match wire {
                0 => self.varint().map(|_| ()),
                1 => { self.pos += 8; Ok(()) }
                2 => self.bytes().map(|_| ()),
                5 => { self.pos += 4; Ok(()) }
                _ => Err(format!("unknown wire type {wire}")),
            }
        }

        /// Next (field, wire type), or None at the end.
        fn tag(&mut self) -> Result<Option<(u64, u64)>, String> {
            if self.done() {
                return Ok(None);
            }
            let tag = self.varint()?;
            Ok(Some((tag >> 3, tag & 7)))
        }
    }

    fn compression(header: &[u8]) -> Result<u64, String> {
        let mut r = Reader::new(header);
        while let Some((field, wire)) = r.tag()? {
            if field == 1 && wire == 2 {
                let mut inner = Reader::new(r.bytes()?);
                if let Some((1, 0)) = inner.tag()? {
                    return inner.varint();
                }
                return Ok(0);
            }
            r.skip(wire)?;
        }
        Ok(0)
    }

    fn decompress(body: &[u8]) -> Result<Vec<u8>, String> {
        let mut out = Vec::new();
        let mut input = std::io::BufReader::new(body);
        if body.len() >= 6 && body[0] == 0xFD && body[1] == b'7' {
            lzma_rs::xz_decompress(&mut input, &mut out).map_err(|e| format!("xz: {e:?}"))?;
        } else {
            lzma_rs::lzma_decompress(&mut input, &mut out).map_err(|e| format!("lzma: {e:?}"))?;
        }
        Ok(out)
    }

    fn append_path(base: &str, segment: &str) -> String {
        match base.find('?') {
            Some(q) => format!("{}/{}{}", &base[..q], segment, &base[q..]),
            None => format!("{base}/{segment}"),
        }
    }

    pub fn plan(content: &[u8], download_url: &str) -> Result<(String, usize, u64), String> {
        if content.len() <= 4 {
            return Err(format!("manifest too short: {} bytes", content.len()));
        }
        let header_size = u32::from_be_bytes([content[0], content[1], content[2], content[3]]) as usize;
        if 4 + header_size > content.len() {
            return Err(format!("invalid header size {header_size}"));
        }
        let header = &content[4..4 + header_size];
        let body = &content[4 + header_size..];
        let manifest = if compression(header)? == 1 { decompress(body)? } else { body.to_vec() };

        let mut entries = Vec::new();
        let mut total = 0u64;
        let mut r = Reader::new(&manifest);
        while let Some((field, wire)) = r.tag()? {
            if !(field == 1 && wire == 2) {
                r.skip(wire)?;
                continue;
            }
            let mut package = Reader::new(r.bytes()?);
            while let Some((field, wire)) = package.tag()? {
                if !(field == 2 && wire == 2) {
                    package.skip(wire)?;
                    continue;
                }
                let mut file = Reader::new(package.bytes()?);
                let (mut path, mut size, mut algorithm, mut hash) = (String::new(), 0u64, 0u64, Vec::new());
                while let Some((field, wire)) = file.tag()? {
                    match (field, wire) {
                        (1, 2) => path = String::from_utf8_lossy(file.bytes()?).into_owned(),
                        (3, 0) => size = file.varint()?,
                        (5, 2) => {
                            let mut h = Reader::new(file.bytes()?);
                            while let Some((field, wire)) = h.tag()? {
                                match (field, wire) {
                                    (1, 0) => algorithm = h.varint()?,
                                    (2, 2) => hash = h.bytes()?.to_vec(),
                                    _ => h.skip(wire)?,
                                }
                            }
                        }
                        _ => file.skip(wire)?,
                    }
                }
                let rel = path.replace('\\', "/");
                if rel.is_empty() || rel.starts_with('/') || rel.split('/').any(|p| p == "..") {
                    return Err(format!("manifest contains unsafe path: {rel}"));
                }
                let hex: String = hash.iter().map(|b| format!("{b:02x}")).collect();
                total += size;
                entries.push(serde_json::json!({
                    "relPath": rel,
                    "url": append_path(download_url, &format!("files/{hex}")),
                    "size": size,
                    "sha256hex": if algorithm == 0 { hex.clone() } else { String::new() },
                }));
            }
        }
        if entries.is_empty() {
            return Err("manifest contains no files".into());
        }
        let count = entries.len();
        Ok((serde_json::Value::Array(entries).to_string(), count, total))
    }
}

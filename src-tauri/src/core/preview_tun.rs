//! Windows Flutter preview lifetime for the existing elevated core helper.

use crate::core::{elevate::ElevatedChild, kind::CoreKind, paths};
use std::ffi::{c_void, OsStr};
use std::io;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle, RawHandle};
use std::path::Path;
use std::process::Child;
use std::ptr;
use std::sync::atomic::{AtomicU32, Ordering};

pub(super) const LIFETIME_MARKER: &str = "--preview-lifetime";
const EVENT_PREFIX: &str = "Local\\Satelite.FlutterPreview.Tun.Stop.";
const EVENT_MODIFY_STATE: u32 = 0x0002;
const CREATE_EVENT_MANUAL_RESET: u32 = 0x0001;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const SYNCHRONIZE: u32 = 0x0010_0000;
const ERROR_ALREADY_EXISTS: i32 = 183;
const WAIT_TIMEOUT: u32 = 258;
const WAIT_FAILED: u32 = u32::MAX;
const INFINITE: u32 = u32::MAX;
const STOP_TIMEOUT_MS: u32 = 4_000;

#[repr(C)]
#[derive(Default)]
struct FileTime {
    low: u32,
    high: u32,
}

#[link(name = "kernel32")]
extern "system" {
    fn CreateEventExW(attrs: *const c_void, name: *const u16, flags: u32, access: u32)
        -> RawHandle;
    fn SetLastError(code: u32);
    fn SetEvent(event: RawHandle) -> i32;
    fn OpenEventW(access: u32, inherit: i32, name: *const u16) -> RawHandle;
    fn OpenProcess(access: u32, inherit: i32, pid: u32) -> RawHandle;
    fn GetCurrentProcess() -> RawHandle;
    fn GetProcessTimes(
        process: RawHandle,
        creation: *mut FileTime,
        exit: *mut FileTime,
        kernel: *mut FileTime,
        user: *mut FileTime,
    ) -> i32;
    fn WaitForMultipleObjects(
        count: u32,
        handles: *const RawHandle,
        wait_all: i32,
        timeout_ms: u32,
    ) -> u32;
}

pub(super) struct StopEvent(OwnedHandle);

impl StopEvent {
    fn signal(&self) -> io::Result<()> {
        if unsafe { SetEvent(self.0.as_raw_handle()) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
}

impl Drop for StopEvent {
    fn drop(&mut self) {
        // Also cover a launch that returned an error after starting the helper.
        if let Err(error) = self.signal() {
            crate::app_log::warn("core", format!("发送预览 TUN 停止事件失败：{error}"));
        }
    }
}

pub(super) fn create_stop_event(args: &str) -> io::Result<(StopEvent, String)> {
    static NEXT_EVENT: AtomicU32 = AtomicU32::new(0);
    let sequence = NEXT_EVENT.fetch_add(1, Ordering::Relaxed);
    let secret = crate::config::generate_api_secret();
    let event_name = format!("{EVENT_PREFIX}{secret}-{sequence:08x}");
    let wide = wide_name(&event_name);
    let pid = std::process::id();
    let creation = process_creation_time(unsafe { GetCurrentProcess() })?;

    // Null security attributes give a noninheritable handle and the creator's
    // default DACL. The event starts nonsignaled and stays set once stopped.
    let raw = unsafe {
        SetLastError(0);
        CreateEventExW(
            ptr::null(),
            wide.as_ptr(),
            CREATE_EVENT_MANUAL_RESET,
            EVENT_MODIFY_STATE,
        )
    };
    let status = io::Error::last_os_error();
    if raw.is_null() {
        return Err(status);
    }
    // CreateEventExW returned an owned event handle, even on a name collision.
    let handle = unsafe { OwnedHandle::from_raw_handle(raw) };
    if status.raw_os_error() == Some(ERROR_ALREADY_EXISTS) {
        // Drop the raw owned handle without setting someone else's event.
        return Err(status);
    }
    Ok((
        StopEvent(handle),
        format!("{args} {LIFETIME_MARKER} {pid} {creation} {event_name}"),
    ))
}

pub(super) struct Elevation {
    stop_event: StopEvent,
    helper: ElevatedChild,
}

impl std::fmt::Debug for Elevation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Elevation")
            .field("pid", &self.pid())
            .finish_non_exhaustive()
    }
}

impl Elevation {
    pub(super) fn new(stop_event: StopEvent, helper: ElevatedChild) -> Self {
        Self { stop_event, helper }
    }

    pub(super) fn pid(&self) -> u32 {
        self.helper.pid
    }

    pub(super) fn signal_stop(&self) -> io::Result<()> {
        self.stop_event.signal()
    }

    pub(super) fn exited(&self) -> io::Result<bool> {
        Ok(wait_any(&[self.helper.handle], 0)?.is_some())
    }

    pub(super) fn exit_code(&self) -> Option<u32> {
        self.helper.wait_for_exit(0).ok()
    }

    pub(super) fn stop(&self) -> io::Result<()> {
        self.signal_stop()?;
        // ShellExecuteEx's original process handle pins the PID identity.
        if wait_any(&[self.helper.handle], STOP_TIMEOUT_MS)?.is_none() {
            return Err(io::Error::new(io::ErrorKind::TimedOut, "等待助手退出超时"));
        }
        Ok(())
    }
}

pub(super) struct Owner {
    stop_event: OwnedHandle,
    process: OwnedHandle,
}

impl Owner {
    pub(super) fn open(pid: &OsStr, creation: &OsStr, event: &OsStr) -> io::Result<Self> {
        let pid = pid
            .to_str()
            .and_then(|pid| pid.parse::<u32>().ok())
            .filter(|&pid| pid != 0 && pid != std::process::id())
            .ok_or_else(|| invalid_input("invalid preview owner PID"))?;
        let creation = creation
            .to_str()
            .and_then(|time| time.parse::<u64>().ok())
            .ok_or_else(|| invalid_input("invalid preview owner creation time"))?;
        let event = event
            .to_str()
            .filter(|event| is_stop_event_name(event))
            .ok_or_else(|| invalid_input("invalid preview stop event name"))?;

        let raw = unsafe { OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        let process =
            checked_handle(raw).map_err(|e| io::Error::other(format!("OpenProcess: {e}")))?;
        if process_creation_time(process.as_raw_handle())? != creation {
            return Err(invalid_input("preview owner PID was reused"));
        }
        let wide = wide_name(event);
        let raw = unsafe { OpenEventW(SYNCHRONIZE, 0, wide.as_ptr()) };
        let stop_event =
            checked_handle(raw).map_err(|e| io::Error::other(format!("OpenEventW: {e}")))?;
        let owner = Self {
            stop_event,
            process,
        };
        owner.check_active()?;
        Ok(owner)
    }

    pub(super) fn check_active(&self) -> io::Result<()> {
        if wait_any(
            &[
                self.stop_event.as_raw_handle(),
                self.process.as_raw_handle(),
            ],
            0,
        )?
        .is_some()
        {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "preview owner stopped",
            ));
        }
        Ok(())
    }

    pub(super) fn wait_for_core(&self, child: &mut Child) -> io::Result<i32> {
        let handles = [
            self.stop_event.as_raw_handle(),
            self.process.as_raw_handle(),
            child.as_raw_handle(),
        ];
        match wait_any(&handles, INFINITE) {
            Ok(Some(2)) => Ok(child.wait()?.code().unwrap_or(1)),
            Ok(Some(_)) => {
                stop_core(child)?;
                Ok(0)
            }
            result => {
                // A wait failure must still tear down the owned child. The job
                // also closes when this helper exits, including if killing fails.
                let wait_error = result
                    .err()
                    .unwrap_or_else(|| io::Error::other("infinite wait timed out"));
                if let Err(stop_error) = stop_core(child) {
                    return Err(io::Error::other(format!(
                        "{wait_error}; stop core: {stop_error}"
                    )));
                }
                Err(wait_error)
            }
        }
    }
}

pub(super) fn is_core_path(binary: &Path, log_dir: &Path, kind: CoreKind) -> bool {
    // Accept the existing preview layout, including the bundled-core fallback.
    // Keep Command::new restricted to core paths rather than a generic runner.
    if !binary.is_absolute()
        || !log_dir.is_absolute()
        || log_dir.file_name() != Some(OsStr::new("logs"))
    {
        return false;
    }
    let staged = log_dir
        .parent()
        .is_some_and(|data| paths::core_bin_path(data, kind) == binary);
    if staged {
        return true;
    }
    let Ok(exe) = std::env::current_exe() else {
        return false;
    };
    paths::bundled_core_candidates(exe.parent(), kind)
        .iter()
        .any(|path| path == binary)
}

pub(super) fn stop_core(child: &mut Child) -> io::Result<()> {
    if let Err(error) = child.kill() {
        // A natural exit can win the race with a stop signal.
        if child.try_wait()?.is_none() {
            return Err(error);
        }
    }
    child.wait().map(|_| ())
}

fn is_stop_event_name(name: &str) -> bool {
    name.strip_prefix(EVENT_PREFIX)
        .and_then(|suffix| suffix.split_once('-'))
        .is_some_and(|(secret, sequence)| {
            secret.len() == 32
                && sequence.len() == 8
                && secret
                    .bytes()
                    .chain(sequence.bytes())
                    .all(|c| c.is_ascii_hexdigit())
        })
}

fn wide_name(name: &str) -> Vec<u16> {
    name.encode_utf16().chain(std::iter::once(0)).collect()
}

fn invalid_input(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn checked_handle(raw: RawHandle) -> io::Result<OwnedHandle> {
    if raw.is_null() {
        return Err(io::Error::last_os_error());
    }
    // The caller transfers a fresh, non-null Win32 handle (null on failure).
    Ok(unsafe { OwnedHandle::from_raw_handle(raw) })
}

fn process_creation_time(handle: RawHandle) -> io::Result<u64> {
    let mut creation = FileTime::default();
    let mut exit = FileTime::default();
    let mut kernel = FileTime::default();
    let mut user = FileTime::default();
    if unsafe { GetProcessTimes(handle, &mut creation, &mut exit, &mut kernel, &mut user) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok((u64::from(creation.high) << 32) | u64::from(creation.low))
}

fn wait_any(handles: &[RawHandle], timeout_ms: u32) -> io::Result<Option<u32>> {
    let count = handles.len() as u32;
    // All handles are waitable, and their owners outlive this call.
    match unsafe { WaitForMultipleObjects(count, handles.as_ptr(), 0, timeout_ms) } {
        WAIT_TIMEOUT => Ok(None),
        WAIT_FAILED => Err(io::Error::last_os_error()),
        index if index < count => Ok(Some(index)),
        result => Err(io::Error::other(format!(
            "unexpected wait result {result:#x}"
        ))),
    }
}

#[link(name = "iphlpapi")]
extern "system" {
    fn GetExtendedTcpTable(
        table: *mut c_void,
        size: *mut u32,
        order: i32,
        family: u32,
        class: i32,
        reserved: u32,
    ) -> u32;
}

pub(super) fn has_tcp_listener(port: u16) -> io::Result<bool> {
    const AF_INET: u32 = 2;
    const AF_INET6: u32 = 23;
    // MIB_TCPROW_OWNER_PID and MIB_TCP6ROW_OWNER_PID, in DWORDs.
    Ok(tcp_table_has_port(port, AF_INET, 6, 2)? || tcp_table_has_port(port, AF_INET6, 14, 5)?)
}

fn tcp_table_has_port(
    port: u16,
    family: u32,
    row_words: usize,
    port_word: usize,
) -> io::Result<bool> {
    const TCP_TABLE_OWNER_PID_LISTENER: i32 = 3;
    const ERROR_INSUFFICIENT_BUFFER: u32 = 122;
    const WORD_BYTES: usize = std::mem::size_of::<u32>();
    let mut table = Vec::<u32>::new();
    for _ in 0..3 {
        let mut size = (table.len() * WORD_BYTES) as u32;
        let buffer = if table.is_empty() {
            ptr::null_mut()
        } else {
            table.as_mut_ptr().cast()
        };
        match unsafe {
            GetExtendedTcpTable(
                buffer,
                &mut size,
                0,
                family,
                TCP_TABLE_OWNER_PID_LISTENER,
                0,
            )
        } {
            ERROR_INSUFFICIENT_BUFFER => table.resize((size as usize).div_ceil(WORD_BYTES), 0),
            0 => {
                let (count, payload) = table
                    .split_first()
                    .ok_or_else(|| io::Error::other("missing TCP table header"))?;
                let mut rows = payload.chunks_exact(row_words);
                if rows.len() < *count as usize {
                    return Err(io::Error::other("truncated TCP table"));
                }
                return Ok(rows
                    .by_ref()
                    .take(*count as usize)
                    .any(|row| u16::from_be(row[port_word] as u16) == port));
            }
            error => return Err(io::Error::from_raw_os_error(error as i32)),
        }
    }
    Err(io::Error::other("TCP table changed during the query"))
}

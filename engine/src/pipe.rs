//! The Windows counterpart of the Unix socket: a named pipe owned by the running Blueski app.
use std::ffi::c_void;
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::Arc;
use std::time::{Duration, Instant};

const BUSY: i32 = 231;
/// The app may learn who is calling but cannot act as them.
const IDENTIFICATION: u32 = 0x0001_0000;
const OVERLAPPED: u32 = 0x4000_0000;
const IO_PENDING: i32 = 997;
const WAIT_OBJECT_0: u32 = 0;

#[repr(C)]
#[derive(Default)]
struct Overlapped {
    internal: usize,
    internal_high: usize,
    offset: u32,
    offset_high: u32,
    event: usize,
}

#[link(name = "advapi32")]
extern "system" {
    fn GetUserNameW(buf: *mut u16, len: *mut u32) -> i32;
}
#[link(name = "kernel32")]
extern "system" {
    fn CreateEventW(
        attrs: *const c_void,
        manual: i32,
        initial: i32,
        name: *const u16,
    ) -> *mut c_void;
    fn ReadFile(h: *mut c_void, buf: *mut u8, n: u32, got: *mut u32, o: *mut Overlapped) -> i32;
    fn WriteFile(h: *mut c_void, buf: *const u8, n: u32, got: *mut u32, o: *mut Overlapped) -> i32;
    fn GetOverlappedResult(h: *mut c_void, o: *mut Overlapped, got: *mut u32, wait: i32) -> i32;
    fn CancelIoEx(h: *mut c_void, o: *mut Overlapped) -> i32;
    fn WaitForSingleObject(h: *mut c_void, ms: u32) -> u32;
}

/// Must match `pipe_name` in the Windows app.
pub fn name() -> io::Result<String> {
    let mut buf = [0u16; 257];
    let mut len = buf.len() as u32;
    if unsafe { GetUserNameW(buf.as_mut_ptr(), &mut len) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let user = String::from_utf16_lossy(&buf[..len.saturating_sub(1) as usize]).to_lowercase();
    let safe: String = user
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { '_' })
        .collect();
    Ok(format!(r"\\.\pipe\blueski-agent-{safe}"))
}

pub struct Pipe {
    file: Arc<File>,
    stop: Arc<AtomicBool>,
    read_timeout: Duration,
    write_timeout: Duration,
}

impl Pipe {
    pub fn connect() -> io::Result<Self> {
        let name = name()?;
        let end = Instant::now() + Duration::from_secs(1);
        loop {
            match OpenOptions::new()
                .read(true)
                .write(true)
                .custom_flags(OVERLAPPED)
                .security_qos_flags(IDENTIFICATION)
                .open(&name)
            {
                Err(e) if e.raw_os_error() == Some(BUSY) && Instant::now() < end => {
                    std::thread::sleep(Duration::from_millis(30))
                }
                r => {
                    let second = Duration::from_secs(1);
                    return r.map(|f| Self {
                        file: Arc::new(f),
                        stop: Arc::default(),
                        read_timeout: second,
                        write_timeout: second,
                    });
                }
            }
        }
    }
    pub fn try_clone(&self) -> io::Result<Self> {
        Ok(Self {
            file: self.file.clone(),
            stop: self.stop.clone(),
            read_timeout: self.read_timeout,
            write_timeout: self.write_timeout,
        })
    }
    pub fn set_read_timeout(&mut self, t: Option<Duration>) -> io::Result<()> {
        self.read_timeout = t.unwrap_or(Duration::MAX);
        Ok(())
    }
    pub fn set_write_timeout(&mut self, t: Option<Duration>) -> io::Result<()> {
        self.write_timeout = t.unwrap_or(Duration::MAX);
        Ok(())
    }
    /// Ends the request that is waiting on this pipe.
    pub fn cancel(&self) {
        self.stop.store(true, SeqCst);
    }

    fn transfer(
        &self,
        limit: Duration,
        start: impl FnOnce(*mut c_void, *mut Overlapped) -> i32,
    ) -> io::Result<usize> {
        let h = self.file.as_raw_handle().cast::<c_void>();
        let event = unsafe { CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) };
        if event.is_null() {
            return Err(io::Error::last_os_error());
        }
        let _close = unsafe { OwnedHandle::from_raw_handle(event.cast()) };
        let mut o = Overlapped {
            event: event as usize,
            ..Default::default()
        };
        let mut got = 0u32;
        let began = Instant::now();
        if start(h, &mut o) == 0 {
            let e = io::Error::last_os_error();
            if e.raw_os_error() != Some(IO_PENDING) {
                return Err(e);
            }
            while unsafe { WaitForSingleObject(event, 50) } != WAIT_OBJECT_0 {
                if self.stop.load(SeqCst) || began.elapsed() > limit {
                    // The buffer must stay valid until Windows confirms it has let go.
                    unsafe {
                        CancelIoEx(h, &mut o);
                        GetOverlappedResult(h, &mut o, &mut got, 1);
                    }
                    return Err(io::Error::new(io::ErrorKind::TimedOut, "stopped"));
                }
            }
        }
        if unsafe { GetOverlappedResult(h, &mut o, &mut got, 1) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(got as usize)
    }
}

impl Read for Pipe {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let (p, n) = (buf.as_mut_ptr(), buf.len().min(1 << 20) as u32);
        match self.transfer(self.read_timeout, |h, o| unsafe {
            ReadFile(h, p, n, std::ptr::null_mut(), o)
        }) {
            // The app closing its end is a normal end of message.
            Err(e) if e.raw_os_error() == Some(109) => Ok(0),
            r => r,
        }
    }
}
impl Write for Pipe {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let (p, n) = (buf.as_ptr(), buf.len().min(1 << 20) as u32);
        self.transfer(self.write_timeout, |h, o| unsafe {
            WriteFile(h, p, n, std::ptr::null_mut(), o)
        })
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

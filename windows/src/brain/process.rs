//! Running command-line AI tools hidden, and making sure they never outlive Blueski.
use std::path::{Path, PathBuf};
use std::process::Stdio;
use tokio::process::{Child, Command};
use windows::Win32::Foundation::{CloseHandle, HANDLE};
use windows::Win32::System::JobObjects::*;

const NO_WINDOW: u32 = 0x0800_0000;

pub fn locate(name: &str) -> Option<PathBuf> {
    let env = |k: &str| std::env::var_os(k).map(PathBuf::from);
    let mut dirs: Vec<PathBuf> = std::env::var_os("PATH").map(|p| std::env::split_paths(&p).collect()).unwrap_or_default();
    dirs.extend(env("APPDATA").map(|p| p.join("npm")));
    dirs.extend(env("USERPROFILE").map(|p| p.join(".local\\bin")));
    dirs.extend(env("LOCALAPPDATA").map(|p| p.join("Microsoft\\WinGet\\Links")));
    dirs.iter()
        // A relative PATH entry would run whatever sits in the current folder.
        .filter(|d| d.is_absolute())
        .flat_map(|d| ["exe", "cmd"].map(|x| d.join(format!("{name}.{x}"))))
        .find(|p| p.is_file())
}

/// Ends the whole process tree when dropped, or if Blueski itself crashes.
pub struct Job(HANDLE);
unsafe impl Send for Job {}
unsafe impl Sync for Job {}

impl Job {
    fn new() -> Option<Self> {
        unsafe {
            let job = Self(CreateJobObjectW(None, None).ok()?);
            let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(job.0, JobObjectExtendedLimitInformation, &info as *const _ as *const _, size_of_val(&info) as u32).ok()?;
            Some(job)
        }
    }
}
impl Drop for Job {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

/// What a tool prints, for questions such as `--help`.
pub async fn output(exe: &Path, args: &[&str]) -> Option<String> {
    let args: Vec<String> = args.iter().map(|s| s.to_string()).collect();
    let (mut child, _job) = spawn(exe, &args).ok()?;
    drop(child.stdin.take());
    let mut text = String::new();
    let mut out = child.stdout.take()?;
    let read = tokio::io::AsyncReadExt::read_to_string(&mut out, &mut text);
    tokio::time::timeout(std::time::Duration::from_secs(15), read).await.ok()?.ok()?;
    Some(text)
}

/// Starts a tool with piped input and output, away from the user's files and without their API keys.
pub fn spawn(exe: &Path, args: &[String]) -> Result<(Child, Option<Job>), String> {
    let mut cmd = Command::new(exe);
    cmd.args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true).creation_flags(NO_WINDOW);
    let cwd = crate::settings::data_dir().join("workspace");
    let _ = std::fs::create_dir_all(&cwd);
    cmd.current_dir(&cwd);
    for (k, _) in std::env::vars_os() {
        let name = k.to_string_lossy().to_uppercase();
        // Subscriptions are used through the tool's own sign-in, and a parent Claude session must not leak in.
        if name.ends_with("_API_KEY") || name.starts_with("CLAUDECODE") || name.starts_with("CLAUDE_CODE_") || name == "ANTHROPIC_AUTH_TOKEN" || name == "ANTHROPIC_BASE_URL" {
            cmd.env_remove(&k);
        }
    }
    let child = cmd.spawn().map_err(|e| format!("Couldn’t start {}: {e}", exe.file_name().unwrap_or_default().to_string_lossy()))?;
    let job = Job::new();
    if let (Some(j), Some(h)) = (&job, child.raw_handle()) {
        unsafe {
            let _ = AssignProcessToJobObject(j.0, HANDLE(h as *mut _));
        }
    }
    Ok((child, job))
}

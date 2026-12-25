//! API keys in Windows Credential Manager. Keys are never written anywhere else.
use super::wide;
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Security::Credentials::*;

fn name(account: &str) -> Vec<u16> {
    wide(&format!("Blueski/{account}"))
}

pub fn save(account: &str, secret: &str) -> bool {
    let secret = secret.trim();
    if secret.is_empty() {
        return delete(account);
    }
    let (mut target, mut user) = (name(account), wide("Blueski"));
    let mut blob = secret.as_bytes().to_vec();
    let cred = CREDENTIALW {
        Type: CRED_TYPE_GENERIC,
        TargetName: PWSTR(target.as_mut_ptr()),
        UserName: PWSTR(user.as_mut_ptr()),
        CredentialBlobSize: blob.len() as u32,
        CredentialBlob: blob.as_mut_ptr(),
        Persist: CRED_PERSIST_LOCAL_MACHINE,
        ..Default::default()
    };
    unsafe { CredWriteW(&cred, 0).is_ok() }
}

pub fn load(account: &str) -> Option<String> {
    let target = name(account);
    let mut p: *mut CREDENTIALW = std::ptr::null_mut();
    unsafe {
        CredReadW(PCWSTR(target.as_ptr()), CRED_TYPE_GENERIC, None, &mut p).ok()?;
        let c = &*p;
        let bytes = std::slice::from_raw_parts(c.CredentialBlob, c.CredentialBlobSize as usize).to_vec();
        CredFree(p as *const _);
        String::from_utf8(bytes).ok().filter(|s| !s.is_empty())
    }
}

pub fn delete(account: &str) -> bool {
    let target = name(account);
    unsafe { CredDeleteW(PCWSTR(target.as_ptr()), CRED_TYPE_GENERIC, None).is_ok() || load(account).is_none() }
}

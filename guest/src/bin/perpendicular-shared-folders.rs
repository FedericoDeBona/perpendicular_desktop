#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn run() -> std::io::Result<std::process::ExitStatus> {
    use std::{
        ffi::OsString,
        io,
        os::windows::{ffi::OsStringExt, process::CommandExt},
        path::PathBuf,
        process::{Command, Stdio},
    };
    use windows::Win32::System::{
        SystemInformation::GetSystemDirectoryW, Threading::CREATE_NO_WINDOW,
    };

    let mut system = [0; 260];
    let length = unsafe { GetSystemDirectoryW(Some(&mut system)) } as usize;
    if length == 0 || length >= system.len() {
        return Err(io::Error::other(
            "Could not resolve the Windows system directory",
        ));
    }
    let powershell = PathBuf::from(OsString::from_wide(&system[..length]))
        .join(r"WindowsPowerShell\v1.0\powershell.exe");
    let script = std::env::current_exe()?.with_file_name("apply-shared-folders.ps1");
    Command::new(powershell)
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
        ])
        .arg(script)
        .creation_flags(CREATE_NO_WINDOW.0)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
}

fn main() {
    #[cfg(windows)]
    std::process::exit(run().ok().and_then(|status| status.code()).unwrap_or(1));
}

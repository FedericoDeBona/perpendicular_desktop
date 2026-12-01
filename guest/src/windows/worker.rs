use super::{
    Configuration, app_process, clipboard, cursor, display, display_topology, error, execute,
    identity,
    wire::{self, Outbox},
};
use serde_json::{Value, json};
use std::{
    io::Write,
    net::{SocketAddr, TcpStream},
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};
use windows::Win32::{
    System::{
        Com::{COINIT_APARTMENTTHREADED, CoCreateGuid, CoInitializeEx},
        Power::{ES_CONTINUOUS, ES_DISPLAY_REQUIRED, EXECUTION_STATE, SetThreadExecutionState},
    },
    UI::{
        HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext},
        WindowsAndMessaging::*,
    },
};

struct Worker {
    sid: String,
    session: u32,
    epoch: String,
    display_busy: Arc<AtomicBool>,
    graphics_busy: Arc<AtomicBool>,
    execution_busy: Arc<AtomicBool>,
    process_busy: Arc<AtomicBool>,
    display_observer: Option<display::Observer>,
}

fn state_directory() -> PathBuf {
    PathBuf::from(std::env::var_os("LOCALAPPDATA").unwrap_or_else(|| "C:\\Windows\\Temp".into()))
        .join("Perpendicular Restart")
}
fn log(message: impl std::fmt::Display) {
    let path = state_directory().join("worker.log");
    let _ = std::fs::create_dir_all(path.parent().unwrap());
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    {
        let _ = writeln!(file, "{message}");
    }
}

// Keep the Windows display available while the host is connected. Restore
// the worker thread's previous power requirements on every disconnect.
struct ConnectedDisplay(EXECUTION_STATE);
impl ConnectedDisplay {
    fn acquire() -> Option<Self> {
        let previous = unsafe { SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED) };
        if previous.0 == 0 {
            log("Display request unavailable for host connection");
            None
        } else {
            log("Display required for host connection");
            Some(Self(previous))
        }
    }
}
impl Drop for ConnectedDisplay {
    fn drop(&mut self) {
        let restored = unsafe { SetThreadExecutionState(self.0 | ES_CONTINUOUS) }.0 != 0;
        log(format!("Host display request released restored={restored}"));
    }
}

pub fn run(path: &Path) -> Result<(), String> {
    let config: Configuration =
        serde_json::from_slice(&std::fs::read(path).map_err(error)?).map_err(error)?;
    if config.token.len() != 64 || config.port < 1024 {
        return Err("Invalid connection configuration".into());
    }
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED)
            .ok()
            .map_err(error)?;
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    let (sid, session) = identity::current()?;
    let epoch = unsafe { format!("{:?}", CoCreateGuid().map_err(error)?) };
    let _gpu_log =
        match super::gpu_log::start(&state_directory().join(format!("gpu-driver-{epoch}.log"))) {
            Ok(sink) => Some(sink),
            Err(error) => {
                log(format!("GPU stderr diagnostics unavailable: {error}"));
                None
            }
        };
    let mut worker = Worker {
        sid,
        session,
        epoch,
        display_busy: Arc::new(AtomicBool::new(false)),
        graphics_busy: Arc::new(AtomicBool::new(false)),
        execution_busy: Arc::new(AtomicBool::new(false)),
        process_busy: Arc::new(AtomicBool::new(false)),
        display_observer: match display::Observer::new() {
            Ok(observer) => Some(observer),
            Err(error) => {
                log(format!("Display change notifications unavailable: {error}"));
                None
            }
        },
    };
    let endpoint: SocketAddr = format!("10.0.2.2:{}", config.port).parse().map_err(error)?;
    let mut delay = 1;
    loop {
        match TcpStream::connect_timeout(&endpoint, Duration::from_secs(3)) {
            Ok(stream) => {
                delay = 1;
                log("Host connected");
                if let Err(e) = worker.connected(stream, &config) {
                    log(e);
                }
            }
            Err(e) => {
                log(format!("Waiting for host: {e}"));
                delay = (delay * 2).min(8);
            }
        }
        std::thread::sleep(Duration::from_secs(delay));
    }
}

impl Worker {
    fn connected(&mut self, mut stream: TcpStream, config: &Configuration) -> Result<(), String> {
        let _display = ConnectedDisplay::acquire();
        stream.set_nodelay(true).map_err(error)?;
        stream
            .set_read_timeout(Some(Duration::from_secs(8)))
            .map_err(error)?;
        let outbox = Outbox::new();
        let writer = stream.try_clone().map_err(error)?;
        let sender = outbox.clone();
        std::thread::spawn(move || sender.writer(writer));
        let capabilities = json!({
            "desktopOnly":true,"displayInfo":true,"displayTopology":true,"driverInfo":true,
            "graphicsInfo":true,"displayConfigure":true,"processControl":true,
            "clipboard":true,"clipboardTextBytes":262144,"memoryStatus":true,"execute":true,
            "executeTimeoutSeconds":60,"executeOutputBytes":65536,"desktopCursor":true,
            "desktopCursorCompositorRefresh":true,"desktopScaleAfterModeset":true,
            "displayEvents":self.display_observer.is_some()
        });
        outbox.control(
            json!({"type":"hello","protocol":1,"token":config.token,"epoch":self.epoch,
            "sid":self.sid,"session":self.session,"version":env!("CARGO_PKG_VERSION"),"capabilities":capabilities}),
        );
        let (sender, receiver) = mpsc::sync_channel(128);
        let state = outbox.clone();
        std::thread::spawn(move || {
            let mut cursor_monitor = None;
            while state.connected.load(Ordering::Acquire) {
                match wire::read(&mut stream) {
                    Ok(value) if value["operation"] == "desktop_cursor" => {
                        if let (Some(lease), Some(active)) =
                            (value["lease"].as_str(), value["active"].as_bool())
                        {
                            if lease.len() == 32
                                && lease.bytes().all(|byte| byte.is_ascii_hexdigit())
                            {
                                if active || cursor_monitor.is_some() {
                                    cursor_monitor
                                        .get_or_insert_with(|| {
                                            cursor::Monitor::start(state.clone())
                                        })
                                        .update(lease, active);
                                }
                            }
                        }
                    }
                    Ok(value) => {
                        if sender.send(value).is_err() {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }
            state.disconnect();
        });
        let diagnostic_busy = Arc::new(AtomicBool::new(false));
        while outbox.connected.load(Ordering::Acquire) {
            // Periodically pump the Windows display-change observer. Incoming
            // control commands wake the worker immediately.
            if let Ok(command) = receiver.recv_timeout(Duration::from_millis(500)) {
                let request = command["request"].clone();
                if command["operation"] == "heartbeat" {
                    continue;
                }
                if command["operation"] == "process_list"
                    || command["operation"] == "process_terminate"
                {
                    if self.process_busy.swap(true, Ordering::AcqRel) {
                        outbox.control(json!({"type":"reply","request":request,"ok":false,"message":"Process query already running"}));
                    } else {
                        let sender = outbox.clone();
                        let busy = self.process_busy.clone();
                        let sid = self.sid.clone();
                        let session = self.session;
                        std::thread::spawn(move || {
                            let result = if command["operation"] == "process_list" {
                                app_process::list(&sid, session)
                            } else {
                                (|| {
                                    let pid = command["pid"]
                                        .as_u64()
                                        .and_then(|p| u32::try_from(p).ok())
                                        .ok_or("Invalid process ID")?;
                                    let creation = command["creation"]
                                        .as_str()
                                        .and_then(|s| s.parse().ok())
                                        .ok_or("Missing process creation identity")?;
                                    app_process::terminate(pid, creation, &sid, session)
                                })()
                            };
                            busy.store(false, Ordering::Release);
                            sender.control(match result {
                                Ok(value) => json!({"type":"reply","request":request,"ok":true,"result":value}),
                                Err(message) => json!({"type":"reply","request":request,"ok":false,"message":message}),
                            });
                        });
                    }
                    continue;
                }
                if command["operation"] == "memory_status" {
                    outbox.control(match super::memory::status() {
                        Ok(value) => {
                            json!({"type":"reply","request":request,"ok":true,"result":value})
                        }
                        Err(message) => {
                            json!({"type":"reply","request":request,"ok":false,"message":message})
                        }
                    });
                    continue;
                }
                if command["operation"] == "execute" {
                    if self.execution_busy.swap(true, Ordering::AcqRel) {
                        outbox.control(json!({"type":"reply","request":request,"ok":false,"message":"A command is already running"}));
                    } else {
                        let sender = outbox.clone();
                        let busy = self.execution_busy.clone();
                        std::thread::spawn(move || {
                            let result = execute::run(&command);
                            busy.store(false, Ordering::Release);
                            sender.control(match result {
                                Ok(value) => json!({"type":"reply","request":request,"ok":true,"result":value}),
                                Err(message) => json!({"type":"reply","request":request,"ok":false,"message":message}),
                            });
                        });
                    }
                    continue;
                }
                if command["operation"] == "diagnostics"
                    || command["operation"] == "driver_info"
                    || command["operation"] == "display_info"
                    || command["operation"] == "graphics_info"
                    || command["operation"] == "display_configure"
                    || command["operation"] == "display_topology"
                    || command["operation"] == "display_layout"
                {
                    let graphics_request = command["operation"] == "graphics_info";
                    let driver_request = command["operation"] == "driver_info";
                    let configure_request = command["operation"] == "display_configure";
                    let topology_request = command["operation"] == "display_topology";
                    let layout_request = command["operation"] == "display_layout";
                    let display_request = command["operation"] == "display_info"
                        || configure_request
                        || topology_request
                        || layout_request;
                    let busy = if graphics_request {
                        self.graphics_busy.clone()
                    } else if display_request {
                        self.display_busy.clone()
                    } else {
                        diagnostic_busy.clone()
                    };
                    if busy.swap(true, Ordering::AcqRel) {
                        outbox.control(json!({"type":"reply","request":request,"ok":false,"message":"Diagnostics already running"}));
                    } else {
                        let sender = outbox.clone();
                        std::thread::spawn(move || {
                            let result = if driver_request {
                                super::drivers::devices().map(|devices| json!({"devices":devices}))
                            } else if graphics_request {
                                Ok(display::graphics())
                            } else if configure_request {
                                display::configure(&command)
                            } else if topology_request {
                                display_topology::snapshot()
                            } else if layout_request {
                                display_topology::configure(&command)
                            } else if display_request {
                                Ok(display::snapshot())
                            } else {
                                diagnostics()
                            };
                            // A reply authorizes the host's next operation.
                            // Release the completed operation before queuing it.
                            busy.store(false, Ordering::Release);
                            sender.control(match result{Ok(value)=>json!({"type":"reply","request":request,"ok":true,"result":value}),
                                Err(message)=>json!({"type":"reply","request":request,"ok":false,"message":message})});
                        });
                    }
                    continue;
                }
                let result = match command["operation"].as_str() {
                    Some("trial_clock") => Ok(clock()),
                    Some("desktop_clipboard") => desktop_clipboard(&command),
                    _ => Err("Unsupported operation".into()),
                };
                outbox.control(match result {
                    Ok(value) => json!({"type":"reply","request":request,"ok":true,"result":value}),
                    Err(message) => {
                        json!({"type":"reply","request":request,"ok":false,"message":message})
                    }
                });
            }
            unsafe {
                let mut message = MSG::default();
                while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
                    let _ = TranslateMessage(&message);
                    DispatchMessageW(&message);
                }
            }
            if self
                .display_observer
                .as_ref()
                .is_some_and(|observer| observer.take_changed())
            {
                outbox.control(json!({"type":"display_changed","epoch":self.epoch}));
            }
        }
        Err("Host disconnected".into())
    }
}

fn desktop_clipboard(value: &Value) -> Result<Value, String> {
    let foreground = unsafe { GetForegroundWindow() }.0 as usize;
    match value["action"].as_str() {
        Some("prepare") => Ok(json!({"sequence":clipboard::sequence(),"foreground":foreground})),
        Some("write") => {
            clipboard::write(value["text"].as_str().ok_or("Missing clipboard text")?)?;
            Ok(json!({}))
        }
        Some("read") => {
            let expected = value["foreground"]
                .as_u64()
                .ok_or("Missing clipboard focus")? as usize;
            if foreground == 0 || foreground != expected {
                return Err("Clipboard focus changed".into());
            }
            let previous = value["sequence"]
                .as_u64()
                .ok_or("Missing clipboard sequence")? as u32;
            let text = clipboard::read_after(previous)?;
            if unsafe { GetForegroundWindow() }.0 as usize != expected {
                return Err("Clipboard focus changed".into());
            }
            Ok(json!({"text":text}))
        }
        _ => Err("Unsupported clipboard action".into()),
    }
}

fn clock() -> Value {
    use windows::Win32::{
        Foundation::FILETIME,
        System::{
            Performance::{QueryPerformanceCounter, QueryPerformanceFrequency},
            Threading::{GetCurrentProcess, GetProcessTimes},
        },
    };

    let (mut counter, mut frequency) = (0, 0);
    let mut creation = FILETIME::default();
    let mut exit = FILETIME::default();
    let mut kernel = FILETIME::default();
    let mut user = FILETIME::default();
    let cpu = unsafe {
        let _ = QueryPerformanceCounter(&mut counter);
        let _ = QueryPerformanceFrequency(&mut frequency);
        GetProcessTimes(
            GetCurrentProcess(),
            &mut creation,
            &mut exit,
            &mut kernel,
            &mut user,
        )
    };
    let ticks =
        |time: FILETIME| (u64::from(time.dwHighDateTime) << 32) | u64::from(time.dwLowDateTime);
    json!({"qpc":counter,"frequency":frequency,"workerCPU100ns":cpu.ok().map(|_| ticks(kernel)+ticks(user))})
}

fn diagnostics() -> Result<Value, String> {
    use std::io::Read;
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};
    let mut child = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            include_str!("../../diagnostics.ps1"),
        ])
        .creation_flags(0x08000000)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(error)?;
    // Drain both pipes while PowerShell is running. A report larger than the
    // Windows pipe buffer must not block the child before the timeout check.
    let stdout = child.stdout.take().ok_or("Missing diagnostics output")?;
    let stderr = child
        .stderr
        .take()
        .ok_or("Missing diagnostics error output")?;
    fn read_output(stream: impl Read) -> std::io::Result<Vec<u8>> {
        let mut bytes = Vec::new();
        stream.take(131_073).read_to_end(&mut bytes)?;
        Ok(bytes)
    }
    let output_reader = std::thread::spawn(move || read_output(stdout));
    let error_reader = std::thread::spawn(move || read_output(stderr));
    let deadline = Instant::now() + Duration::from_secs(30);
    while child.try_wait().map_err(error)?.is_none() {
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            let _ = output_reader.join();
            let _ = error_reader.join();
            return Err("Diagnostics timed out".into());
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let status = child.wait().map_err(error)?;
    let output = output_reader
        .join()
        .map_err(|_| "Diagnostics reader failed")?
        .map_err(error)?;
    let errors = error_reader
        .join()
        .map_err(|_| "Diagnostics error reader failed")?
        .map_err(error)?;
    if output.len() > 131_072 || errors.len() > 131_072 {
        return Err("Windows diagnostics exceeded the report limit".into());
    }
    if !status.success() || output.is_empty() {
        return Err(format!(
            "Windows diagnostics unavailable: {}",
            String::from_utf8_lossy(&errors)
                .chars()
                .take(1200)
                .collect::<String>()
        ));
    }
    let text = String::from_utf8_lossy(&output);
    let mut report: Value =
        serde_json::from_str(text.trim_start_matches('\u{feff}').trim()).map_err(error)?;
    report["displayDevices"] = json!(super::drivers::devices()?);
    Ok(report)
}

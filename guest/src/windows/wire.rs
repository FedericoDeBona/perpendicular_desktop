use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    io::{Read, Write},
    net::TcpStream,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

pub struct Outbox {
    pending: Mutex<VecDeque<Value>>,
    wake: Condvar,
    pub connected: AtomicBool,
}

impl Outbox {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            pending: Mutex::new(VecDeque::new()),
            wake: Condvar::new(),
            connected: AtomicBool::new(true),
        })
    }

    pub fn control(&self, header: Value) {
        let mut pending = self.pending.lock().unwrap();
        if pending.len() >= 128 {
            self.disconnect();
            return;
        }
        pending.push_back(header);
        self.wake.notify_one();
    }

    pub fn disconnect(&self) {
        self.connected.store(false, Ordering::Release);
        self.wake.notify_one();
    }

    pub fn writer(self: Arc<Self>, mut stream: TcpStream) {
        let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
        while self.connected.load(Ordering::Acquire) {
            let header = {
                let pending = self.pending.lock().unwrap();
                let (mut pending, _) = self
                    .wake
                    .wait_timeout_while(pending, Duration::from_secs(2), |queue| {
                        queue.is_empty() && self.connected.load(Ordering::Acquire)
                    })
                    .unwrap();
                if !self.connected.load(Ordering::Acquire) {
                    break;
                }
                pending
                    .pop_front()
                    .unwrap_or_else(|| json!({"type":"heartbeat"}))
            };
            if send(&mut stream, &header).is_err() {
                self.disconnect();
            }
        }
        let _ = stream.shutdown(std::net::Shutdown::Both);
    }
}

fn send(stream: &mut TcpStream, header: &Value) -> std::io::Result<()> {
    let bytes = serde_json::to_vec(header)?;
    stream.write_all(&(bytes.len() as u32).to_le_bytes())?;
    stream.write_all(&bytes)
}

pub fn read(stream: &mut TcpStream) -> Result<Value, String> {
    let mut prefix = [0; 4];
    stream.read_exact(&mut prefix).map_err(super::error)?;
    let size = u32::from_le_bytes(prefix) as usize;
    if size == 0 || size > 1_048_576 {
        return Err("invalid command size".into());
    }
    let mut bytes = vec![0; size];
    stream.read_exact(&mut bytes).map_err(super::error)?;
    let value: Value = serde_json::from_slice(&bytes).map_err(super::error)?;
    if size > 16_384 && value["operation"] != "desktop_clipboard" {
        return Err("invalid command size".into());
    }
    Ok(value)
}

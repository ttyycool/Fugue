//! The CLI sends one JSON line per connection. Only the local user can
//! connect. All WebView2 access stays on the Agents window thread.
use serde_json::{json, Value};
use std::io;
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::windows::named_pipe::{NamedPipeServer, ServerOptions},
    sync::{mpsc, oneshot},
    time::{timeout, Duration},
};
use windows_sys::Win32::{
    Foundation::LocalFree,
    Security::{
        Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1},
        SECURITY_ATTRIBUTES,
    },
};

pub(super) struct Request {
    pub data: Value,
    pub reply: oneshot::Sender<Value>,
}

pub(super) fn address() -> String {
    #[cfg(debug_assertions)]
    if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
        return format!(r"\\.\pipe\fugue-test-{}-deck", std::process::id());
    }
    let user = std::env::var("USERNAME").unwrap_or_else(|_| "user".into());
    format!(r"\\.\pipe\fugue-{user}-deck")
}

fn listen(name: &str, first: bool) -> io::Result<NamedPipeServer> {
    let acl: Vec<_> = "D:P(A;;GA;;;OW)\0".encode_utf16().collect();
    // Same owner-only descriptor as the terminal holder. Windows copies
    // the security descriptor at CreateNamedPipe time.
    unsafe {
        let mut descriptor = std::ptr::null_mut();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            acl.as_ptr(),
            SDDL_REVISION_1,
            &mut descriptor,
            std::ptr::null_mut(),
        ) == 0
        {
            return Err(io::Error::last_os_error());
        }
        let mut attrs = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: descriptor,
            bInheritHandle: 0,
        };
        let result = ServerOptions::new()
            .first_pipe_instance(first)
            .reject_remote_clients(true)
            .create_with_security_attributes_raw(
                name,
                (&mut attrs as *mut SECURITY_ATTRIBUTES).cast(),
            );
        LocalFree(descriptor);
        result
    }
}

async fn serve(mut stream: NamedPipeServer, tx: mpsc::Sender<Request>) -> io::Result<()> {
    let mut data = Vec::new();
    timeout(
        Duration::from_secs(2),
        BufReader::new((&mut stream).take(65536)).read_until(b'\n', &mut data),
    )
    .await??;
    if data.pop() != Some(b'\n') {
        return Ok(());
    }
    let (reply, rx) = oneshot::channel();
    let result = match serde_json::from_slice(&data) {
        Ok(data) if !tx.is_closed() => {
            if tx.try_send(Request { data, reply }).is_err() {
                json!({"ok":false,"error":"Fugue Agents is busy"})
            } else {
                match timeout(Duration::from_secs(28), rx).await {
                    Ok(Ok(result)) => result,
                    _ => json!({"ok":false,"error":"Fugue Agents did not respond"}),
                }
            }
        }
        _ => json!({"ok":false,"error":"invalid request"}),
    };
    let mut buf = serde_json::to_vec(&result)?;
    buf.push(b'\n');
    timeout(Duration::from_secs(2), stream.write_all(&buf)).await??;
    Ok(())
}

pub(super) struct Listener {
    pub incoming: mpsc::Receiver<Request>,
    task: tokio::task::JoinHandle<()>,
}
impl Listener {
    pub(super) fn start() -> Self {
        let (tx, incoming) = mpsc::channel(16);
        let task = crate::remote::runtime().spawn(async move {
            let name = address();
            let mut jobs = tokio::task::JoinSet::new();
            let mut first = true;
            loop {
                let pipe = match listen(&name, first) {
                    Ok(p) => p,
                    Err(e) => {
                        tracing::warn!(%e,"Cannot listen for Deck commands");
                        return;
                    }
                };
                first = false;
                while jobs.try_join_next().is_some() {}
                if jobs.len() >= 16 {
                    jobs.join_next().await;
                }
                if pipe.connect().await.is_err() {
                    continue;
                }
                jobs.spawn(serve(pipe, tx.clone()));
            }
        });
        Self { incoming, task }
    }
}
impl Drop for Listener {
    fn drop(&mut self) {
        self.task.abort();
    }
}

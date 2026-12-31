//! A local rendezvous for new ConPTY workers. The existing per-block pipes
//! carry all terminal traffic, including reattachment after a server restart.
use super::*;
use std::sync::Arc;
use tokio::net::windows::named_pipe::{NamedPipeClient, NamedPipeServer};
use tokio::time::{sleep, timeout};
use uuid::Uuid;
use windows_sys::Win32::System::Pipes::GetNamedPipeClientProcessId;

const STARTUP: Duration = Duration::from_secs(10);

fn executable(server: &Path) -> PathBuf {
    // A standalone server (including a single-bin cargo build) can still host.
    ["Fugue Host.exe", "fugue-host.exe"]
        .into_iter()
        .map(|name| server.with_file_name(name))
        .find(|path| path.is_file())
        .unwrap_or_else(|| server.to_owned())
}

fn pipe(id: Uuid) -> String {
    format!(r"\\.\pipe\fugue-host-{id}")
}

async fn open(id: Uuid, pid: u32) -> Result<NamedPipeClient> {
    let mut client = ClientOptions::new().open(pipe(id))?;
    let mut peer = 0;
    ensure!(
        unsafe { GetNamedPipeServerProcessId(client.as_raw_handle(), &mut peer) } != 0
            && pid == peer,
        "unexpected host process"
    );
    // A host exiting on its last worker may have vanished during connect.
    // Wait for the accept before sending a non-repeatable spawn request.
    ensure!(client.read_u8().await? == 1, "host not ready");
    Ok(client)
}

async fn connect(dir: &Path, server: &Path, role: &str) -> Result<(NamedPipeClient, u32)> {
    let marker = dir.join(format!(".{role}-{FINGERPRINT}"));
    let lock = fs::File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(dir.join(".host-lock"))?;
    lock.lock()?;
    if let Some((id, pid)) = fs::read(&marker)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<(Uuid, u32)>(&bytes).ok())
    {
        if let Ok(Ok(client)) = timeout(Duration::from_secs(2), open(id, pid)).await {
            return Ok((client, pid));
        }
    }
    let preferred = executable(server);
    let (client, pid, id) = match launch(&preferred, dir, role).await {
        // A developer may have rebuilt only Server. Don't leave new
        // terminals outside a holder if its sibling has an old fingerprint.
        Err(_) if preferred != server => launch(server, dir, role).await?,
        result => result?,
    };
    fs::write(marker, serde_json::to_vec(&(id, pid))?)?;
    Ok((client, pid))
}

async fn launch(exe: &Path, dir: &Path, role: &str) -> Result<(NamedPipeClient, u32, Uuid)> {
    let id = Uuid::new_v4();
    let mut child = Command::new(exe)
        .arg("pty-host")
        .arg(dir)
        .arg(id.to_string())
        .arg(FINGERPRINT)
        .arg(role)
        .creation_flags(0x08000000)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let pid = child.id();
    let client = timeout(STARTUP, async {
        loop {
            ensure!(
                child.try_wait()?.is_none(),
                "terminal host exited during startup"
            );
            if let Ok(client) = open(id, pid).await {
                return Ok::<_, anyhow::Error>(client);
            }
            sleep(Duration::from_millis(15)).await;
        }
    })
    .await??;
    Ok((client, pid, id))
}

pub(super) fn spawn(dir: &Path, server: &Path, spec: SpawnSpec) -> Result<i32> {
    start(
        dir,
        server,
        "terminals",
        Message::json(kind::SPAWN, &spec),
        STARTUP,
    )
}

pub(crate) fn start(
    dir: &Path,
    server: &Path,
    role: &str,
    request: Message,
    wait: Duration,
) -> Result<i32> {
    ensure!(
        request.payload.len() <= protocol::MAX_PAYLOAD,
        "terminal launch too large"
    );
    // This synchronous API is also called on a server runtime worker.
    thread::scope(|scope| {
        scope
            .spawn(|| {
                let rt = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()?;
                rt.block_on(async {
                    let (mut client, pid) = connect(dir, server, role).await?;
                    timeout(wait, async {
                        client.write_all(&request.encode()).await?;
                        ensure!(client.read_u8().await? == 1, "host worker failed");
                        Ok::<_, anyhow::Error>(pid as i32)
                    })
                    .await?
                })
            })
            .join()
            .map_err(|_| anyhow::anyhow!("host launch panicked"))?
    })
}

async fn accept(
    mut client: NamedPipeServer,
    dir: PathBuf,
    lease: Arc<()>,
    keepers: bool,
) -> Result<()> {
    let mut peer = 0;
    ensure!(
        unsafe { GetNamedPipeClientProcessId(client.as_raw_handle(), &mut peer) } != 0,
        "missing launch peer"
    );
    let request = timeout(STARTUP, async {
        client.write_u8(1).await?;
        let request = receive(&mut client, &mut Vec::new()).await?;
        Ok::<_, anyhow::Error>(request)
    })
    .await??;
    ensure!(request.kind == kind::SPAWN, "expected spawn");
    let (ready, started) = tokio::sync::oneshot::channel();
    // Creating and draining a console can block. Keep each terminal's runtime
    // independent of the listener and of all the other workers.
    thread::Builder::new()
        .name("fugue-host-worker".into())
        .spawn(move || {
            let _lease = lease;
            if let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                if keepers {
                    let _ =
                        rt.block_on(crate::app_server::keeper::worker(request, dir, peer, ready));
                } else if let Ok(spec) = request.parse_json::<SpawnSpec>() {
                    if spec.server_pid == peer
                        && pipe_name(&spec.block_id, std::process::id() as i32).is_ok()
                    {
                        let socket = socket_path(&dir, &spec.block_id);
                        let _ = rt.block_on(host::worker(socket, spec, Some(ready)));
                    }
                }
            }
        })?;
    client.write_u8(u8::from(started.await.is_ok())).await?;
    Ok(())
}

async fn listen(dir: PathBuf, id: Uuid, keepers: bool) -> Result<()> {
    let name = pipe(id);
    let mut listener = host::listen(&name, true, true)?;
    let lifetime = Arc::new(());
    let mut idle = STARTUP;
    loop {
        match timeout(idle, listener.connect()).await {
            Ok(Ok(())) => {}
            Ok(Err(_)) => {
                // A failed launch connection must not tear down live terminals.
                let _ = listener.disconnect();
                if Arc::strong_count(&lifetime) == 1 {
                    return Ok(());
                }
                sleep(Duration::from_millis(50)).await;
                continue;
            }
            Err(_) if Arc::strong_count(&lifetime) == 1 => return Ok(()),
            Err(_) => continue,
        }
        let Ok(next) = host::listen(&name, false, true) else {
            let _ = listener.disconnect();
            sleep(Duration::from_millis(50)).await;
            continue;
        };
        let client = std::mem::replace(&mut listener, next);
        tokio::spawn(accept(client, dir.clone(), lifetime.clone(), keepers));
        idle = Duration::from_millis(500);
    }
}

pub fn run_shared() -> i32 {
    let mut args = std::env::args_os().skip(2);
    let Some(dir) = args.next() else { return 2 };
    let Some(id) = args.next().and_then(|s| Uuid::parse_str(s.to_str()?).ok()) else {
        return 2;
    };
    if args.next().as_deref() != Some(std::ffi::OsStr::new(FINGERPRINT)) {
        return 2;
    }
    let keepers = match args.next().and_then(|a| a.into_string().ok()).as_deref() {
        Some("terminals") => false,
        Some("app-servers") => true,
        _ => return 2,
    };
    match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) if rt.block_on(listen(dir.into(), id, keepers)).is_ok() => 0,
        _ => 1,
    }
}

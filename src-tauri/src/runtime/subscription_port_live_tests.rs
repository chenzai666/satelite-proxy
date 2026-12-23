use crate::config::{active_config_path, subscription_proxy_port, SUBSCRIPTION_PROXY_INBOUND_TAG};
use crate::domain::{AutoSelectMode, CaptureMode, OutboundMode};
use crate::services::import::{import_from_text, import_from_url_with_id};
use crate::state::AppState;
use serde_json::Value;
use std::fs;
use std::io;
use std::net::{Ipv4Addr, TcpListener as PortReservation};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;

const ACTUAL_CORE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/resources/bin/windows-amd64/sing-box.exe"
);
const LOOPBACK: Ipv4Addr = Ipv4Addr::LOCALHOST;
const SUBSCRIPTION_BODY: &str = "socks5://127.0.0.1:1#FailoverFixture\n";

#[tokio::test]
#[ignore = "runs the bundled Windows sing-box in GitHub Actions"]
async fn occupied_default_port_keeps_mixed_and_api_and_fetches_subscription() {
    assert_eq!(
        std::env::var("GITHUB_ACTIONS").ok().as_deref(),
        Some("true")
    );
    assert!(
        Path::new(ACTUAL_CORE).is_file(),
        "fetch {ACTUAL_CORE} first"
    );

    let [mixed, api, occupied] = reserve_ports();
    let (mixed_port, api_port, default_port) = (port(&mixed), port(&api), port(&occupied));
    occupied.set_nonblocking(true).unwrap();
    let occupied = TcpListener::from_std(occupied).unwrap();
    let socks = TcpListener::bind((LOOPBACK, 0)).await.unwrap();

    let data = TestData::new();
    let state = AppState::load(data.0.clone(), None).expect("load isolated app state");
    let stop = StopCore(&state);
    let seed = import_from_text(
        Some("Loopback SOCKS fixture".into()),
        format!("socks5://{}/#Fixture", socks.local_addr().unwrap()),
        None,
    )
    .expect("parse fixture outbound");
    state
        .with_store_mut(|store| {
            store.rule_sets.clear();
            store.rules.clear();
            store.dns.remote_dns = vec!["https://127.0.0.1:1/dns-query".into()];
            let settings = &mut store.settings;
            settings.mixed_port = mixed_port;
            settings.api_port = api_port;
            settings.capture_mode = CaptureMode::Off;
            settings.tun_enabled = false;
            settings.outbound_mode = OutboundMode::Direct;
            settings.auto_select = AutoSelectMode::Off;
            settings.probe_url = format!("http://{LOOPBACK}:1/");
            store.upsert_subscription(seed.subscription, seed.nodes)
        })
        .expect("save fixture settings and outbound");

    // Keep the advertised ports reserved until the production startup takes over.
    drop((mixed, api));
    let status = state
        .start_proxy(None, false)
        .expect("start bundled sing-box with the default subscription port occupied");
    assert!(status.running && !status.system_proxy && !status.tun_enabled);
    assert_eq!(status.capture_mode, "off");
    assert_eq!(status.core_type, "singbox");
    assert_eq!(status.runtime_source, "generated");
    assert_eq!(
        Path::new(status.core_path.as_deref().expect("running core path")),
        data.0.join("bin/sing-box.exe").as_path()
    );
    assert_eq!((status.mixed_port, status.api_port), (mixed_port, api_port));

    let active: Value = serde_json::from_slice(&fs::read(active_config_path(&data.0)).unwrap())
        .expect("read the actual generated sing-box configuration");
    assert_eq!(inbound(&active, "mixed-in")["listen_port"], mixed_port);
    assert_eq!(
        active["experimental"]["clash_api"]["external_controller"],
        format!("{LOOPBACK}:{api_port}")
    );
    assert_eq!(active["route"]["final"], "direct");
    let subscription = inbound(&active, SUBSCRIPTION_PROXY_INBOUND_TAG);
    assert_eq!(subscription["listen"], "127.0.0.1");
    let selected = subscription["listen_port"].as_u64().unwrap();
    let selected = u16::try_from(selected).expect("valid subscription listener port");
    assert_ne!(selected, 0);
    assert!(![default_port, mixed_port, api_port].contains(&selected));
    let endpoint = state
        .subscription_proxy()
        .expect("active subscription endpoint");
    assert_eq!(endpoint.port, selected);

    timeout(Duration::from_secs(15), async {
        let mut mixed = TcpStream::connect((LOOPBACK, mixed_port)).await.unwrap();
        mixed.write_all(&[5, 1, 0]).await.unwrap();
        assert_eq!(
            mixed.read_u16().await.unwrap(),
            0x0500,
            "Mixed SOCKS handshake"
        );

        // Reuse the occupied socket as the HTTP origin sentinel. The SOCKS
        // fixture serves the body over the tunnel, leaving the sentinel idle.
        let url = format!("http://{LOOPBACK}:{default_port}/subscription");
        let (_, outcome) = tokio::try_join!(serve_subscription(&socks, default_port), async {
            import_from_url_with_id(None, url, None, true, Some(endpoint), None)
                .await
                .map_err(io::Error::other)
        })
        .expect("download and parse through the runtime-selected subscription endpoint");
        assert_eq!(outcome.raw_body.as_deref(), Some(SUBSCRIPTION_BODY));
        assert_eq!(outcome.nodes.len(), 1);
        assert_eq!(outcome.nodes[0].name, "FailoverFixture");

        let mut client = TcpStream::connect((LOOPBACK, default_port)).await.unwrap();
        let (mut original, peer) = occupied.accept().await.unwrap();
        // Windows can represent either loopback endpoint as IPv4-mapped IPv6.
        assert_eq!(peer.port(), client.local_addr().unwrap().port());
        original.write_all(b"original").await.unwrap();
        let mut reply = [0; 8];
        client.read_exact(&mut reply).await.unwrap();
        assert_eq!(&reply, b"original");
    })
    .await
    .expect("loopback subscription fixture timed out");

    assert!(state.lock_runtime().clash_api_clone().unwrap().health_ok());
    assert!(!state.stop_proxy().expect("stop owned sing-box").running);
    assert!(state.subscription_proxy().is_none());
    let data_path = data.0.clone();
    drop(stop);
    drop(state);
    drop(data);
    assert!(
        !data_path.exists(),
        "fixture left data at {}",
        data_path.display()
    );
}

fn port(listener: &PortReservation) -> u16 {
    listener.local_addr().unwrap().port()
}

fn reserve_ports() -> [PortReservation; 3] {
    for _ in 0..32 {
        let mixed = PortReservation::bind((LOOPBACK, 0)).unwrap();
        let api = PortReservation::bind((LOOPBACK, 0)).unwrap();
        if let Ok(occupied) = PortReservation::bind((
            LOOPBACK,
            subscription_proxy_port(port(&mixed), port(&api), &[]),
        )) {
            return [mixed, api, occupied];
        }
    }
    panic!("could not reserve Mixed, API and their derived subscription port");
}

fn inbound<'a>(config: &'a Value, tag: &str) -> &'a Value {
    config["inbounds"]
        .as_array()
        .unwrap()
        .iter()
        .find(|inbound| inbound["tag"] == tag)
        .unwrap_or_else(|| panic!("missing {tag} in active.json"))
}

async fn serve_subscription(listener: &TcpListener, origin_port: u16) -> io::Result<()> {
    let (mut socket, _) = listener.accept().await?;
    let version = socket.read_u8().await?;
    let mut methods = vec![0; usize::from(socket.read_u8().await?)];
    socket.read_exact(&mut methods).await?;
    assert!(
        version == 5 && methods.contains(&0),
        "SOCKS5 no-auth greeting"
    );
    socket.write_all(&[5, 0]).await?;

    let mut connect = [0; 10];
    socket.read_exact(&mut connect).await?;
    assert_eq!(
        &connect[..8],
        &[5, 1, 0, 1, 127, 0, 0, 1],
        "SOCKS5 CONNECT to fixture origin"
    );
    assert_eq!(u16::from_be_bytes([connect[8], connect[9]]), origin_port);
    socket.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0]).await?;

    let mut socket = BufReader::new(socket);
    let mut headers = Vec::new();
    while !headers.ends_with(b"\r\n\r\n") {
        assert!(headers.len() < 8192, "fixture HTTP headers too long");
        headers.push(socket.read_u8().await?);
    }
    let absolute = format!("GET http://{LOOPBACK}:{origin_port}/subscription HTTP/1.");
    assert!(
        headers.starts_with(b"GET /subscription HTTP/1.")
            || headers.starts_with(absolute.as_bytes())
    );
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{SUBSCRIPTION_BODY}",
        SUBSCRIPTION_BODY.len()
    );
    socket.get_mut().write_all(response.as_bytes()).await?;
    socket.get_mut().shutdown().await
}

struct StopCore<'a>(&'a AppState);

impl Drop for StopCore<'_> {
    fn drop(&mut self) {
        self.0.shutdown_runtime();
    }
}

struct TestData(PathBuf);

impl TestData {
    fn new() -> Self {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = PathBuf::from(std::env::var_os("RUNNER_TEMP").expect("RUNNER_TEMP")).join(
            format!("satelite-subscription-{}-{unique}", std::process::id()),
        );
        fs::create_dir(&root).expect("create a fresh fixture data directory");
        Self(root)
    }

    fn clean(&self) -> io::Result<()> {
        let root = self.0.canonicalize()?;
        // These are the only directories created by this fixture. Clear each
        // leaf individually, including timestamped configs and rotated logs.
        for name in ["config/backup", "config", "logs", "data", "bin"] {
            let path = root.join(name);
            let dir = match path.canonicalize() {
                Ok(dir) if dir.strip_prefix(&root).ok() == Some(Path::new(name)) => dir,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                _ => {
                    return Err(io::Error::other(format!(
                        "unexpected fixture path: {path:?}"
                    )))
                }
            };
            for entry in fs::read_dir(&dir)? {
                let entry = entry?;
                if !entry.file_type()?.is_file() {
                    return Err(io::Error::other(format!(
                        "unexpected fixture entry: {:?}",
                        entry.path()
                    )));
                }
                fs::remove_file(entry.path())?;
            }
            fs::remove_dir(dir)?;
        }
        fs::remove_dir(root)
    }
}

impl Drop for TestData {
    fn drop(&mut self) {
        if let Err(error) = self.clean() {
            eprintln!("retained fixture data at {}: {error}", self.0.display());
        }
    }
}

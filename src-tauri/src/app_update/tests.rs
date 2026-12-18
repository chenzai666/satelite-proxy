use super::*;
use std::fs::{self, File};
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

pub(super) struct TempDir(pub(super) PathBuf);

impl TempDir {
    pub(super) fn new() -> Self {
        let id = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir =
            std::env::temp_dir().join(format!("satelite-update-test-{}-{id}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        Self(dir)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        for entry in fs::read_dir(&self.0).unwrap().flatten() {
            if entry.file_type().unwrap().is_file() {
                let _ = fs::remove_file(entry.path());
            }
        }
        let _ = fs::remove_dir(&self.0);
    }
}

#[test]
fn restricts_requested_version_to_newer_stable_semver() {
    assert_eq!(requested_version("v1.10.0", "1.9.10").unwrap(), "1.10.0");
    assert!(requested_version("1.10.0", "1.9.10").is_ok());
    for bad in [
        "v1.9.10",
        "1.8.11",
        "1.9",
        "1.10.0/",
        "V1.10.0",
        "1.010.0",
        "1.10.0-rc.1",
        "1.10.0+x",
        "4294967296.0.0",
    ] {
        assert!(requested_version(bad, "1.9.10").is_err(), "{bad}");
    }
}

const VERSION: &str = "1.0.49";
const BYTES: &[u8] = b"verified payload";

fn release(mode: Mode) -> Release {
    let name = mode.asset_name(VERSION);
    Release {
        tag_name: format!("v{VERSION}"),
        draft: false,
        prerelease: false,
        assets: vec![Asset {
            browser_download_url: format!("{RELEASES}/v{VERSION}/{name}"),
            name,
            state: "uploaded".into(),
            size: BYTES.len(),
            digest: Some(format!("sha256:{}", hex::encode(Sha256::digest(BYTES)))),
        }],
    }
}

#[test]
fn requires_exact_official_latest_asset_for_each_mode() {
    assert_eq!(
        Mode::Installer.asset_name(VERSION),
        "Satelite_1.0.49_x64-setup.exe"
    );
    assert_eq!(
        Mode::Portable.asset_name(VERSION),
        "Satelite_1.0.49_x64_portable.zip"
    );
    for mode in [Mode::Installer, Mode::Portable] {
        let package = select_package(release(mode), VERSION, mode).unwrap();
        assert!(verify_package(BYTES, &package).is_ok());
        assert!(verify_package(b"altered payload!", &package).is_err());
        assert!(verify_package(b"short", &package).is_err());
    }
    assert!(select_package(release(Mode::Portable), VERSION, Mode::Installer).is_err());
    assert!(select_package(release(Mode::Installer), "1.0.50", Mode::Installer).is_err());
    for mutate in [
        (|r: &mut Release| r.draft = true) as fn(&mut Release),
        |r| r.prerelease = true,
        |r| r.tag_name = "flutter-preview-v1.0.49".into(),
        |r| r.assets[0].digest = None,
        |r| r.assets[0].digest = Some("sha256:xy".into()),
        |r| r.assets[0].browser_download_url = "https://example.com/setup.exe".into(),
        |r| r.assets[0].size = MAX_PACKAGE + 1,
        |r| r.assets[0].state = "new".into(),
        |r| r.assets.push(release(Mode::Installer).assets.remove(0)),
    ] {
        let mut release = release(Mode::Installer);
        mutate(&mut release);
        assert!(select_package(release, VERSION, Mode::Installer).is_err());
    }
}

fn portable_zip(extra: Option<&str>, backslashes: bool) -> Vec<u8> {
    let mut zip = zip::ZipWriter::new(Cursor::new(Vec::new()));
    let options = zip::write::SimpleFileOptions::default();
    for file in REQUIRED
        .iter()
        .copied()
        .chain([MARKER, "README.txt"])
        .chain(extra)
    {
        let path = format!("Satelite-Portable/{file}");
        let path = if backslashes {
            path.replace('/', "\\")
        } else {
            path
        };
        zip.start_file(path, options).unwrap();
        zip.write_all(BYTES).unwrap();
    }
    zip.finish().unwrap().into_inner()
}

#[test]
fn extracts_only_known_portable_payload_paths() {
    let stage = TempDir::new();
    let manifest = extract_portable(&portable_zip(Some(OPTIONAL[0]), true), &stage.0).unwrap();
    assert_eq!(manifest.len(), REQUIRED.len() + 1);
    assert_eq!(manifest[0].path, APP_EXE);
    assert_eq!(fs::read(stage.0.join("payload-0")).unwrap(), BYTES);
    assert!(!stage.0.join(MARKER).exists());
    assert!(!stage.0.join("README.txt").exists());
}

#[test]
fn rejects_zip_traversal_aliases_and_user_data() {
    for path in [
        "../outside.exe",
        "/outside.exe",
        "C:/outside.exe",
        "satelite-proxy.exe:stream",
        "satelite-proxy.exe.",
        "SATELITE-PROXY.EXE",
        "config/active.json",
        "logs/app.log",
        "bin/sing-box.exe",
        "data/store.json",
    ] {
        let stage = TempDir::new();
        assert!(
            extract_portable(&portable_zip(Some(path), false), &stage.0).is_err(),
            "{path}"
        );
    }
    let stage = TempDir::new();
    let mut zip = zip::ZipWriter::new(Cursor::new(Vec::new()));
    zip.add_symlink(
        "Satelite-Portable/satelite-proxy.exe",
        "../outside.exe",
        zip::write::SimpleFileOptions::default(),
    )
    .unwrap();
    assert!(extract_portable(&zip.finish().unwrap().into_inner(), &stage.0).is_err());
}

#[test]
fn extracts_ci_portable_package_if_requested() {
    let Some(package) = std::env::var_os("SATELITE_TEST_PORTABLE_UPDATE_PACKAGE") else {
        return;
    };
    let mut bytes = Vec::new();
    File::open(package)
        .expect("open the Windows CI portable ZIP")
        .take(MAX_PACKAGE as u64 + 1)
        .read_to_end(&mut bytes)
        .expect("read the Windows CI portable ZIP");
    assert!(
        bytes.len() <= MAX_PACKAGE,
        "CI portable ZIP exceeds updater limit"
    );
    let stage = TempDir::new();
    let manifest =
        extract_portable(&bytes, &stage.0).expect("accept the actual Windows CI portable ZIP");
    assert_eq!(manifest[0].path, APP_EXE);
}

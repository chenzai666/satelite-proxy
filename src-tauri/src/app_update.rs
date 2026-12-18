use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs::OpenOptions;
use std::io::{self, Cursor, Read, Write};
use std::path::Path;

#[cfg(all(windows, target_arch = "x86_64"))]
mod windows;
#[cfg(all(windows, target_arch = "x86_64"))]
pub(crate) use windows::prepare;

const RELEASES: &str = "https://github.com/chenzai666/satelite-proxy/releases/download";
const MAX_PACKAGE: usize = 256 * 1024 * 1024;
const MAX_UNPACKED: u64 = 512 * 1024 * 1024;
const APP_EXE: &str = "satelite-proxy.exe";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    Installer,
    Portable,
}

impl Mode {
    fn asset_name(self, version: &str) -> String {
        let suffix = match self {
            Self::Installer => "x64-setup.exe",
            Self::Portable => "x64_portable.zip",
        };
        format!("Satelite_{version}_{suffix}")
    }
}

fn stable_version(version: &str) -> Option<[u32; 3]> {
    let mut parts = version.split('.');
    let mut parsed = [0; 3];
    for number in &mut parsed {
        let part = parts.next()?;
        if !part.bytes().all(|b| b.is_ascii_digit()) || (part.len() > 1 && part.starts_with('0')) {
            return None;
        }
        *number = part.parse().ok()?;
    }
    parts.next().is_none().then_some(parsed)
}

fn requested_version<'a>(raw: &'a str, current: &str) -> Result<&'a str, String> {
    let version = raw.strip_prefix('v').unwrap_or(raw);
    let requested = stable_version(version).ok_or("更新版本号必须为正式版 X.Y.Z")?;
    let current = stable_version(current).ok_or("当前应用版本号无效")?;
    if requested <= current {
        return Err("更新版本必须高于当前版本".into());
    }
    Ok(version)
}

#[derive(Deserialize)]
struct Release {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    browser_download_url: String,
    state: String,
    size: usize,
    digest: Option<String>,
}

struct Package {
    url: String,
    size: usize,
    sha256: String,
}

fn select_package(release: Release, version: &str, mode: Mode) -> Result<Package, String> {
    let tag = format!("v{version}");
    if release.draft || release.prerelease || release.tag_name != tag {
        return Err("正式发布版本已变化，请重新检查更新".into());
    }
    let name = mode.asset_name(version);
    let url = format!("{RELEASES}/{tag}/{name}");
    let mut assets = release
        .assets
        .into_iter()
        .filter(|asset| asset.name == name);
    let asset = assets
        .next()
        .ok_or("正式发布缺少对应的 Windows x64 安装包")?;
    if assets.next().is_some()
        || asset.state != "uploaded"
        || asset.browser_download_url != url
        || !(1..=MAX_PACKAGE).contains(&asset.size)
    {
        return Err("正式发布安装包的元数据无效".into());
    }
    let sha256 = asset
        .digest
        .as_deref()
        .and_then(|digest| digest.strip_prefix("sha256:"))
        .filter(|digest| digest.len() == 64 && digest.bytes().all(|b| b.is_ascii_hexdigit()))
        .ok_or("正式发布缺少有效的 GitHub SHA-256 摘要")?
        .to_ascii_lowercase();
    Ok(Package {
        url,
        size: asset.size,
        sha256,
    })
}

fn verify_package(bytes: &[u8], package: &Package) -> Result<(), String> {
    if bytes.len() != package.size || hex::encode(Sha256::digest(bytes)) != package.sha256 {
        return Err("更新包大小或 SHA-256 校验失败".into());
    }
    Ok(())
}

// The first path is the app exe so the helper can remove its launch path first
// and restore it last. Keep in sync with the two Windows resource configs.
const REQUIRED: &[&str] = &[
    APP_EXE,
    "resources/bin/windows-amd64/sing-box.exe",
    "resources/bin/windows-amd64/libcronet.dll",
    "resources/bin/windows-amd64/version.txt",
    "resources/rule-sets/system-geolocation-not-cn.srs",
    "resources/rule-sets/system-geoip-cn.srs",
    "resources/rule-sets/system-geosite-cn.srs",
    "resources/dns/builtin-dns-rules.list",
];
const OPTIONAL: &[&str] = &[
    "resources/bin/windows-amd64/xray.exe",
    "resources/bin/windows-amd64/xray-version.txt",
    "resources/bin/windows-amd64/geosite.dat",
    "resources/bin/windows-amd64/geoip.dat",
    "resources/bin/windows-amd64/wintun.dll",
    "resources/bin/windows-amd64/mihomo.exe",
    "resources/bin/windows-amd64/mihomo-version.txt",
    "resources/bin/windows-amd64/mihomo-geodata/Country.mmdb",
    "resources/bin/windows-amd64/mihomo-geodata/GeoSite.dat",
];
const MARKER: &str = crate::portable::MARKER_FILE;

#[derive(Serialize)]
struct PayloadFile {
    path: &'static str,
    slot: usize,
    sha256: String,
}

fn extract_portable(bytes: &[u8], stage: &Path) -> Result<Vec<PayloadFile>, String> {
    let mut zip = zip::ZipArchive::new(Cursor::new(bytes)).map_err(|_| "便携更新包 ZIP 无效")?;
    if zip.len() > 64 {
        return Err("便携更新包条目过多".into());
    }
    let files: Vec<_> = REQUIRED.iter().chain(OPTIONAL).copied().collect();
    let mut seen = std::collections::HashSet::new();
    let mut payload = Vec::new();
    let mut remaining = MAX_UNPACKED;
    for index in 0..zip.len() {
        let mut entry = zip.by_index(index).map_err(|_| "读取便携更新包条目失败")?;
        let name = entry.name().replace('\\', "/");
        let path = name
            .strip_prefix("Satelite-Portable/")
            .ok_or("便携更新包根目录无效")?;
        let directory = entry.is_dir();
        let file_type = entry.unix_mode().unwrap_or(0) & 0o170000;
        if file_type != 0 && file_type != if directory { 0o040000 } else { 0o100000 } {
            return Err("便携更新包包含特殊文件".into());
        }
        if !seen.insert(name.to_ascii_lowercase()) {
            return Err("便携更新包含有重复路径".into());
        }
        if directory {
            if entry.size() != 0
                || (!path.is_empty() && !files.iter().any(|file| file.starts_with(path)))
            {
                return Err("便携更新包包含未知目录".into());
            }
            continue;
        }
        let size = entry.size();
        remaining = remaining
            .checked_sub(size)
            .ok_or("便携更新包解压体积超出限制")?;
        // These packaging files are recognized but the installed copies stay in place.
        if path == MARKER || path == "README.txt" {
            if size == 0
                || size > 64 * 1024
                || io::copy(&mut entry.take(size + 1), &mut io::sink()).ok() != Some(size)
            {
                return Err("便携更新包标记或说明文件无效".into());
            }
            continue;
        }
        let slot = files
            .iter()
            .position(|file| *file == path)
            .ok_or("便携更新包包含未知文件")?;
        if size == 0 {
            return Err("便携更新包包含空载荷文件".into());
        }
        let staged = stage.join(format!("payload-{slot}"));
        let output = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&staged)
            .map_err(|_| "无法写入便携更新暂存文件")?;
        let sha256 = copy_verified_payload(entry, output, size)
            .map_err(|_| "解压便携更新文件失败或大小不符")?;
        payload.push(PayloadFile {
            path: files[slot],
            slot,
            sha256,
        });
    }
    if !seen.contains(&format!("satelite-portable/{MARKER}"))
        || payload
            .iter()
            .filter(|file| file.slot < REQUIRED.len())
            .count()
            != REQUIRED.len()
    {
        return Err("便携更新包缺少必要文件".into());
    }
    payload.sort_unstable_by_key(|file| file.slot);
    Ok(payload)
}

fn copy_verified_payload(
    mut source: impl Read,
    mut output: impl Write,
    size: u64,
) -> io::Result<String> {
    let mut hash = Sha256::new();
    let mut remaining = size;
    let mut buffer = [0; 64 * 1024];
    while remaining > 0 {
        let length = remaining.min(buffer.len() as u64) as usize;
        let chunk = &mut buffer[..length];
        source.read_exact(chunk)?;
        hash.update(&*chunk);
        output.write_all(chunk)?;
        remaining -= length as u64;
    }
    // Reading through EOF also gives the ZIP reader a chance to check CRC.
    if source.read(&mut buffer[..1])? != 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "ZIP entry exceeds declared size",
        ));
    }
    Ok(hex::encode(hash.finalize()))
}

#[cfg(test)]
mod tests;

// Cargo-driven packaging. Only integrity-checked browser distribution files
// are extracted. No package lifecycle scripts or JS toolchain run on the Mac.
use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::Value;
use sha2::{Digest, Sha256, Sha512};
use std::{
    env, fs,
    path::{Path, PathBuf},
    process::Command,
};
fn run(c: &mut Command) -> Result<()> {
    ensure!(c.status()?.success(), "failed: {:?}", c.get_program());
    Ok(())
}
fn output(c: &mut Command) -> Result<Vec<u8>> {
    let r = c.output()?;
    ensure!(
        r.status.success(),
        "{}: {}",
        c.get_program().to_string_lossy(),
        String::from_utf8_lossy(&r.stderr)
    );
    Ok(r.stdout)
}
fn copy(file: impl AsRef<Path>, target: impl AsRef<Path>) -> Result<()> {
    ensure!(
        file.as_ref().symlink_metadata()?.is_file(),
        "invalid source"
    );
    fs::create_dir_all(target.as_ref().parent().unwrap())?;
    fs::copy(file, target)?;
    Ok(())
}
fn browser(root: &Path) -> Result<()> {
    let lock: Value = serde_json::from_slice(&fs::read("mac/browser-assets.json")?)?;
    let cache = Path::new(".local/browser-cache");
    fs::create_dir_all(cache)?;
    for (name, src, dst) in [
        ("cfb", "dist/cfb.min.js", "web/cfb.js"),
        (
            "markdown-it",
            "dist/browser/markdown-it.umd.min.js",
            "web/markdown.js",
        ),
        ("jsqr", "dist/jsQR.js", "web/qr.js"),
        ("fflate", "esm/browser.js", "web/zip.js"),
        ("vosk-browser", "dist/vosk.js", "web/vosk.js"),
        (
            "qrcode-generator",
            "dist/qrcode.js",
            "mac/settings/qrcode.js",
        ),
    ] {
        let entry = &lock[name];
        let url = entry["resolved"]
            .as_str()
            .context("missing browser asset")?;
        ensure!(
            url.starts_with("https://registry.npmjs.org/"),
            "unknown source"
        );
        let archive = cache.join(url.rsplit('/').next().unwrap());
        let data = if archive.is_file() {
            fs::read(&archive)?
        } else {
            output(Command::new("/usr/bin/curl").args([
                "-q",
                "-fsS",
                "--retry",
                "2",
                "--max-time",
                "90",
                url,
            ]))?
        };
        ensure!(
            entry["integrity"] == format!("sha512-{}", STANDARD.encode(Sha512::digest(&data))),
            "invalid browser asset {name}"
        );
        if !archive.exists() {
            fs::write(&archive, data)?
        }
        let extract = |file: &str| {
            output(
                Command::new("/usr/bin/tar")
                    .arg("-xOf")
                    .arg(&archive)
                    .arg(format!("package/{file}")),
            )
        };
        let mut bytes = extract(src)?;
        if name == "vosk-browser" {
            let s = String::from_utf8(bytes)?;
            let (before, rest) = s
                .split_once("var WorkerFactory = createBase64WorkerFactory('")
                .context("Vosk factory")?;
            let (worker, after) = rest.split_once("', null, false);").context("Vosk worker")?;
            fs::write(root.join("web/vosk-worker.js"), STANDARD.decode(worker)?)?;
            bytes = format!(
                "{before}function WorkerFactory(){{return new Worker('/vosk-worker.js')}}{after}"
            )
            .into_bytes();
        }
        fs::write(root.join(dst), bytes)?;
        let notice = match name {
            "vosk-browser" => fs::read("mac/licenses/Apache-2.0.txt")?,
            "qrcode-generator" => fs::read("mac/licenses/qrcode.txt")?,
            _ => extract("LICENSE")?,
        };
        fs::write(root.join(format!("licenses/{name}.txt")), notice)?;
    }
    Ok(())
}
fn notices(root: &Path) -> Result<()> {
    let target = format!("{}-apple-darwin", env::consts::ARCH);
    let meta: Value = serde_json::from_slice(&output(Command::new("cargo").args([
        "metadata",
        "--manifest-path",
        "mac/Cargo.toml",
        "--locked",
        "--offline",
        "--format-version",
        "1",
        "--filter-platform",
        &target,
    ]))?)?;
    let mut out = String::new();
    for p in meta["packages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|p| p["source"].is_string())
    {
        out += &format!("{} {} {}\n", p["name"], p["version"], p["license"]);
        let dir = Path::new(p["manifest_path"].as_str().unwrap())
            .parent()
            .unwrap();
        for f in fs::read_dir(dir)?.flatten() {
            let name = f.file_name().to_string_lossy().to_uppercase();
            if (name.starts_with("LICENSE") || name.starts_with("NOTICE"))
                && f.file_type()?.is_file()
            {
                out += &fs::read_to_string(f.path())?;
                out += "\n";
            }
        }
        if p["name"] == "openssl-src" {
            out += &fs::read_to_string(dir.join("openssl/LICENSE.txt"))?
        }
    }
    fs::write(root.join("licenses/Rust.txt"), out)?;
    Ok(())
}
fn main() -> Result<()> {
    let repo = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
    env::set_current_dir(repo)?;
    let mut build = Command::new("cargo");
    let mut flags = vec![format!("--remap-path-prefix={}=/src", repo.display())];
    for key in ["CARGO_HOME", "HOME"] {
        if let Ok(val) = env::var(key) {
            flags.push(format!("--remap-path-prefix={val}=/src"))
        }
    }
    build
        .env("CARGO_ENCODED_RUSTFLAGS", flags.join("\x1f"))
        .env("OPENSSL_CONFIG_DIR", "/etc/ssl")
        .env("MACOSX_DEPLOYMENT_TARGET", "14.0");
    run(build.args([
        "build",
        "--manifest-path",
        "mac/Cargo.toml",
        "--locked",
        "--release",
        "--lib",
        "--bin",
        "codex-remote",
        "--target-dir",
        "mac/target",
    ]))?;
    let plugin = env::args().nth(1).as_deref() == Some("plugin");
    let out = env::args_os()
        .nth(2)
        .map(PathBuf::from)
        .unwrap_or_else(|| repo.join(".local/releases/native"))
        .join(uuid::Uuid::new_v4().to_string());
    let app = out.join("Codex Remote.app");
    let contents = app.join("Contents");
    let directory = out.join(format!(
        "codex-remote-desktop-{}-macos",
        env!("CARGO_PKG_VERSION")
    ));
    let root = if plugin {
        directory.join("plugins/codex-remote-desktop")
    } else {
        contents.join("Resources/desktop-plugin")
    };
    for dir in ["web", "licenses", "mac/settings"] {
        fs::create_dir_all(root.join(dir))?
    }
    if !plugin {
        fs::create_dir_all(contents.join("MacOS"))?;
    }
    for file in include!("../web_files.in") {
        let p = format!("web/{file}");
        copy(&p, root.join(&p))?
    }
    for f in ["app.js", "index.html", "style.css", "brand.svg"] {
        let p = format!("mac/settings/{f}");
        copy(&p, root.join(&p))?
    }
    copy("LICENSE", root.join("licenses/Codex-Remote.txt"))?;
    browser(&root)?;
    notices(&root)?;
    if env::var("CODEX_REMOTE_INCLUDE_VOICE").as_deref() == Ok("1") {
        for (name, digest) in [
            (
                "libvosk.dylib",
                "82fdfba0dde392a7dbba70f9c1a17f6e3da27a50444a9f53939508525a1e6fdf",
            ),
            (
                "vosk-model-small-cn-0.22.zip",
                "3af8b0e7e0f835ae9d414ce5df580237a3cfb08d586c9fbbb0f7ff29ad5b14ba",
            ),
        ] {
            let p = PathBuf::from(".local").join(name);
            ensure!(
                format!("{:x}", Sha256::digest(fs::read(&p)?)) == digest,
                "invalid voice asset"
            );
            copy(p, root.join("mac/voice").join(name))?
        }
        copy(
            "mac/licenses/Apache-2.0.txt",
            root.join("licenses/Vosk.txt"),
        )?
    }
    let bridge = root.join("mac/window-bridge");
    let bin = contents.join("MacOS/CodexRemote");
    let swift = || {
        let mut c = Command::new("swiftc");
        c.env("MACOSX_DEPLOYMENT_TARGET", "14.0")
            .args(["-O", "-Xlinker", "-dead_strip"]);
        c
    };
    run(swift().args(["mac/WindowBridge.swift", "-o"]).arg(&bridge))?;
    let form = root.join("mac/form-bridge");
    let activity = root.join("mac/activity-bridge");
    run(swift()
        .args(["scripts/dismiss-answered-macos.swift", "-o"])
        .arg(&form))?;
    run(swift()
        .args(["scripts/read-activity-macos.swift", "-o"])
        .arg(&activity))?;
    if plugin {
        return plugin_bundle(&out, &directory, &root);
    }
    run(swift()
        .args([
            "-parse-as-library",
            "mac/Menu.swift",
            "mac/Preferences.swift",
            "mac/DirectLaunch.swift",
            "mac/Settings.swift",
            "mac/target/release/libcodex_remote.a",
            "-framework",
            "Security",
            "-o",
        ])
        .arg(&bin))?;
    run(Command::new("strip").arg("-x").arg(&bin))?;
    copy("mac/AppIcon.icns", contents.join("Resources/AppIcon.icns"))?;
    fs::write(
        contents.join("Info.plist"),
        include_str!("../../Info.plist").replace("$VERSION", env!("CARGO_PKG_VERSION")),
    )?;
    let signer = env::var("CODEX_REMOTE_SIGN_IDENTITY").unwrap_or_else(|_| "-".into());
    for f in [&bridge, &activity, &form, &app] {
        run(Command::new("/usr/bin/codesign")
            .args(["--force", "--sign", &signer])
            .arg(f))?;
    }
    run(Command::new("/usr/bin/codesign")
        .args(["--verify", "--strict", "--deep"])
        .arg(&app))?;
    let deps = String::from_utf8(output(Command::new("otool").arg("-L").arg(&bin))?)?;
    ensure!(
        !deps.contains("WebKit") && !deps.contains("libnode"),
        "unexpected runtime"
    );
    run(Command::new("/usr/bin/ditto")
        .args(["-c", "-k", "--norsrc", "--keepParent"])
        .arg(&app)
        .arg(out.join("Codex Remote.app.zip")))?;
    disk_image(&app, &out)?;
    println!("{}", app.display());
    Ok(())
}

fn disk_image(app: &Path, out: &Path) -> Result<()> {
    let stage = tempfile::tempdir_in(out)?;
    let root = stage.path();
    run(Command::new("/usr/bin/ditto")
        .arg(app)
        .arg(root.join("Codex Remote.app")))?;
    std::os::unix::fs::symlink("/Applications", root.join("Applications"))?;
    // Finder icon view with the app on the left and Applications on the right.
    copy("mac/InstallerLayout.dsstore", root.join(".DS_Store"))?;
    copy("mac/AppIcon.icns", root.join(".VolumeIcon.icns"))?;
    let arch = match env::consts::ARCH {
        "aarch64" => "arm64",
        other => other,
    };
    let dmg = out.join(format!(
        "Codex-Remote-{}-{arch}.dmg",
        env!("CARGO_PKG_VERSION")
    ));
    let writable = out.join("installer-rw.dmg");
    run(Command::new("/usr/bin/hdiutil")
        .args([
            "create",
            "-quiet",
            "-volname",
            "Codex Remote",
            "-fs",
            "HFS+",
            "-format",
            "UDRW",
            "-srcfolder",
        ])
        .arg(root)
        .arg(&writable))?;
    // hdiutil does not inherit the source directory's custom volume icon flag.
    let mount = out.join("installer-mount");
    run(Command::new("/usr/bin/hdiutil")
        .args([
            "attach",
            "-quiet",
            "-nobrowse",
            "-noautoopen",
            "-mountpoint",
        ])
        .arg(&mount)
        .arg(&writable))?;
    let icon = run(Command::new("/usr/bin/SetFile")
        .args(["-a", "C"])
        .arg(&mount));
    run(Command::new("/usr/bin/hdiutil")
        .args(["detach", "-quiet"])
        .arg(&mount))?;
    icon?;
    run(Command::new("/usr/bin/hdiutil")
        .args(["convert", "-quiet", "-format", "UDZO", "-o"])
        .arg(&dmg)
        .arg(&writable))?;
    fs::remove_file(writable)?;
    run(Command::new("/usr/bin/hdiutil")
        .args(["verify", "-quiet"])
        .arg(&dmg))?;
    eprintln!("DMG: {}", dmg.display());
    Ok(())
}

fn plugin_bundle(stage: &Path, directory: &Path, root: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    copy(
        "mac/target/release/codex-remote",
        root.join("mac/codex-remote"),
    )?;
    copy(
        "mac/marketplace.json",
        directory.join(".agents/plugins/marketplace.json"),
    )?;
    copy("docs/macOS电脑端使用指南.md", directory.join("README.md"))?;
    for f in [
        ".codex-plugin/plugin.json",
        "skills/phone-settings/SKILL.md",
        "skills/phone-settings/agents/openai.yaml",
    ] {
        copy(
            Path::new("plugins/codex-remote-desktop").join(f),
            root.join(f),
        )?;
    }
    copy(
        "scripts/launch-macos.sh",
        root.join("scripts/launch-macos.sh"),
    )?;
    fs::set_permissions(
        root.join("scripts/launch-macos.sh"),
        fs::Permissions::from_mode(0o755),
    )?;
    fs::write(root.join(".mcp.json"),serde_json::json!({"mcpServers":{"phone_connection":{"command":"/bin/sh","args":["./scripts/launch-macos.sh","mcp"],"cwd":"${PLUGIN_ROOT}","env_vars":["HOME","PATH","TMPDIR","CODEX_HOME","CODEX_REMOTE_DATA_DIR","CODEX_REMOTE_MANAGER_PORT"],"startup_timeout_sec":30,"tool_timeout_sec":60}}}).to_string())?;
    for (name, op) in [
        ("打开手机连接设置", "open"),
        ("停止手机连接后台", "stop"),
        ("打开网页控制端", "web"),
    ] {
        let p = directory.join(format!("{name}.command"));
        fs::write(
            &p,
            format!(
                "#!/bin/sh\nset -eu\ncd \"$(dirname \"$0\")/plugins/codex-remote-desktop\"\nexec /bin/sh ./scripts/launch-macos.sh {op} \"$@\"\n"
            ),
        )?;
        fs::set_permissions(p, fs::Permissions::from_mode(0o755))?;
    }
    let zip = stage.join(format!(
        "{}.zip",
        directory.file_name().unwrap().to_string_lossy()
    ));
    run(Command::new("/usr/bin/ditto")
        .args(["-c", "-k", "--norsrc", "--keepParent"])
        .arg(directory)
        .arg(&zip))?;
    println!("{}", directory.display());
    Ok(())
}

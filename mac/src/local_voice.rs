// Optional, explicitly selected Mac-side offline speech. The helper subprocess
// has no gateway credentials, receives PCM on stdin and returns only text.
use crate::*;
use std::{
    ffi::{CStr, CString, c_char, c_void},
    io::Read,
    process::Stdio,
};
use tokio::{io::AsyncWriteExt, process::Command};

const LIB: &str = "libvosk.dylib";
const MODEL: &str = "vosk-model-small-cn-0.22.zip";
fn location() -> PathBuf {
    let packaged = PathBuf::from("mac/voice");
    if packaged.is_dir() {
        packaged
    } else {
        PathBuf::from(".local")
    }
}
pub fn available() -> bool {
    let p = location();
    p.join(LIB).is_file() && p.join(MODEL).is_file()
}
fn checked(dir: &Path, filename: &str, digest: &str) -> Result<()> {
    let bytes = fs::read(location().join(filename))?;
    ensure!(hash(&bytes) == digest, "语音组件未通过完整性校验");
    fs::write(dir.join(filename), bytes)?;
    Ok(())
}
pub fn helper() -> Result<()> {
    let scratch = tempfile::tempdir()?;
    let dir = scratch.path();
    checked(
        dir,
        LIB,
        "82fdfba0dde392a7dbba70f9c1a17f6e3da27a50444a9f53939508525a1e6fdf",
    )?;
    checked(
        dir,
        MODEL,
        "3af8b0e7e0f835ae9d414ce5df580237a3cfb08d586c9fbbb0f7ff29ad5b14ba",
    )?;
    ensure!(
        std::process::Command::new("/usr/bin/ditto")
            .args(["-x", "-k"])
            .arg(dir.join(MODEL))
            .arg(dir)
            .status()?
            .success(),
        "模型解压失败"
    );
    let path = CString::new(
        dir.join("vosk-model-small-cn-0.22")
            .as_os_str()
            .as_encoded_bytes(),
    )?;
    let mut pcm = Vec::new();
    std::io::stdin().take(2880001).read_to_end(&mut pcm)?;
    ensure!(
        (4800..=2880000).contains(&pcm.len()) && pcm.len() % 2 == 0,
        "格式无效"
    );
    type Handle = *mut c_void;
    let mut parts = Vec::new();
    // SAFETY: only load the verified universal build in the private tempdir.
    // Signatures match vosk_api.h. Copy borrowed result strings before the
    // next recognition call. All native handles die with this one-shot process.
    unsafe {
        let lib = libloading::Library::new(dir.join(LIB))?;
        let new_model =
            lib.get::<unsafe extern "C" fn(*const c_char) -> Handle>(b"vosk_model_new")?;
        let new_rec =
            lib.get::<unsafe extern "C" fn(Handle, f32) -> Handle>(b"vosk_recognizer_new")?;
        let feed = lib.get::<unsafe extern "C" fn(Handle, *const c_char, i32) -> i32>(
            b"vosk_recognizer_accept_waveform",
        )?;
        let result =
            lib.get::<unsafe extern "C" fn(Handle) -> *const c_char>(b"vosk_recognizer_result")?;
        let finish = lib.get::<unsafe extern "C" fn(Handle) -> *const c_char>(
            b"vosk_recognizer_final_result",
        )?;
        let free_rec = lib.get::<unsafe extern "C" fn(Handle)>(b"vosk_recognizer_free")?;
        let free_model = lib.get::<unsafe extern "C" fn(Handle)>(b"vosk_model_free")?;
        let model = new_model(path.as_ptr());
        ensure!(!model.is_null(), "模型不可用");
        let rec = new_rec(model, 24000.0);
        ensure!(!rec.is_null(), "识别器不可用");
        let mut save = |ptr: *const c_char| -> Result<()> {
            ensure!(!ptr.is_null(), "听写失败");
            let row: Value = serde_json::from_slice(CStr::from_ptr(ptr).to_bytes())?;
            if let Some(text) = row["text"].as_str() {
                parts.push(text.replace(' ', ""))
            }
            Ok(())
        };
        for chunk in pcm.chunks(4800) {
            match feed(rec, chunk.as_ptr().cast(), chunk.len() as i32) {
                1 => save(result(rec))?,
                0 => {}
                _ => anyhow::bail!("识别失败"),
            }
        }
        save(finish(rec))?;
        free_rec(rec);
        free_model(model);
    }
    println!("{}", parts.concat());
    Ok(())
}
pub async fn transcribe(pcm: &[u8]) -> Api<String> {
    let fail = || err(503, "Mac 离线语音组件不可用，请安装带中文模型的版本");
    let mut child = Command::new(std::env::current_exe().map_err(|_| fail())?)
        .arg("--offline-voice")
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|_| fail())?;
    let output = timeout(Duration::from_secs(50), async {
        child.stdin.take().unwrap().write_all(pcm).await?;
        child.wait_with_output().await
    })
    .await
    .map_err(|_| fail())?
    .map_err(|_| fail())?;
    if !output.status.success() {
        return Err(fail());
    }
    let text = String::from_utf8(output.stdout)
        .map_err(|_| fail())?
        .trim()
        .to_owned();
    if text.is_empty() {
        return Err(err(422, "未识别到中文语音，请再试一次"));
    }
    Ok(text)
}

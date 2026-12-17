//! Local opt-in filesystem qualification probe. Metadata only. Not an
//! installed agent: host authentication, reconciliation and durable receipt
//! protocol must be completed before production use. Run with an explicit root.
use notify::{Config, Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use notify::event::{ModifyKind, RenameMode};
use serde_json::{json, Value};
use std::io::{self, Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, atomic::{AtomicBool, Ordering}, mpsc::{self, RecvTimeoutError}};
use std::time::Duration;

fn excluded(name: &str) -> bool {
    let s = name.to_ascii_lowercase();
    matches!(s.as_str(), ".git" | "node_modules" | "target" | "_build" | "deps" | ".ssh" | ".gnupg" | ".aws" | ".env" | "credentials" | "secrets")
        || s.starts_with(".env.") || s.ends_with(".pem") || s.ends_with(".key")
}
fn unsafe_link(meta: &std::fs::Metadata) -> bool {
    if meta.file_type().is_symlink() { return true; }
    #[cfg(windows)] {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 { return true; }
    }
    false
}
fn safe_root(path: &Path) -> io::Result<PathBuf> {
    if !path.is_absolute() || path.parent().is_none() || path.components().any(|c| matches!(c, Component::ParentDir)) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "select an explicit ordinary fixture root"));
    }
    for parent in path.ancestors() {
        let meta = std::fs::symlink_metadata(parent)?;
        if unsafe_link(&meta) || !meta.is_dir() { return Err(io::Error::new(io::ErrorKind::PermissionDenied, "linked root")); }
    }
    path.canonicalize()
}
fn label(root: &Path, path: &Path) -> Option<String> {
    let relative = path.strip_prefix(root).ok()?;
    let mut names = Vec::new();
    let mut current = root.to_path_buf();
    for component in relative.components() {
        let Component::Normal(name) = component else { return None };
        let text = name.to_str()?;
        if excluded(text) || text.contains([':', '\\', '\0']) { return None; }
        current.push(name);
        if std::fs::symlink_metadata(&current).ok().as_ref().is_some_and(unsafe_link) { return None; }
        names.push(text);
    }
    let result = names.join("/");
    (!result.is_empty() && result.len() <= 2048).then_some(result)
}
fn normalize(root: &Path, event: Event) -> Vec<Value> {
    if event.need_rescan() || event.paths.len() > 32 { return vec![json!({"gap":"overflow"})]; }
    if let EventKind::Modify(ModifyKind::Name(mode)) = event.kind {
        if mode == RenameMode::Both && event.paths.len() == 2 {
            if let (Some(old), Some(new)) = (label(root, &event.paths[0]), label(root, &event.paths[1])) {
                if old != new { return vec![json!({"operation":"rename","previous_path":old,"path":new})]; }
            }
        }
        // Do not invent a rename pairing across an ambiguous native event.
        return vec![json!({"gap":"incomplete"})];
    }
    let operation = match event.kind {
        EventKind::Create(_) => "create", EventKind::Modify(_) => "modify", EventKind::Remove(_) => "remove",
        EventKind::Any | EventKind::Other => return vec![json!({"gap":"incomplete"})],
        _ => return vec![],
    };
    event.paths.iter().filter_map(|p| label(root, p)).map(|p| json!({"operation":operation,"path":p})).collect()
}
fn emit(value: Value) -> io::Result<()> {
    let mut out = io::stdout().lock();
    writeln!(out, "{}", value)?;
    out.flush()
}
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args_os().collect();
    if args.len() != 2 { return Err("usage: jarvis-source-probe <approved-fixture-root>".into()); }
    let root = safe_root(Path::new(&args[1]))?;
    let (tx, rx) = mpsc::sync_channel::<notify::Result<Event>>(128);
    let overflow = Arc::new(AtomicBool::new(false));
    let flag = overflow.clone();
    let mut watcher = RecommendedWatcher::new(move |event| {
        if tx.try_send(event).is_err() { flag.store(true, Ordering::Release); }
    }, Config::default())?;
    // Probe scope is a single directory until the recursive no-link traversal
    // and overflow reconciliation are qualified. Never watch / or a home tree.
    watcher.watch(&root, RecursiveMode::NonRecursive)?;
    let stop = Arc::new(AtomicBool::new(false));
    let closed = stop.clone();
    std::thread::spawn(move || { let _ = io::stdin().read(&mut [0u8; 1]); closed.store(true, Ordering::Release); });
    emit(json!({"gap":"source_restart"}))?;
    while !stop.load(Ordering::Acquire) {
        if overflow.swap(false, Ordering::AcqRel) { emit(json!({"gap":"overflow"}))?; }
        match rx.recv_timeout(Duration::from_millis(200)) {
            Ok(Ok(event)) => for row in normalize(&root, event) { emit(row)?; },
            Ok(Err(_)) => emit(json!({"gap":"unavailable"}))?,
            Err(RecvTimeoutError::Timeout) => {},
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test] fn root_scoped_labels() {
        let root = Path::new(if cfg!(windows) { "C:/fixture" } else { "/fixture" });
        assert_eq!(label(root, &root.join("a.txt")), Some("a.txt".into()));
        assert_eq!(label(root, &root.join(".env")), None);
        assert_eq!(label(root, &root.join("../outside")), None);
    }
    #[test] fn paired_rename_only() {
        let root = Path::new(if cfg!(windows) { "C:/fixture" } else { "/fixture" });
        let e = Event::new(EventKind::Modify(ModifyKind::Name(RenameMode::Both)))
            .add_path(root.join("a.txt")).add_path(root.join("b.txt"));
        assert_eq!(normalize(root, e), vec![json!({"operation":"rename","previous_path":"a.txt","path":"b.txt"})]);
    }
}

use super::{excluded, label, safe_root};
use notify::{Config, Event, EventKind, EventKindMask, RecommendedWatcher, RecursiveMode, Watcher};
use serde_json::{json, Value};
use std::io::{self, BufRead, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc, Arc,
};

fn skip(name: &str) -> bool {
    excluded(name) || matches!(name, "build" | "dist" | "venv" | "__pycache__" | "htmlcov")
}

fn subscribe(watcher: &mut RecommendedWatcher, path: &Path) -> notify::Result<()> {
    for entry in walkdir::WalkDir::new(path)
        .same_file_system(true)
        .follow_links(false)
        .into_iter()
        .filter_entry(|entry| {
            entry.file_type().is_dir() && entry.file_name().to_str().is_some_and(|name| !skip(name))
        })
    {
        let entry = entry.map_err(|_| notify::Error::generic("incomplete directory walk"))?;
        if entry.file_type().is_dir() {
            watcher.watch(entry.path(), RecursiveMode::NonRecursive)?;
        }
    }
    Ok(())
}

fn record(root: &Path, event: Event, directories: &mpsc::SyncSender<PathBuf>) -> Option<Value> {
    if event.need_rescan() {
        return Some(json!({"gap":"overflow"}));
    }
    let path = event.paths.last()?;
    let relative = label(root, path)?;
    if relative.split('/').any(skip) || relative.chars().any(char::is_control) {
        return None;
    }
    let md = path.symlink_metadata().ok()?;
    if md.is_dir()
        && matches!(
            event.kind,
            EventKind::Create(_) | EventKind::Modify(notify::event::ModifyKind::Name(_))
        )
    {
        return directories
            .try_send(path.clone())
            .err()
            .map(|_| json!({"gap":"overflow"}));
    }
    if !md.is_file() || md.nlink() != 1 || !path.canonicalize().ok()?.starts_with(root) {
        return None;
    }
    let op = match event.kind {
        EventKind::Create(_) => "create",
        EventKind::Modify(_) => "modify",
        _ => return None,
    };
    Some(json!([relative, format!("{}-{}", md.dev(), md.ino()), op]))
}

// One small response per host read. No content, unbounded backlog or independent daemon.
pub fn serve(root: PathBuf) -> io::Result<()> {
    let (tx, rx) = mpsc::sync_channel(512);
    let lost = Arc::new(AtomicBool::new(false));
    let overflow = lost.clone();
    let selected = root.clone();
    std::thread::spawn(move || -> notify::Result<()> {
        let base = root.clone();
        let events = tx.clone();
        let (directories, new_dirs) = mpsc::sync_channel(256);
        let mut watcher = RecommendedWatcher::new(
            move |res: notify::Result<Event>| {
                let row = match res {
                    Ok(event) => record(&base, event, &directories),
                    Err(_) => Some(json!({"gap":"incomplete"})),
                };
                if let Some(row) = row {
                    if events.try_send(row).is_err() {
                        overflow.store(true, Ordering::Relaxed)
                    }
                }
            },
            Config::default()
                .with_follow_symlinks(false)
                .with_event_kinds(EventKindMask::CORE),
        )?;
        subscribe(&mut watcher, &root)?;
        let _ = tx.try_send(json!("ready"));
        for dir in new_dirs {
            if label(&root, &dir).is_some()
                && safe_root(&dir).is_ok()
                && subscribe(&mut watcher, &dir).is_err()
            {
                let _ = tx.try_send(json!({"gap":"incomplete"}));
            }
        }
        Ok(())
    });
    let mut output = io::stdout().lock();
    for line in io::stdin().lock().lines() {
        if line? != "next" || safe_root(&selected).is_err() {
            break;
        }
        let row = if lost.swap(false, Ordering::Relaxed) {
            json!({"gap":"overflow"})
        } else {
            match rx.try_recv() {
                Ok(v) => v,
                Err(mpsc::TryRecvError::Empty) => Value::Null,
                Err(mpsc::TryRecvError::Disconnected) => {
                    return Err(io::ErrorKind::BrokenPipe.into())
                }
            }
        };
        writeln!(output, "{row}")?;
        output.flush()?;
    }
    Ok(())
}

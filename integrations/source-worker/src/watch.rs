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

use ignore::gitignore::{Gitignore, GitignoreBuilder};
use std::{collections::HashMap, sync::RwLock};

type Rules = Arc<RwLock<HashMap<PathBuf, Gitignore>>>;

fn ignored(rules: &Rules, path: &Path, dir: bool) -> bool {
    let map = rules.read().unwrap();
    path.ancestors()
        .skip(1)
        .filter_map(|parent| map.get(parent))
        .map(|rules| rules.matched(path, dir))
        .find(|m| !m.is_none())
        .is_some_and(|m| m.is_ignore())
}

fn subscribe(rules: &Rules, watcher: &mut RecommendedWatcher, path: &Path) -> notify::Result<()> {
    for entry in walkdir::WalkDir::new(path)
        .same_file_system(true)
        .follow_links(false)
        .into_iter()
        .filter_entry(|entry| {
            entry.file_type().is_dir()
                && !ignored(rules, entry.path(), true)
                && entry.file_name().to_str().is_some_and(|name| !skip(name))
        })
    {
        let entry = entry.map_err(|_| notify::Error::generic("incomplete directory walk"))?;
        if entry.file_type().is_dir() {
            let file = entry.path().join(".gitignore");
            if file
                .symlink_metadata()
                .is_ok_and(|m| m.is_file() && m.nlink() == 1 && m.len() <= 262_144)
            {
                let mut builder = GitignoreBuilder::new(entry.path());
                builder.add(file);
                if let Ok(filter) = builder.build() {
                    rules
                        .write()
                        .unwrap()
                        .insert(entry.path().to_owned(), filter);
                }
            }
            watcher.watch(entry.path(), RecursiveMode::NonRecursive)?;
        }
    }
    Ok(())
}

fn record(
    rules: &Rules,
    root: &Path,
    event: Event,
    directories: &mpsc::SyncSender<PathBuf>,
) -> Option<Value> {
    if event.need_rescan() {
        return Some(json!({"gap":"overflow"}));
    }
    let path = event.paths.last()?;
    let relative = label(root, path)?;
    if relative.split('/').any(skip) || relative.chars().any(char::is_control) {
        return None;
    }
    let md = path.symlink_metadata().ok()?;
    if ignored(rules, path, md.is_dir()) {
        return None;
    }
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
        let rules = Rules::default();
        let active = rules.clone();
        let base = root.clone();
        let events = tx.clone();
        let (directories, new_dirs) = mpsc::sync_channel(256);
        let mut watcher = RecommendedWatcher::new(
            move |res: notify::Result<Event>| {
                let row = match res {
                    Ok(event) => record(&active, &base, event, &directories),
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
        subscribe(&rules, &mut watcher, &root)?;
        let _ = tx.try_send(json!("ready"));
        for dir in new_dirs {
            if label(&root, &dir).is_some()
                && safe_root(&dir).is_ok()
                && subscribe(&rules, &mut watcher, &dir).is_err()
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

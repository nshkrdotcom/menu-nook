//! Scoped demand-driven metadata and bounded text revisions. Do not follow links.
//! The host admits pages and treats an incomplete scan as a coverage gap.
use serde_json::{json, Value};
use std::{
    fs,
    io::{self, Read, Write},
    path::{Component, Path, PathBuf},
};

fn excluded(name: &str) -> bool {
    let s = name.to_ascii_lowercase();
    s.starts_with('.')
        || matches!(
            s.as_str(),
            "node_modules" | "target" | "_build" | "deps" | "appdata" | "private"
                | "out" | "build" | "dist" | "venv" | "__pycache__" | "htmlcov"
        )
        || [
            "credential",
            "secret",
            "token",
            "password",
            "id_rsa",
            "id_ed25519",
        ]
        .iter()
        .any(|v| s.contains(v))
        || [".pem", ".key", ".pfx", ".p12", ".env"]
            .iter()
            .any(|v| s.ends_with(v))
}
fn unsafe_link(meta: &std::fs::Metadata) -> bool {
    if meta.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 {
            return true;
        }
    }
    false
}
fn safe_root(path: &Path) -> io::Result<PathBuf> {
    if !path.is_absolute()
        || path.parent().is_none()
        || path.components().any(|c| matches!(c, Component::ParentDir))
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "select an explicit ordinary root",
        ));
    }
    for parent in path.ancestors() {
        let meta = std::fs::symlink_metadata(parent)?;
        if unsafe_link(&meta) || !meta.is_dir() {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "linked root",
            ));
        }
    }
    path.canonicalize()
}
fn label(root: &Path, path: &Path) -> Option<String> {
    let relative = path.strip_prefix(root).ok()?;
    let mut names = Vec::new();
    let mut current = root.to_path_buf();
    for component in relative.components() {
        let Component::Normal(name) = component else {
            return None;
        };
        let text = name.to_str()?;
        if excluded(text) || text.contains([':', '\\', '\0']) || text.chars().any(char::is_control) {
            return None;
        }
        current.push(name);
        if std::fs::symlink_metadata(&current)
            .ok()
            .as_ref()
            .is_some_and(unsafe_link)
        {
            return None;
        }
        names.push(text);
    }
    let result = names.join("/");
    (!result.is_empty() && result.len() <= 2048).then_some(result)
}

#[cfg(windows)]
fn identity(file: &fs::File) -> io::Result<Option<String>> {
    use std::os::windows::io::AsRawHandle;
    #[repr(C)]
    #[derive(Default)]
    struct Info {
        attrs: u32,
        created: [u32; 2],
        access: [u32; 2],
        written: [u32; 2],
        volume: u32,
        size: [u32; 2],
        links: u32,
        index: [u32; 2],
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetFileInformationByHandle(file: *mut std::ffi::c_void, info: *mut Info) -> i32;
    }
    let mut info = Info::default();
    // BY_HANDLE_FILE_INFORMATION contains thirteen DWORDs. Keep the file alive through the call.
    if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok((info.links == 1 && info.attrs & (0x400 | 2 | 4) == 0)
        .then(|| format!("{}-{:x?}-{:x?}", info.volume, info.index, info.created)))
}
#[cfg(unix)]
fn identity(file: &fs::File) -> io::Result<Option<String>> {
    use std::os::unix::fs::MetadataExt;
    let meta = file.metadata()?;
    Ok((meta.nlink() == 1).then(|| format!("{}-{}", meta.dev(), meta.ino())))
}

fn revision_path(path: &Path) -> bool {
    matches!(
        path.extension().and_then(|s| s.to_str()),
        Some("md" | "txt" | "ex" | "exs" | "py" | "js" | "ts" | "rs" | "c" | "cpp" | "h")
    )
}

fn visit(
    root: &Path,
    dir: &Path,
    rows: &mut Vec<Value>,
    budget: &mut usize,
) -> io::Result<()> {
    if dir.components().count() > 64
        || unsafe_link(&fs::symlink_metadata(dir)?)
        || !dir.canonicalize()?.starts_with(root)
    {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    for item in fs::read_dir(dir)? {
        let path = item?.path();
        let Some(name) = label(root, &path) else {
            continue;
        };
        let meta = fs::symlink_metadata(&path)?;
        if unsafe_link(&meta) {
            continue;
        }
        if meta.is_dir() {
            visit(root, &path, rows, budget)?;
            continue;
        }
        if !meta.is_file() || !revision_path(&path) || meta.len() > 16384 {
            continue;
        }
        if rows.len() >= 512 {
            return Err(io::ErrorKind::FileTooLarge.into());
        }
        let Some(row) = file_row(root, &path, name, &meta, true)? else { continue; };
        *budget = budget
            .checked_sub(row.to_string().len() + 1)
            .ok_or(io::ErrorKind::FileTooLarge)?;
        rows.push(row);
    }
    Ok(())
}

fn file_row(root: &Path, path: &Path, name: String, meta: &fs::Metadata,
            content: bool) -> io::Result<Option<Value>> {
    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.custom_flags(0x00200000); // FILE_FLAG_OPEN_REPARSE_POINT
        if !content {
            options.access_mode(128);
        } // FILE_READ_ATTRIBUTES
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(0x20000 | 0x800); // O_NOFOLLOW | O_NONBLOCK
    }
    let file = options.open(&path)?;
    let Some(id) = identity(&file)? else { return Ok(None); };
    if !file.metadata()?.is_file() || !path.canonicalize()?.starts_with(root) {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let modified = file
        .metadata()?
        .modified()?
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| io::ErrorKind::InvalidData)?
        .as_nanos();
    let mut body = None;
    if content {
        let mut text = String::new();
        (&file).take(16385).read_to_string(&mut text)?;
        if text.len() as u64 != meta.len()
            || text.contains('\0')
            || file.metadata()?.modified()? != meta.modified()?
        {
            return Err(io::ErrorKind::InvalidData.into());
        }
        body = Some(text);
    }
    Ok(Some(json!([name, id, format!("{}-{}", modified, meta.len()), body])))
}

// One live, demand-driven directory walk per scan. No whole-tree stdout buffer
// and no 512-file ceiling for metadata. The host only requests a page while
// holding a read ticket. Every reply is bounded by count, bytes and work.
const MAX_FILES: usize = 200_000;
const MAX_ENTRIES: usize = 1_000_000;
const PAGE_ITEMS: usize = 32;
const PAGE_BYTES: usize = 12_288;
struct MetadataWalk {
    root: PathBuf,
    stack: Vec<(PathBuf, fs::ReadDir)>,
    entries: usize,
    files: usize,
    carry: Option<Value>,
}
impl MetadataWalk {
    fn new(root: PathBuf) -> io::Result<Self> {
        let iter = fs::read_dir(&root)?;
        Ok(Self { stack: vec![(root.clone(), iter)], root, entries: 0, files: 0, carry: None })
    }
    fn page(&mut self) -> io::Result<(Vec<Value>, bool)> {
        let start = std::time::Instant::now();
        let mut rows = Vec::new();
        let mut bytes = 0;
        while rows.len() < PAGE_ITEMS && start.elapsed().as_millis() < 500 {
            let row = if let Some(row) = self.carry.take() { row } else {
                let Some((dir, iter)) = self.stack.last_mut() else { break; };
                // Recheck a directory before using its open enumeration, including
                // ancestors, so replacement with a junction is not traversed.
                if unsafe_link(&fs::symlink_metadata(&*dir)?) || !dir.canonicalize()?.starts_with(&self.root) {
                    return Err(io::ErrorKind::PermissionDenied.into());
                }
                let Some(item) = iter.next() else { self.stack.pop(); continue; };
                self.entries += 1;
                if self.entries > MAX_ENTRIES { return Err(io::ErrorKind::FileTooLarge.into()); }
                let path = item?.path();
                let Some(name) = label(&self.root, &path) else { continue; };
                let meta = fs::symlink_metadata(&path)?;
                if unsafe_link(&meta) { continue; }
                if meta.is_dir() {
                    if self.stack.len() >= 64 || !path.canonicalize()?.starts_with(&self.root) {
                        return Err(io::ErrorKind::PermissionDenied.into());
                    }
                    self.stack.push((path.clone(), fs::read_dir(&path)?));
                    continue;
                }
                if !meta.is_file() { continue; }
                let Some(row) = file_row(&self.root, &path, name, &meta, false)? else { continue; };
                self.files += 1;
                if self.files > MAX_FILES { return Err(io::ErrorKind::FileTooLarge.into()); }
                row
            };
            let len = row.to_string().len() + 1;
            if len > PAGE_BYTES { return Err(io::ErrorKind::FileTooLarge.into()); }
            if bytes + len > PAGE_BYTES {
                self.carry = Some(row);
                break;
            }
            bytes += len;
            rows.push(row);
        }
        Ok((rows, self.stack.is_empty() && self.carry.is_none()))
    }
}
fn serve_metadata(root: PathBuf) -> io::Result<()> {
    let mut walk = MetadataWalk::new(root)?;
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    // Fixed-size command, not arbitrary lines or paths from the wire.
    let mut command = [0u8; 5];
    loop {
        match input.read_exact(&mut command) {
            Ok(()) if &command == b"next\n" => (),
            Ok(()) => return Err(io::ErrorKind::InvalidInput.into()),
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e),
        }
        match walk.page() {
            Ok((rows, done)) => {
                writeln!(output, "{}", json!({"rows": rows, "done": done}))?;
                output.flush()?;
                if done { return Ok(()); }
            }
            Err(e) => {
                let reason = if e.kind() == io::ErrorKind::FileTooLarge { "overflow" } else { "incomplete" };
                writeln!(output, "{}", json!({"gap": reason}))?;
                output.flush()?;
                return Ok(());
            }
        }
    }
}

fn snapshot() -> io::Result<Vec<Value>> {
    let mut args = std::env::args_os().skip(1);
    let input = PathBuf::from(args.next().ok_or(io::ErrorKind::InvalidInput)?);
    let mode = args.next().ok_or(io::ErrorKind::InvalidInput)?;
    if args.next().is_some() {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    if input.iter().any(|s| s.to_str().is_none_or(excluded)) {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    #[cfg(unix)]
    if !input.starts_with("/home") || input.components().count() < 4 {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let root = safe_root(&input)?;
    if std::env::home_dir()
        .and_then(|p| p.canonicalize().ok())
        .is_some_and(|p| p.starts_with(&root))
    {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    if mode == "metadata" {
        serve_metadata(root)?;
        std::process::exit(0);
    }
    #[cfg(target_os = "linux")]
    if mode == "git" {
        use std::os::unix::process::CommandExt;
        safe_root(&root.join(".git"))?;
        return Err(std::process::Command::new("/usr/bin/git")
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .current_dir(root)
            .args([
                "--no-optional-locks",
                "-c",
                "core.fsmonitor=false",
                "status",
                "--porcelain=v2",
                "--branch",
                "--no-renames",
                "--untracked-files=no",
                "--ignore-submodules=all",
                "-z",
            ])
            .exec());
    }
    if mode != "revisions" {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let mut rows = Vec::new();
    let mut budget = 260000;
    visit(&root, &root, &mut rows, &mut budget)?;
    Ok(rows)
}

fn main() {
    let value = match snapshot() {
        Ok(rows) => Value::Array(rows),
        Err(e) if e.kind() == io::ErrorKind::FileTooLarge => json!({"gap":"overflow"}),
        Err(_) => json!({"gap":"incomplete"}),
    };
    if io::stdout()
        .write_all(value.to_string().as_bytes())
        .is_err()
    {
        std::process::exit(1);
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn root_scoped_labels() {
        let root = Path::new(if cfg!(windows) {
            "C:/fixture"
        } else {
            "/fixture"
        });
        assert_eq!(label(root, &root.join("a.txt")), Some("a.txt".into()));
        assert_eq!(label(root, &root.join(".env")), None);
        assert_eq!(label(root, &root.join("../outside")), None);
    }

    #[test]
    fn metadata_pages_cross_the_retired_inventory_limit() {
        let root = std::env::temp_dir().join(format!("probe-pages-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let result = (|| -> io::Result<usize> {
            fs::create_dir(root.join("out"))?;
            fs::write(root.join("out/ignored.txt"), "not eligible")?;
            for n in 0..1025 { fs::write(root.join(format!("file-{n}.txt")), "data")?; }
            fs::write(root.join(".env"), "excluded")?;
            let mut walk = MetadataWalk::new(root.canonicalize()?)?;
            let mut count = 0;
            loop {
                let (rows, done) = walk.page()?;
                assert!(rows.len() <= PAGE_ITEMS);
                assert!(rows.iter().all(|r| r[3].is_null()));
                assert!(rows.iter().map(|r| r.to_string().len()+1).sum::<usize>() <= PAGE_BYTES);
                count += rows.len();
                if done { return Ok(count); }
            }
        })();
        fs::remove_dir_all(&root).unwrap();
        assert_eq!(result.unwrap(), 1025);
    }

    #[test]
    fn paired_rename_only() {
        let root = std::env::temp_dir().join(format!("probe-test-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let a = root.join("a.txt");
        let b = root.join("b.txt");
        fs::write(&a, "one").unwrap();
        let id = identity(&fs::File::open(&a).unwrap()).unwrap().unwrap();
        fs::rename(a, &b).unwrap();
        assert_eq!(Some(id), identity(&fs::File::open(&b).unwrap()).unwrap());
        fs::remove_file(b).unwrap();
        fs::remove_dir(root).unwrap();
    }
}

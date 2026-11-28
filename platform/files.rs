use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read, Write};
use std::mem::ManuallyDrop;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Component, Path};
use std::ptr::null_mut;

use rustix::fs::{
    open, openat, openat2, renameat, statat, unlinkat, AtFlags, FileType, Mode, OFlags,
    ResolveFlags,
};
use rustix::io::Errno;

use crate::abi::{self, RocStr};

fn take_string(value: RocStr) -> String {
    let text = value.as_str().to_owned();
    unsafe { value.decref(&abi::make_roc_host(null_mut())) };
    text
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_directory_path(path: RocStr) -> abi::FileDirectoryPathResult {
    let path = take_string(path);
    read_result((|| {
        if !fs::symlink_metadata(&path)?.is_dir() {
            return Err(io::Error::other("expected a directory, not a link or file"));
        }
        fs::canonicalize(path)?
            .into_os_string()
            .into_string()
            .map_err(|_| io::Error::other("directory path is not UTF-8"))
    })())
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_read(path: RocStr) -> abi::FileReadResult {
    read_result(fs::read_to_string(take_string(path)))
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_read_beneath(root: RocStr, path: RocStr) -> abi::FileReadResult {
    read_result(read_beneath(&take_string(root), &take_string(path)))
}

const WORKSPACE_RESOLVE: ResolveFlags = ResolveFlags::BENEATH
    .union(ResolveFlags::NO_SYMLINKS)
    .union(ResolveFlags::NO_XDEV);
const DIRECTORY_FLAGS: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::CLOEXEC);

fn relative_path(path: &str) -> io::Result<&Path> {
    if path.is_empty()
        || Path::new(path).components().any(|part| {
            matches!(
                part,
                Component::RootDir | Component::ParentDir | Component::Prefix(_)
            )
        })
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a relative path without '..'",
        ));
    }
    Ok(Path::new(path))
}

fn read_beneath(root: &str, path: &str) -> io::Result<String> {
    const MAX_BYTES: u64 = 64 * 1024;
    let path = relative_path(path)?;
    let root = open(root, DIRECTORY_FLAGS | OFlags::NOFOLLOW, Mode::empty())?;
    let fd = openat2(
        &root,
        path,
        OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NONBLOCK,
        Mode::empty(),
        WORKSPACE_RESOLVE,
    )?;
    let file = File::from(fd);
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a regular file",
        ));
    }
    let mut bytes = Vec::new();
    file.take(MAX_BYTES + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "file exceeds 64 KiB",
        ));
    }
    String::from_utf8(bytes).map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_write_beneath(
    root: RocStr,
    path: RocStr,
    contents: RocStr,
) -> abi::FileAppendResult {
    unit_result(write_beneath(
        &take_string(root),
        &take_string(path),
        &take_string(contents),
    ))
}

fn write_beneath(root: &str, path: &str, contents: &str) -> io::Result<()> {
    let relative = relative_path(path)?;
    let (Some(parent), Some(name)) = (relative.parent(), relative.file_name()) else {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a file path",
        ));
    };
    if path.ends_with('/') || path.ends_with("/.") {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a file path",
        ));
    }
    let root = open(root, DIRECTORY_FLAGS | OFlags::NOFOLLOW, Mode::empty())?;
    let parent = if parent.as_os_str().is_empty() {
        root
    } else {
        openat2(
            &root,
            parent,
            DIRECTORY_FLAGS,
            Mode::empty(),
            WORKSPACE_RESOLVE,
        )?
    };
    match statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW) {
        Ok(stat) if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "expected a regular file",
            ));
        }
        Ok(_) | Err(Errno::NOENT) => {}
        Err(error) => return Err(error.into()),
    }
    let mut nonce = [0; 16];
    getrandom::getrandom(&mut nonce).map_err(|error| io::Error::other(error.to_string()))?;
    let temporary = format!(".birdcage-write-{:032x}", u128::from_ne_bytes(nonce));
    let fd = openat(
        &parent,
        temporary.as_str(),
        OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC,
        Mode::RUSR | Mode::WUSR,
    )?;
    let result = File::from(fd)
        .write_all(contents.as_bytes())
        .and_then(|()| renameat(&parent, temporary.as_str(), &parent, name).map_err(Into::into));
    if result.is_err() {
        let _ = unlinkat(&parent, temporary.as_str(), AtFlags::empty());
    }
    result
}

#[cfg(test)]
mod workspace_tests {
    use super::*;
    use std::os::unix::fs::symlink;

    struct Cleanup(std::path::PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn temp_dir() -> io::Result<Cleanup> {
        let mut nonce = [0; 16];
        getrandom::getrandom(&mut nonce).map_err(|error| io::Error::other(error.to_string()))?;
        let temp =
            std::env::temp_dir().join(format!("birdcage-test-{:032x}", u128::from_ne_bytes(nonce)));
        fs::create_dir(&temp)?;
        Ok(Cleanup(temp))
    }

    #[test]
    fn reads_only_bounded_workspace_files() -> io::Result<()> {
        let cleanup = temp_dir()?;
        let temp = &cleanup.0;
        let workspace = temp.join("workspace");
        fs::create_dir_all(workspace.join("nested"))?;
        fs::write(workspace.join("nested/notes"), "hello\n")?;
        fs::write(temp.join("transcript.jsonl"), "outside")?;
        fs::write(workspace.join("large"), vec![b'x'; 64 * 1024 + 1])?;
        symlink("nested/notes", workspace.join("link"))?;
        symlink("..", workspace.join("outside"))?;
        let root = workspace.to_str().unwrap();
        assert_eq!(read_beneath(root, "nested/notes")?, "hello\n");
        for path in [
            "../transcript.jsonl",
            "outside/transcript.jsonl",
            "link",
            "nested",
            "large",
        ] {
            assert!(
                read_beneath(root, path).is_err(),
                "unexpectedly read {path}"
            );
        }
        assert!(read_beneath(root, temp.join("transcript.jsonl").to_str().unwrap()).is_err());
        Ok(())
    }

    #[test]
    fn writes_replace_files_without_following_links() -> io::Result<()> {
        let cleanup = temp_dir()?;
        let workspace = cleanup.0.join("workspace");
        fs::create_dir_all(workspace.join("nested"))?;
        let transcript = cleanup.0.join("transcript.jsonl");
        fs::write(&transcript, "outside")?;
        symlink("..", workspace.join("outside"))?;
        symlink("../transcript.jsonl", workspace.join("symlink"))?;
        fs::hard_link(&transcript, workspace.join("hardlink"))?;
        let root = workspace.to_str().unwrap();
        write_beneath(root, "nested/notes", "first draft")?;
        assert_eq!(
            fs::read_to_string(workspace.join("nested/notes"))?,
            "first draft"
        );
        write_beneath(root, "nested/notes", "新")?;
        assert_eq!(fs::read_to_string(workspace.join("nested/notes"))?, "新");
        for path in [
            "../transcript.jsonl",
            "outside/transcript.jsonl",
            "symlink",
            "nested",
            "missing/file",
        ] {
            assert!(
                write_beneath(root, path, "changed").is_err(),
                "unexpectedly wrote {path}"
            );
        }
        write_beneath(root, "hardlink", "replacement")?;
        assert_eq!(
            fs::read_to_string(workspace.join("hardlink"))?,
            "replacement"
        );
        assert_eq!(fs::read_to_string(transcript)?, "outside");
        Ok(())
    }
}

fn read_result(result: io::Result<String>) -> abi::FileReadResult {
    let host = abi::make_roc_host(null_mut());
    match result {
        Ok(text) => abi::FileReadResult {
            tag: abi::FileReadResultTag::Ok,
            payload: abi::FileReadResultPayload {
                ok: ManuallyDrop::new(RocStr::from_str(&text, &host)),
            },
        },
        Err(error) => abi::FileReadResult {
            tag: abi::FileReadResultTag::Err,
            payload: abi::FileReadResultPayload {
                err: ManuallyDrop::new(file_error(error)),
            },
        },
    }
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_write(path: RocStr, contents: RocStr) -> abi::FileAppendResult {
    unit_result(fs::write(take_string(path), take_string(contents)))
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_create_dir_all(path: RocStr) -> abi::FileAppendResult {
    unit_result(
        DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(take_string(path)),
    )
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_create_new(path: RocStr, contents: RocStr) -> abi::FileAppendResult {
    let path = take_string(path);
    let contents = take_string(contents);
    unit_result(
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
            .and_then(|mut file| file.write_all(contents.as_bytes())),
    )
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_append(path: RocStr, contents: RocStr) -> abi::FileAppendResult {
    let path = take_string(path);
    let contents = take_string(contents);
    unit_result(
        OpenOptions::new()
            .append(true)
            .open(path)
            .and_then(|mut file| file.write_all(contents.as_bytes())),
    )
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_list_files(path: RocStr) -> abi::FileListDirectoriesResult {
    list_entries(path, fs::FileType::is_file)
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_list_directories(path: RocStr) -> abi::FileListDirectoriesResult {
    list_entries(path, fs::FileType::is_dir)
}

fn list_entries(
    path: RocStr,
    include: fn(&fs::FileType) -> bool,
) -> abi::FileListDirectoriesResult {
    use abi::{
        FileListDirectoriesResult as Result, FileListDirectoriesResultPayload as Payload,
        FileListDirectoriesResultTag as Tag,
    };
    match entry_names(&take_string(path), include) {
        Ok(names) => Result {
            tag: Tag::Ok,
            payload: Payload {
                ok: ManuallyDrop::new(crate::roc_strings(&names)),
            },
        },
        Err(error) => Result {
            tag: Tag::Err,
            payload: Payload {
                err: ManuallyDrop::new(file_error(error)),
            },
        },
    }
}

fn entry_names(path: &str, include: fn(&fs::FileType) -> bool) -> io::Result<Vec<String>> {
    let mut names = Vec::new();
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        if include(&entry.file_type()?) {
            if let Ok(name) = entry.file_name().into_string() {
                names.push(name);
            }
        }
    }
    Ok(names)
}

fn unit_result(result: io::Result<()>) -> abi::FileAppendResult {
    use abi::{
        FileAppendResult as Result, FileAppendResultPayload as Payload, FileAppendResultTag as Tag,
    };
    match result {
        Ok(()) => Result {
            tag: Tag::Ok,
            payload: Payload { ok: [] },
        },
        Err(error) => Result {
            tag: Tag::Err,
            payload: Payload {
                err: ManuallyDrop::new(file_error(error)),
            },
        },
    }
}

fn file_error(error: io::Error) -> abi::AnonStructCc42f5227e7c3b8b {
    use abi::AddrInUseOrAddrNotAvailableOrAlreadyExistsOrBrokenPipeOrConnectionAbortedOrConnectionRefusedOrConnectionResetOrInterruptedOrInvalidDataOrInvalidInputOrNotConnectedOrNotFoundOrOtherOrOutOfMemoryOrPermissionDeniedOrTimedOutOrUnexpectedEofOrUnsupportedOrWouldBlockOrWriteZero as Kind;
    use abi::{
        NoOsCodeOrOsCode as Code, NoOsCodeOrOsCodePayload as Payload, NoOsCodeOrOsCodeTag as Tag,
    };
    use io::ErrorKind as RustKind;

    let kind = match error.kind() {
        RustKind::NotFound => Kind::NotFound,
        RustKind::PermissionDenied => Kind::PermissionDenied,
        RustKind::ConnectionRefused => Kind::ConnectionRefused,
        RustKind::ConnectionReset => Kind::ConnectionReset,
        RustKind::ConnectionAborted => Kind::ConnectionAborted,
        RustKind::NotConnected => Kind::NotConnected,
        RustKind::AddrInUse => Kind::AddrInUse,
        RustKind::AddrNotAvailable => Kind::AddrNotAvailable,
        RustKind::BrokenPipe => Kind::BrokenPipe,
        RustKind::AlreadyExists => Kind::AlreadyExists,
        RustKind::WouldBlock => Kind::WouldBlock,
        RustKind::InvalidInput => Kind::InvalidInput,
        RustKind::InvalidData => Kind::InvalidData,
        RustKind::TimedOut => Kind::TimedOut,
        RustKind::WriteZero => Kind::WriteZero,
        RustKind::Interrupted => Kind::Interrupted,
        RustKind::Unsupported => Kind::Unsupported,
        RustKind::UnexpectedEof => Kind::UnexpectedEof,
        RustKind::OutOfMemory => Kind::OutOfMemory,
        _ => Kind::Other,
    };
    let os_code = match error.raw_os_error() {
        Some(code) => Code {
            tag: Tag::OsCode,
            payload: Payload {
                os_code: ManuallyDrop::new(code),
            },
        },
        None => Code {
            tag: Tag::NoOsCode,
            payload: Payload { no_os_code: [] },
        },
    };
    abi::AnonStructCc42f5227e7c3b8b {
        kind,
        os_code,
        detail: RocStr::from_str(&error.to_string(), &abi::make_roc_host(null_mut())),
    }
}

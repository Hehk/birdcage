use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read, Write};
use std::mem::ManuallyDrop;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Component, Path};
use std::ptr::null_mut;

use rustix::fs::{open, openat2, Mode, OFlags, ResolveFlags};

use crate::abi::{self, RocStr};

fn take_string(value: RocStr) -> String {
    let text = value.as_str().to_owned();
    unsafe { value.decref(&abi::make_roc_host(null_mut())) };
    text
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_read(path: RocStr) -> abi::FileReadResult {
    read_result(fs::read_to_string(take_string(path)))
}

#[unsafe(no_mangle)]
extern "C" fn roc_file_read_beneath(root: RocStr, path: RocStr) -> abi::FileReadResult {
    read_result(read_beneath(&take_string(root), &take_string(path)))
}

fn read_beneath(root: &str, path: &str) -> io::Result<String> {
    const MAX_BYTES: u64 = 64 * 1024;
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
    let root = open(
        root,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )?;
    let fd = openat2(
        &root,
        path,
        OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NONBLOCK,
        Mode::empty(),
        ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_XDEV,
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

#[cfg(test)]
mod read_beneath_tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn reads_only_bounded_workspace_files() -> io::Result<()> {
        let mut nonce = [0; 16];
        getrandom::getrandom(&mut nonce).map_err(|error| io::Error::other(error.to_string()))?;
        let temp =
            std::env::temp_dir().join(format!("birdcage-read-{:032x}", u128::from_ne_bytes(nonce)));
        fs::create_dir(&temp)?;
        struct Cleanup(std::path::PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Cleanup(temp.clone());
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

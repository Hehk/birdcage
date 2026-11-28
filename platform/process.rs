use std::fs::File;
use std::io::{self, Read};
use std::mem::ManuallyDrop;
use std::process::{Command, Stdio};
use std::ptr::null_mut;

use rustix::pipe::{pipe_with, PipeFlags};

use crate::abi::{self, RocList, RocStr};

#[unsafe(no_mangle)]
extern "C" fn roc_process_run(program: RocStr, args: RocList<RocStr>) -> abi::ProcessRunResult {
    let host = abi::make_roc_host(null_mut());
    let result = run(program.as_str(), args.as_slice().iter().map(RocStr::as_str));
    unsafe {
        program.decref(&host);
        abi::decref_list_of_str(args, &host);
    }
    match result {
        Ok((status, output, truncated)) => abi::ProcessRunResult {
            tag: abi::ProcessRunResultTag::Ok,
            payload: abi::ProcessRunResultPayload {
                ok: ManuallyDrop::new(abi::ProcessRunOk {
                    status,
                    output: RocStr::from_str(&output, &host),
                    truncated,
                }),
            },
        },
        Err(error) => abi::ProcessRunResult {
            tag: abi::ProcessRunResultTag::Err,
            payload: abi::ProcessRunResultPayload {
                err: ManuallyDrop::new(RocStr::from_str(&error.to_string(), &host)),
            },
        },
    }
}

fn run<'a>(
    program: &str,
    args: impl IntoIterator<Item = &'a str>,
) -> io::Result<(i32, String, bool)> {
    const MAX_OUTPUT: u64 = 64 * 1024;
    let (reader, writer) = pipe_with(PipeFlags::CLOEXEC)?;
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(writer.try_clone()?)
        .stderr(writer)
        .spawn()?;
    let capture = (|| {
        let mut reader = File::from(reader);
        let mut bytes = Vec::new();
        reader.by_ref().take(MAX_OUTPUT).read_to_end(&mut bytes)?;
        let truncated = io::copy(&mut reader, &mut io::sink())? != 0;
        io::Result::Ok((String::from_utf8_lossy(&bytes).into_owned(), truncated))
    })();
    let status = child.wait()?;
    let (output, truncated) = capture?;
    let code = status
        .code()
        .ok_or_else(|| io::Error::other(status.to_string()))?;
    Ok((code, output, truncated))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_argv_stderr_and_exit_code() -> io::Result<()> {
        let value = "$(false) 'quoted'";
        assert_eq!(
            run("sh", ["-c", "printf %s \"$1\" >&2; exit 7", "sh", value])?,
            (7, value.into(), false)
        );
        Ok(())
    }

    #[test]
    fn drains_excess_output() -> io::Result<()> {
        let (code, output, truncated) = run("head", ["-c", "99999", "/dev/zero"])?;
        assert_eq!((code, output.len(), truncated), (0, 65536, true));
        Ok(())
    }
}

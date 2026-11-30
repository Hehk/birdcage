use std::mem::ManuallyDrop;
use std::ptr::null_mut;

use rusqlite::Connection;

use crate::abi::{
    self, RocStr, SqliteVersionResult as Result, SqliteVersionResultPayload as Payload,
    SqliteVersionResultTag as Tag,
};

fn version() -> rusqlite::Result<String> {
    Connection::open_in_memory()?.query_row("SELECT sqlite_version()", [], |row| row.get(0))
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_version() -> Result {
    let host = abi::make_roc_host(null_mut());
    match version() {
        Ok(version) => Result {
            tag: Tag::Ok,
            payload: Payload {
                ok: ManuallyDrop::new(RocStr::from_str(&version, &host)),
            },
        },
        Err(error) => Result {
            tag: Tag::Err,
            payload: Payload {
                err: ManuallyDrop::new(RocStr::from_str(&error.to_string(), &host)),
            },
        },
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn queries_the_sqlite_version() {
        assert_eq!(super::version().unwrap(), rusqlite::version());
    }
}

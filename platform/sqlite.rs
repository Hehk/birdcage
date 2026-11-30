use std::{
    cell::RefCell,
    collections::HashMap,
    ffi::{CStr, CString},
    mem::ManuallyDrop,
    ptr::{null_mut, NonNull},
};

use rusqlite::{ffi, Connection};

use crate::abi::{
    self, RocStr, SqliteBindTextErr as Error, SqliteBindTextErrPayload as ErrorPayload,
    SqliteBindTextErrSqliteError as SqliteError, SqliteBindTextErrTag as ErrorTag,
    SqliteBindTextResult as SqliteCloseResult, SqliteBindTextResultPayload as ClosePayload,
    SqliteBindTextResultTag as CloseTag, SqliteOpenResult, SqliteOpenResultPayload as OpenPayload,
    SqliteOpenResultTag as OpenTag, SqliteVersionResult,
    SqliteVersionResultPayload as VersionPayload, SqliteVersionResultTag as VersionTag,
};

#[derive(Default)]
struct Connections {
    next: u64,
    // Drop statements before their owning connections.
    statements: HashMap<u64, Statement>,
    open: HashMap<u64, Connection>,
}

struct Statement {
    raw: Option<NonNull<ffi::sqlite3_stmt>>,
    on_row: bool,
}

impl Statement {
    fn ptr(&self) -> *mut ffi::sqlite3_stmt {
        self.raw.unwrap().as_ptr()
    }

    fn finalize(&mut self) -> i32 {
        self.raw.take().map_or(ffi::SQLITE_OK, |raw| unsafe {
            ffi::sqlite3_finalize(raw.as_ptr())
        })
    }
}

impl Drop for Statement {
    fn drop(&mut self) {
        self.finalize();
    }
}

impl Connections {
    fn next_handle(&mut self) -> u64 {
        let handle = self.next;
        self.next = handle.checked_add(1).expect("SQLite handle ID exhausted");
        handle
    }
}

thread_local! {
    static CONNECTIONS: RefCell<Connections> = RefCell::default();
}

fn sqlite_error(error: rusqlite::Error) -> Error {
    let code = match &error {
        rusqlite::Error::SqliteFailure(error, _) => error.extended_code,
        _ => rusqlite::ffi::SQLITE_ERROR,
    };
    error_code(code, &error.to_string())
}

fn error_code(code: i32, detail: &str) -> Error {
    let host = abi::make_roc_host(null_mut());
    Error {
        tag: ErrorTag::SqliteError,
        payload: ErrorPayload {
            sqlite_error: ManuallyDrop::new(SqliteError {
                code,
                detail: RocStr::from_str(detail, &host),
            }),
        },
    }
}

fn invalid_connection() -> Error {
    Error {
        tag: ErrorTag::InvalidConnection,
        payload: ErrorPayload {
            invalid_connection: [],
        },
    }
}

fn unit_result(result: Result<(), Error>) -> SqliteCloseResult {
    match result {
        Ok(()) => SqliteCloseResult {
            tag: CloseTag::Ok,
            payload: ClosePayload { ok: [] },
        },
        Err(error) => SqliteCloseResult {
            tag: CloseTag::Err,
            payload: ClosePayload {
                err: ManuallyDrop::new(error),
            },
        },
    }
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_open(path: RocStr) -> SqliteOpenResult {
    let result = Connection::open(path.as_str());
    unsafe { path.decref(&abi::make_roc_host(null_mut())) };
    match result {
        Ok(db) => {
            let handle = CONNECTIONS.with_borrow_mut(|connections| {
                let handle = connections.next_handle();
                connections.open.insert(handle, db);
                handle
            });
            SqliteOpenResult {
                tag: OpenTag::Ok,
                payload: OpenPayload {
                    ok: ManuallyDrop::new(handle),
                },
            }
        }
        Err(error) => SqliteOpenResult {
            tag: OpenTag::Err,
            payload: OpenPayload {
                err: ManuallyDrop::new(sqlite_error(error)),
            },
        },
    }
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_exec(handle: u64, sql: RocStr) -> SqliteCloseResult {
    let result = CONNECTIONS.with_borrow(|connections| {
        let db = connections
            .open
            .get(&handle)
            .ok_or_else(invalid_connection)?;
        db.execute_batch(sql.as_str()).map_err(sqlite_error)
    });
    unsafe { sql.decref(&abi::make_roc_host(null_mut())) };
    unit_result(result)
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_close(handle: u64) -> SqliteCloseResult {
    unit_result(CONNECTIONS.with_borrow_mut(|connections| {
        let db = connections
            .open
            .remove(&handle)
            .ok_or_else(invalid_connection)?;
        db.close().map_err(|(db, error)| {
            connections.open.insert(handle, db);
            sqlite_error(error)
        })
    }))
}

fn invalid_statement() -> Error {
    Error {
        tag: ErrorTag::InvalidStatement,
        payload: ErrorPayload {
            invalid_statement: [],
        },
    }
}

fn status(code: i32) -> Result<(), Error> {
    if code == ffi::SQLITE_OK {
        Ok(())
    } else {
        let message = unsafe { CStr::from_ptr(ffi::sqlite3_errstr(code)) };
        Err(error_code(code, &message.to_string_lossy()))
    }
}

macro_rules! result_value {
    ($result:expr, $ty:ident, $tag:ident, $payload:ident) => {{
        use abi::{$payload, $tag, $ty};
        match $result {
            Ok(value) => $ty {
                tag: $tag::Ok,
                payload: $payload {
                    ok: ManuallyDrop::new(value),
                },
            },
            Err(error) => $ty {
                tag: $tag::Err,
                payload: $payload {
                    err: ManuallyDrop::new(error),
                },
            },
        }
    }};
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_prepare(handle: u64, sql: RocStr) -> abi::SqlitePrepareResult {
    let text = CString::new(sql.as_str());
    unsafe { sql.decref(&abi::make_roc_host(null_mut())) };
    let result = CONNECTIONS.with_borrow_mut(|connections| {
        let db = connections
            .open
            .get(&handle)
            .ok_or_else(invalid_connection)?;
        let text = text.map_err(|_| error_code(ffi::SQLITE_MISUSE, "SQL contains a NUL byte"))?;
        let mut raw = null_mut();
        let mut tail = std::ptr::null();
        let code =
            unsafe { ffi::sqlite3_prepare_v2(db.handle(), text.as_ptr(), -1, &mut raw, &mut tail) };
        status(code)?;
        let statement = Statement {
            raw: NonNull::new(raw),
            on_row: false,
        };
        if statement.raw.is_none()
            || !unsafe { CStr::from_ptr(tail) }
                .to_bytes()
                .iter()
                .all(u8::is_ascii_whitespace)
        {
            return Err(error_code(ffi::SQLITE_MISUSE, "expected one SQL statement"));
        }
        let id = connections.next_handle();
        connections.statements.insert(id, statement);
        Ok(id)
    });
    result_value!(
        result,
        SqlitePrepareResult,
        SqlitePrepareResultTag,
        SqlitePrepareResultPayload
    )
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_bind_text(handle: u64, index: i32, text: RocStr) -> SqliteCloseResult {
    let result = CONNECTIONS.with_borrow(|connections| {
        let statement = connections
            .statements
            .get(&handle)
            .ok_or_else(invalid_statement)?;
        let text = text.as_str();
        status(unsafe {
            ffi::sqlite3_bind_text64(
                statement.ptr(),
                index,
                text.as_ptr().cast(),
                text.len() as u64,
                ffi::SQLITE_TRANSIENT(),
                ffi::SQLITE_UTF8 as u8,
            )
        })
    });
    unsafe { text.decref(&abi::make_roc_host(null_mut())) };
    unit_result(result)
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_step(handle: u64) -> abi::SqliteStepResult {
    let result = CONNECTIONS.with_borrow_mut(|connections| {
        let statement = connections
            .statements
            .get_mut(&handle)
            .ok_or_else(invalid_statement)?;
        let code = unsafe { ffi::sqlite3_step(statement.ptr()) };
        statement.on_row = code == ffi::SQLITE_ROW;
        match code {
            ffi::SQLITE_ROW => Ok(abi::DoneOrRow::Row),
            ffi::SQLITE_DONE => Ok(abi::DoneOrRow::Done),
            _ => status(code).map(|()| abi::DoneOrRow::Done),
        }
    });
    result_value!(
        result,
        SqliteStepResult,
        SqliteStepResultTag,
        SqliteStepResultPayload
    )
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_column_text(handle: u64, index: i32) -> abi::SqliteColumnTextResult {
    let result = CONNECTIONS.with_borrow(|connections| {
        let statement = connections
            .statements
            .get(&handle)
            .ok_or_else(invalid_statement)?;
        let raw = statement.ptr();
        if !statement.on_row {
            return Err(error_code(ffi::SQLITE_MISUSE, "statement is not on a row"));
        }
        if index < 0 || index >= unsafe { ffi::sqlite3_column_count(raw) } {
            return Err(error_code(ffi::SQLITE_RANGE, "column index out of range"));
        }
        if unsafe { ffi::sqlite3_column_type(raw, index) } == ffi::SQLITE_NULL {
            return Err(error_code(ffi::SQLITE_MISMATCH, "column is NULL"));
        }
        let text = unsafe { ffi::sqlite3_column_text(raw, index) };
        if text.is_null() {
            return Err(error_code(
                ffi::SQLITE_NOMEM,
                "SQLite could not allocate column text",
            ));
        }
        let len = unsafe { ffi::sqlite3_column_bytes(raw, index) };
        let bytes = unsafe { std::slice::from_raw_parts(text, len as usize) };
        let text = std::str::from_utf8(bytes)
            .map_err(|error| error_code(ffi::SQLITE_MISMATCH, &error.to_string()))?;
        Ok(RocStr::from_str(text, &abi::make_roc_host(null_mut())))
    });
    result_value!(
        result,
        SqliteColumnTextResult,
        SqliteColumnTextResultTag,
        SqliteColumnTextResultPayload
    )
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_finalize(handle: u64) -> SqliteCloseResult {
    unit_result(CONNECTIONS.with_borrow_mut(|connections| {
        let mut statement = connections
            .statements
            .remove(&handle)
            .ok_or_else(invalid_statement)?;
        status(statement.finalize())
    }))
}

fn version() -> rusqlite::Result<String> {
    Connection::open_in_memory()?.query_row("SELECT sqlite_version()", [], |row| row.get(0))
}

#[unsafe(no_mangle)]
extern "C" fn roc_sqlite_version() -> SqliteVersionResult {
    let host = abi::make_roc_host(null_mut());
    match version() {
        Ok(version) => SqliteVersionResult {
            tag: VersionTag::Ok,
            payload: VersionPayload {
                ok: ManuallyDrop::new(RocStr::from_str(&version, &host)),
            },
        },
        Err(error) => SqliteVersionResult {
            tag: VersionTag::Err,
            payload: VersionPayload {
                err: ManuallyDrop::new(RocStr::from_str(&error.to_string(), &host)),
            },
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn queries_the_sqlite_version() {
        assert_eq!(version().unwrap(), rusqlite::version());
    }

    #[test]
    fn prepared_statement_round_trips_text_and_requires_finalize() {
        let host = abi::make_roc_host(null_mut());
        let string = |text| RocStr::from_str(text, &host);
        let opened = roc_sqlite_open(string(":memory:"));
        assert!(matches!(opened.tag, OpenTag::Ok));
        let db = unsafe { *opened.payload.ok };
        let prepared = roc_sqlite_prepare(db, string("SELECT ?1"));
        assert!(matches!(prepared.tag, abi::SqlitePrepareResultTag::Ok));
        let stmt = unsafe { *prepared.payload.ok };
        let value = "a long string with 'quotes', 雪, and a NUL\0 byte";
        assert!(matches!(
            roc_sqlite_bind_text(stmt, 1, string(value)).tag,
            CloseTag::Ok
        ));
        let early_close = roc_sqlite_close(db);
        assert!(matches!(early_close.tag, CloseTag::Err));
        unsafe { early_close.decref(&host) };
        let row = roc_sqlite_step(stmt);
        assert!(matches!(row.tag, abi::SqliteStepResultTag::Ok));
        assert!(matches!(unsafe { *row.payload.ok }, abi::DoneOrRow::Row));
        let column = roc_sqlite_column_text(stmt, 0);
        assert!(matches!(column.tag, abi::SqliteColumnTextResultTag::Ok));
        assert_eq!(unsafe { column.payload.ok.as_str() }, value);
        unsafe { column.decref(&host) };
        let done = roc_sqlite_step(stmt);
        assert!(matches!(done.tag, abi::SqliteStepResultTag::Ok));
        assert!(matches!(unsafe { *done.payload.ok }, abi::DoneOrRow::Done));
        assert!(matches!(roc_sqlite_finalize(stmt).tag, CloseTag::Ok));
        let stale = roc_sqlite_step(stmt);
        assert!(matches!(stale.tag, abi::SqliteStepResultTag::Err));
        assert!(matches!(
            unsafe { stale.payload.err.tag },
            ErrorTag::InvalidStatement
        ));
        assert!(matches!(roc_sqlite_close(db).tag, CloseTag::Ok));
    }

    #[test]
    fn exec_keeps_caller_transaction_and_close_invalidates_handle() {
        let host = abi::make_roc_host(null_mut());
        let opened = roc_sqlite_open(RocStr::from_str(":memory:", &host));
        assert!(matches!(opened.tag, OpenTag::Ok));
        let handle = unsafe { *opened.payload.ok };
        let exec = |sql| {
            let result = roc_sqlite_exec(handle, RocStr::from_str(sql, &host));
            let tag = result.tag;
            unsafe { result.decref(&host) };
            tag
        };
        for sql in [
            "CREATE TABLE example (name TEXT UNIQUE)",
            "BEGIN; INSERT INTO example VALUES ('hello')",
            "ROLLBACK",
            "INSERT INTO example VALUES ('hello')",
        ] {
            assert!(matches!(exec(sql), CloseTag::Ok), "{sql}");
        }
        assert!(matches!(
            exec("INSERT INTO example VALUES ('hello')"),
            CloseTag::Err
        ));
        assert!(matches!(roc_sqlite_close(handle).tag, CloseTag::Ok));
        assert!(matches!(exec("SELECT 1"), CloseTag::Err));
    }
}

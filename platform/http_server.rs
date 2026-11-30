use std::io;
use std::mem::ManuallyDrop;
use std::ptr::null_mut;

use axum::{
    http::{StatusCode, Uri},
    routing::get,
    Router,
};
use tokio::{
    net::TcpListener,
    sync::{mpsc, oneshot},
};

use crate::abi::{
    self, HttpListenerListenResult as Result, HttpListenerListenResultPayload as Payload,
    HttpListenerListenResultTag as Tag, RocErasedCallable, RocErasedCallableRelease, RocOwned,
    RocStr,
};

type Callback = RocOwned<RocErasedCallable, RocErasedCallableRelease>;
type Response = (StatusCode, String);

#[unsafe(no_mangle)]
extern "C" fn roc_http_listen(address: RocStr, callback: RocErasedCallable) -> Result {
    let host = abi::make_roc_host(null_mut());
    let result = listen(address.as_str(), unsafe { Callback::from_raw(callback) });
    unsafe { address.decref(&host) };
    match result {
        Ok(()) => Result {
            tag: Tag::Ok,
            payload: Payload { ok: [] },
        },
        Err(error) => Result {
            tag: Tag::Err,
            payload: Payload {
                err: ManuallyDrop::new(RocStr::from_str(&error.to_string(), &host)),
            },
        },
    }
}

fn listen(address: &str, callback: Callback) -> io::Result<()> {
    let listener = std::net::TcpListener::bind(address)?;
    listener.set_nonblocking(true)?;
    let listener = TcpListener::from_std(listener)?;
    let (requests, mut pending) = mpsc::channel::<(String, oneshot::Sender<Response>)>(32);
    let app = Router::new().fallback(get(move |uri: Uri| async move {
        let (reply, response) = oneshot::channel();
        if requests.send((uri.path().to_owned(), reply)).await.is_ok() {
            if let Ok(response) = response.await {
                return response;
            }
        }
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Request handler unavailable".into(),
        )
    }));
    crate::spawn(async move {
        // Keep Roc values on the LocalSet; Axum tasks exchange only Rust values.
        let worker = tokio::task::spawn_local(async move {
            while let Some((path, reply)) = pending.recv().await {
                let _ = reply.send(dispatch(&callback, &path));
            }
        });
        if let Err(error) = axum::serve(listener, app).await {
            eprintln!("HTTP server: {error}");
            crate::EXIT_CODE.set(Some(1));
        }
        worker.abort();
        let _ = worker.await;
    });
    Ok(())
}

fn dispatch(callback: &Callback, path: &str) -> Response {
    let host = abi::make_roc_host(null_mut());
    let path = RocStr::from_str(path, &host);
    let response = unsafe {
        let callback = *callback.as_ref();
        abi::incref_erased_callable(callback, 1);
        abi::roc_http_dispatch_owned(callback, path)
    };
    match StatusCode::from_u16(response.status) {
        Ok(status) => (status, response.body.as_str().to_owned()),
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Invalid response status".into(),
        ),
    }
}

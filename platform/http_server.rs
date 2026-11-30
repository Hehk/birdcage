use std::io;
use std::mem::ManuallyDrop;
use std::ptr::null_mut;

use axum::{
    extract::DefaultBodyLimit,
    http::{header, HeaderMap, Method, StatusCode, Uri},
    routing::{get, post},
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
    let (requests, mut pending) = mpsc::channel(32);
    let get_requests = requests.clone();
    let app = Router::new()
        .fallback(
            get(move |uri: Uri, headers: HeaderMap| {
                forward(get_requests, Method::GET, uri, headers, String::new())
            })
            .merge(post(move |uri: Uri, headers: HeaderMap, body: String| {
                forward(requests, Method::POST, uri, headers, body)
            })),
        )
        .layer(DefaultBodyLimit::max(64 * 1024));
    crate::spawn(async move {
        // Keep Roc values on the LocalSet; Axum tasks exchange only Rust values.
        let worker = tokio::task::spawn_local(async move {
            while let Some((request, reply)) = pending.recv().await {
                let _ = reply.send(dispatch(&callback, request));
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

type Request = (Method, Uri, HeaderMap, String);
type Pending = (Request, oneshot::Sender<Response>);

async fn forward(
    queue: mpsc::Sender<Pending>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
    body: String,
) -> Response {
    let (reply, response) = oneshot::channel();
    if queue
        .send(((method, uri, headers, body), reply))
        .await
        .is_ok()
    {
        if let Ok(response) = response.await {
            return response;
        }
    }
    (
        StatusCode::INTERNAL_SERVER_ERROR,
        "Request handler unavailable".into(),
    )
}

fn dispatch(callback: &Callback, (method, uri, headers, body): Request) -> Response {
    let authorization = headers
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .unwrap_or_default();
    let host = abi::make_roc_host(null_mut());
    let request = abi::HttpDispatchArg1 {
        method: RocStr::from_str(method.as_str(), &host),
        path: RocStr::from_str(uri.path(), &host),
        body: RocStr::from_str(&body, &host),
        authorization: RocStr::from_str(authorization, &host),
    };
    let response = unsafe {
        let callback = *callback.as_ref();
        abi::incref_erased_callable(callback, 1);
        abi::roc_http_dispatch_owned(callback, request)
    };
    match StatusCode::from_u16(response.status) {
        Ok(status) => (status, response.body.as_str().to_owned()),
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Invalid response status".into(),
        ),
    }
}

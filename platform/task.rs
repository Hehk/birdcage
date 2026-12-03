use std::{cell::Cell, future::Future, pin::Pin, ptr, rc::Rc};

use corosensei::{Coroutine, CoroutineResult, Yielder};

use crate::abi::{self, RocErasedCallable, RocErasedCallableRelease, RocOwned};

type Io = Pin<Box<dyn Future<Output = ()>>>;

type TaskYielder = Yielder<(), Io>;

thread_local! {
    static ACTIVE: Cell<*const TaskYielder> = const { Cell::new(ptr::null()) };
}

#[unsafe(no_mangle)]
extern "C" fn roc_task_run(callback: RocErasedCallable) {
    let callback = unsafe { RocOwned::<_, RocErasedCallableRelease>::from_raw(callback) };
    crate::spawn(run(move || unsafe {
        abi::roc_deferred(callback.into_raw())
    }));
}

#[unsafe(no_mangle)]
extern "C" fn roc_task_sleep(milliseconds: u64) {
    let delay = std::time::Duration::from_millis(milliseconds);
    if is_running() {
        wait(async move { tokio::time::sleep(delay).await });
    } else {
        std::thread::sleep(delay);
    }
}

async fn run(work: impl FnOnce() + 'static) {
    let mut coroutine = Coroutine::new(move |yielder, ()| {
        ACTIVE.set(yielder);
        work();
        ACTIVE.set(ptr::null());
    });
    // No cancellation: dropping a suspended stack would unwind through Roc's C ABI.
    while let CoroutineResult::Yield(io) = coroutine.resume(()) {
        io.await;
    }
}

pub fn is_running() -> bool {
    !ACTIVE.get().is_null()
}

pub fn wait<T: 'static>(io: impl Future<Output = T> + 'static) -> T {
    let yielder = ACTIVE.get();
    assert!(!yielder.is_null(), "I/O suspension requires Task.run!");
    let result = Rc::new(Cell::new(None));
    let slot = result.clone();
    let io = Box::pin(async move { slot.set(Some(io.await)) });
    // This points into the currently running coroutine, not another Tokio task.
    ACTIVE.set(ptr::null());
    unsafe { (*yielder).suspend(io) };
    ACTIVE.set(yielder);
    result.take().expect("I/O must finish before resuming Roc")
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{runtime::Builder, sync::oneshot, task::LocalSet};

    #[test]
    fn another_local_task_can_run_before_io_finishes() {
        let runtime = Builder::new_current_thread().enable_time().build().unwrap();
        LocalSet::new().block_on(&runtime, async {
            let (started, waiting) = oneshot::channel();
            let (release, response) = oneshot::channel();
            let task = tokio::task::spawn_local(run(|| {
                started.send(()).unwrap();
                let original_thread = std::thread::current().id();
                assert_eq!(wait(response).unwrap(), 202);
                assert_eq!(std::thread::current().id(), original_thread);
            }));
            waiting.await.unwrap();
            assert!(!task.is_finished());
            assert!(!is_running());
            release.send(202).unwrap();
            task.await.unwrap();
        });
    }
}

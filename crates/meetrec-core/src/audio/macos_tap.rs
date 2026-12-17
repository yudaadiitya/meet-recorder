//! Safe Rust wrapper around the macOS 14.2+ CoreAudio Process Tap Objective-C shim (`macos_tap.m`).

use std::ffi::{c_char, c_void, CStr};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{mpsc, Arc};

use anyhow::{bail, Result};

use crate::audio::capture::compute_rms_i16;

#[repr(C)]
struct MeetRecTapHandle {
    _private: [u8; 0],
}

type MeetRecTapCallback =
    unsafe extern "C" fn(ctx: *mut c_void, samples: *const i16, count: usize);

extern "C" {
    fn meetrec_macos_tap_create(
        out_sample_rate: *mut u32,
        cb: MeetRecTapCallback,
        ctx: *mut c_void,
        err_buf: *mut c_char,
        err_buf_len: usize,
    ) -> *mut MeetRecTapHandle;

    fn meetrec_macos_tap_stop_and_destroy(handle: *mut MeetRecTapHandle);
}

struct TapCallbackState {
    tx: mpsc::Sender<Vec<i16>>,
    level: Arc<AtomicU32>,
}

unsafe extern "C" fn tap_audio_callback(ctx: *mut c_void, samples: *const i16, count: usize) {
    if ctx.is_null() || samples.is_null() || count == 0 {
        return;
    }
    let _ = std::panic::catch_unwind(|| {
        let state = unsafe { &*(ctx as *const TapCallbackState) };
        let pcm = unsafe { std::slice::from_raw_parts(samples, count) };
        let rms = compute_rms_i16(pcm);
        state.level.store(rms.to_bits(), Ordering::Relaxed);
        let _ = state.tx.send(pcm.to_vec());
    });
}

/// Active macOS CoreAudio Process Tap capture handle with deterministic `Drop` teardown.
pub struct MacOsTapStream {
    handle: *mut MeetRecTapHandle,
    ctx: *mut TapCallbackState,
}

// SAFETY: `MeetRecTapHandle` is created on the worker thread and only torn down in `Drop`.
// `AudioDeviceDestroyIOProcID` blocks until any in-flight CoreAudio IO callback finishes.
unsafe impl Send for MacOsTapStream {}

impl Drop for MacOsTapStream {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                meetrec_macos_tap_stop_and_destroy(self.handle);
            }
            self.handle = std::ptr::null_mut();
        }
        if !self.ctx.is_null() {
            unsafe {
                drop(Box::from_raw(self.ctx));
            }
            self.ctx = std::ptr::null_mut();
        }
    }
}

/// Attempt to start a macOS 14.2+ CoreAudio Process Tap capturing system audio (excluding own PID).
pub fn open_macos_process_tap(
    tx: mpsc::Sender<Vec<i16>>,
    level: Arc<AtomicU32>,
) -> Result<(MacOsTapStream, u32, Option<String>)> {
    let state = Box::new(TapCallbackState { tx, level });
    let ctx_ptr = Box::into_raw(state);

    let mut sample_rate: u32 = 0;
    let mut err_buf = [0 as c_char; 512];

    let handle = unsafe {
        meetrec_macos_tap_create(
            &mut sample_rate,
            tap_audio_callback,
            ctx_ptr as *mut c_void,
            err_buf.as_mut_ptr(),
            err_buf.len(),
        )
    };

    if handle.is_null() {
        unsafe {
            drop(Box::from_raw(ctx_ptr));
        }
        let msg = unsafe { CStr::from_ptr(err_buf.as_ptr()) }
            .to_string_lossy()
            .trim()
            .to_string();
        let detail = if msg.is_empty() {
            "CoreAudio Process Tap initialization failed".to_string()
        } else {
            msg
        };
        bail!("{detail}");
    }

    if sample_rate == 0 {
        unsafe {
            meetrec_macos_tap_stop_and_destroy(handle);
            drop(Box::from_raw(ctx_ptr));
        }
        bail!("CoreAudio Process Tap reported invalid sample rate 0");
    }

    Ok((
        MacOsTapStream {
            handle,
            ctx: ctx_ptr,
        },
        sample_rate,
        Some(format!("CoreAudio Process Tap active ({sample_rate} Hz)")),
    ))
}

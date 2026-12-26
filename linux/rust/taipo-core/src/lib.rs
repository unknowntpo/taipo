//! Taipo native core. C ABI in `include/taipo_core.h` (see `ffi.rs`).
pub mod composer;
#[cfg(feature = "composition-v2")]
pub mod composition;
pub mod config;
pub mod core;
#[cfg(feature = "c-abi")]
pub mod ffi;
pub mod guards;
#[cfg(feature = "apple-modules")]
pub mod hsb;
pub mod k2t;
pub mod lexicon;
pub mod paths;
#[cfg(feature = "apple-modules")]
pub mod personal_memory;
mod platform;
#[cfg(feature = "apple-modules")]
pub mod spatial_pipeline;
#[cfg(feature = "apple-modules")]
pub mod zhuyin_lexicon;
/// Live driver of the Linux frontends: it wakes them through a Unix socket fd.
#[cfg(unix)]
pub mod service;
pub mod text;
pub mod userdict;
pub mod util;

//! The dom-expressions JSX compiler, without its Node-API adapter.
//!
//! [`compile`] parses, lowers and prints one module. [`lower_program`] lowers
//! a [`Program`](oxc_ast::ast::Program) a host already parsed, in place, so a
//! bundler can run it from its own AST hook with no text round trip.
//!
//! [`Runtime::Solid1`] targets the universal interface of Solid 1.x
//! (`solid-js/universal`'s `createRenderer`), what babel-preset-solid 1.9
//! emits; upstream's default is the Solid 2.0 interface.

mod compiler;
mod dom;
mod error;
mod shared;
mod ssr;
mod universal;

pub use compiler::{
    CompileOptions, CompileOutput, Generate, Renderer, Runtime, Wrapper, compile, lower_program,
};
pub use error::{CompileError, CompileErrorKind};

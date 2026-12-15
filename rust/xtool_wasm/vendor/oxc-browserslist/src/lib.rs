//! Minimal pure-Rust stub of `oxc-browserslist` for `xtool_wasm`.
//!
//! Avoids pulling `js-sys` / `wasm-bindgen` and the embedded caniuse database
//! into `wasm32-unknown-unknown` builds when browserslist queries are unused.

use std::{cmp::Ordering, fmt, num::ParseIntError, str::FromStr};

#[derive(Debug, Clone, Default)]
pub struct Opts {
    pub mobile_to_desktop: bool,
    pub ignore_unknown_versions: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Distrib {
    name: String,
    version: String,
}

impl Distrib {
    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn version(&self) -> &str {
        &self.version
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error(pub String);

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

pub fn resolve<S: AsRef<str>>(_queries: &[S], _opts: &Opts) -> Result<Vec<Distrib>, Error> {
    Ok(Vec::new())
}

#[derive(PartialEq, Eq, PartialOrd, Ord, Default, Debug, Copy, Clone)]
pub struct Version(pub u16, pub u16, pub u16);

impl Version {
    #[inline]
    pub const fn major(self) -> u16 {
        self.0
    }

    #[inline]
    pub const fn minor(self) -> u16 {
        self.1
    }

    #[inline]
    pub const fn patch(self) -> u16 {
        self.2
    }

    pub fn parse(s: &str) -> Result<Self, ParseIntError> {
        let mut segments = s.split('.');
        let mut segment = || segments.next().map_or(Ok(0), str::parse);
        Ok(Self(segment()?, segment()?, segment()?))
    }

    pub fn loose_compare(self, b: &str) -> Ordering {
        let mut b = b.split('.');
        let Some(first) = b.next() else {
            return Ordering::Equal;
        };
        self.0.cmp(&first.parse().unwrap_or_default()).then_with(|| match b.next() {
            Some(second) => self.1.cmp(&second.parse().unwrap_or_default()),
            None => Ordering::Equal,
        })
    }
}

impl FromStr for Version {
    type Err = ParseIntError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let s = s.split_once('-').map_or(s, |(v, _)| v);
        Self::parse(s)
    }
}

impl fmt::Display for Version {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.0, self.1, self.2)
    }
}

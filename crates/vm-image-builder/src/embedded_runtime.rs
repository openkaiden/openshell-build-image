// Copyright (C) 2026 Red Hat, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// SPDX-License-Identifier: Apache-2.0

use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, ErrorKind};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

use crate::VmBuildError;

pub const LIBKRUN: &str = "libkrun.dylib";
pub const LIBKRUNFW: &str = "libkrunfw.5.dylib";

struct EmbeddedLibrary<'a> {
    name: &'static str,
    compressed: &'a [u8],
    digest: &'a str,
}

const LIBRARIES: [EmbeddedLibrary<'static>; 2] = [
    EmbeddedLibrary {
        name: LIBKRUN,
        compressed: include_bytes!(concat!(env!("OUT_DIR"), "/libkrun.dylib.zst")),
        digest: include_str!(concat!(env!("OUT_DIR"), "/libkrun.dylib.sha256")),
    },
    EmbeddedLibrary {
        name: LIBKRUNFW,
        compressed: include_bytes!(concat!(env!("OUT_DIR"), "/libkrunfw.5.dylib.zst")),
        digest: include_str!(concat!(env!("OUT_DIR"), "/libkrunfw.5.dylib.sha256")),
    },
];

pub fn ensure_extracted() -> Result<PathBuf, VmBuildError> {
    let root = dirs::data_dir()
        .ok_or_else(|| {
            io::Error::new(ErrorKind::NotFound, "cannot locate the user data directory")
        })?
        .join("openshell-build-image/vm-runtime");
    install(&root, &LIBRARIES).map_err(|source| VmBuildError::Path {
        what: "prepare embedded VM runtime in",
        path: root,
        source,
    })
}

fn install(root: &Path, libraries: &[EmbeddedLibrary<'_>; 2]) -> io::Result<PathBuf> {
    DirBuilder::new().recursive(true).mode(0o700).create(root)?;
    let root = root.canonicalize()?;
    let key = {
        let mut digest = Sha256::new();
        for library in libraries {
            digest.update(library.digest);
        }
        format!("{:x}", digest.finalize())
    };
    let dir = root.join(&key);

    // Serialize cache repair and installation for this bundle. The lock file
    // remains so every process locks the same inode, even after an interruption.
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(root.join(format!("{key}.lock")))?;
    lock.lock()?;
    if matches_bundle(&dir, libraries) {
        return Ok(dir);
    }

    let staging = tempfile::tempdir_in(&root)?;
    for library in libraries {
        let output = File::create(staging.path().join(library.name))?;
        zstd::stream::copy_decode(library.compressed, output)?;
    }
    if !matches_bundle(staging.path(), libraries) {
        return Err(io::Error::new(
            ErrorKind::InvalidData,
            "VM library checksum mismatch",
        ));
    }

    match dir.symlink_metadata() {
        Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(&dir)?,
        Ok(_) => fs::remove_file(&dir)?,
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => return Err(err),
    }
    fs::rename(staging.path(), &dir)?;
    Ok(dir)
}

fn matches_bundle(dir: &Path, libraries: &[EmbeddedLibrary<'_>; 2]) -> bool {
    dir.symlink_metadata()
        .is_ok_and(|metadata| metadata.is_dir())
        && libraries.iter().all(|library| {
            file_digest(&dir.join(library.name)).is_ok_and(|digest| digest == library.digest)
        })
}

fn file_digest(path: &Path) -> io::Result<String> {
    // Refuse links or non-regular files in the cache. O_NONBLOCK prevents
    // blocking on a FIFO before we can check its type.
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(
            ErrorKind::InvalidData,
            "expected a regular file",
        ));
    }
    let mut sha = Sha256::new();
    io::copy(&mut file, &mut sha)?;
    Ok(format!("{:x}", sha.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn with_bundle(test: impl FnOnce(&Path, &[EmbeddedLibrary<'_>; 2])) {
        let root = tempfile::tempdir().unwrap();
        let krun = zstd::encode_all(b"krun".as_slice(), 0).unwrap();
        let fw = zstd::encode_all(b"fw".as_slice(), 0).unwrap();
        let libraries = [
            EmbeddedLibrary {
                name: LIBKRUN,
                compressed: &krun,
                digest: &format!("{:x}", Sha256::digest(b"krun")),
            },
            EmbeddedLibrary {
                name: LIBKRUNFW,
                compressed: &fw,
                digest: &format!("{:x}", Sha256::digest(b"fw")),
            },
        ];
        test(root.path(), &libraries);
    }

    #[test]
    fn reuses_a_valid_cache_and_repairs_corruption() {
        with_bundle(|root, libraries| {
            let dir = install(root, libraries).unwrap();
            let sentinel = dir.join("reuse");
            fs::write(&sentinel, b"").unwrap();
            assert_eq!(install(root, libraries).unwrap(), dir);
            assert!(sentinel.exists());

            fs::write(dir.join(LIBKRUNFW), b"xx").unwrap();
            assert_eq!(install(root, libraries).unwrap(), dir);
            assert_eq!(fs::read(dir.join(LIBKRUNFW)).unwrap(), b"fw");
            assert!(!sentinel.exists());
        });
    }

    #[test]
    fn concurrent_installs_publish_one_complete_bundle() {
        with_bundle(|root, libraries| {
            std::thread::scope(|scope| {
                let first = scope.spawn(|| install(root, libraries).unwrap());
                let second = scope.spawn(|| install(root, libraries).unwrap());
                let dir = first.join().unwrap();
                assert_eq!(second.join().unwrap(), dir);
                assert_eq!(fs::read(dir.join(LIBKRUN)).unwrap(), b"krun");
                assert_eq!(fs::read(dir.join(LIBKRUNFW)).unwrap(), b"fw");
                assert_eq!(fs::read_dir(root).unwrap().count(), 2);
            });
        });
    }
}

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

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    #[cfg(feature = "krun")]
    embed_runtime();
}

#[cfg(feature = "krun")]
fn embed_runtime() {
    use std::io;
    use std::path::PathBuf;
    use std::{env, fs};

    use sha2::{Digest, Sha256};

    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos")
        || env::var("CARGO_CFG_TARGET_ARCH").as_deref() != Ok("aarch64")
    {
        return;
    }

    const RUNTIME_ENV: &str = "OPENSHELL_BUILD_IMAGE_VM_RUNTIME_DIR";
    println!("cargo:rerun-if-env-changed={RUNTIME_ENV}");
    let workspace =
        PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("missing CARGO_MANIFEST_DIR"))
            .join("../..");
    let runtime_dir =
        workspace.join(env::var_os(RUNTIME_ENV).unwrap_or_else(|| "target/vm-runtime".into()));
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("missing OUT_DIR"));

    for name in ["libkrun.dylib", "libkrunfw.5.dylib"] {
        let input = runtime_dir.join(name);
        println!("cargo:rerun-if-changed={}", input.display());
        let bytes = fs::read(&input).unwrap_or_else(|err| {
            panic!(
                "read {}: {err}. Run `make stage-vm-runtime` before building with VM support",
                input.display()
            )
        });
        assert!(!bytes.is_empty(), "{} is empty", input.display());
        let output = fs::File::create(out_dir.join(format!("{name}.zst"))).expect("create archive");
        zstd::stream::copy_encode(io::Cursor::new(&bytes), output, 9).expect("compress VM library");
        fs::write(
            out_dir.join(format!("{name}.sha256")),
            format!("{:x}", Sha256::digest(&bytes)),
        )
        .expect("write VM library checksum");
    }
}

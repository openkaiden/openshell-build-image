---
name: vm-runtime
description: Build, sign, and run the `--runtime vm` backend — the libkrun microVM, its embedded root filesystem, and the errors each step can produce
---

# VM Runtime

Work on and run `--runtime vm`, the backend that builds images inside a libkrun microVM instead of calling a container engine on the host.

## Description

Use this skill when the task involves `--runtime vm`, libkrun, the build VM's root filesystem, or any file under `crates/vm-image-builder/`.

How a VM build works, in one paragraph: the binary unpacks a Linux root filesystem (Alpine with `buildah` in it) that is compressed inside the executable, boots a microVM from it with libkrun, shares three directories into the VM over virtio-fs (the rootfs, the build context, the output directory), and runs `/usr/local/bin/vm-build` inside, which drives `buildah` and writes a flattened rootfs tarball back to the output directory.

The VM backend requires an Apple Silicon Mac running macOS 14 or later and a
binary with the `vm` feature signed for Hypervisor.framework. The Apple Silicon
release embeds libkrun, libkrunfw, and the guest rootfs.

## Instructions

### Run a VM build from source

Install Xcode Command Line Tools, Rust, and `xz`. The staging script uses Rust's
bundled Linux linker if `ld.lld` is absent from `PATH`. Install `lld` with
Homebrew if your toolchain lacks it.

```bash
brew install xz
make build-vm
./target/release/openshell-build-image --runtime vm --from docker.io/library/alpine:3.24 -v myimage:latest
```

`make build-vm` stages the pinned libraries, builds with the VM feature, and
signs the executable. For direct Cargo builds, run `make stage-vm-runtime` first.
The staged pair lives in `target/vm-runtime`. Set
`OPENSHELL_BUILD_IMAGE_VM_RUNTIME_DIR` to stage and embed from another directory.

On first use, the binary verifies and extracts the embedded libraries under
`~/Library/Application Support/openshell-build-image/vm-runtime/<digest>/`
and loads them by absolute path. Both the embedded rootfs and `--vm-rootfs`
use the same libraries.

The result is a tarball, not an image in a local store — `./myimage-latest.tar` by default, or the path given to `--vm-output`. Check it the way CI does:

```bash
mkdir -p /tmp/check
tar -xf ./myimage-latest.tar -C /tmp/check ./etc/passwd
grep '^sandbox:' /tmp/check/etc/passwd
```

### Know where the root filesystem comes from

In order:

1. `--vm-rootfs <DIR>` if passed — always wins.
2. Otherwise the copy embedded in the binary, unpacked on first use to
   `~/Library/Application Support/openshell-build-image/vm-rootfs/<version>/`.

Later runs reuse the unpacked copy. It is re-unpacked when the version changes, when the embedded archive changes, or when the unpacked tree is damaged. Deleting that directory is always safe.

A binary built **without** `OPENSHELL_BUILD_IMAGE_VM_ROOTFS_ARCHIVE` embeds nothing, so a plain `cargo build --features vm` has no rootfs to fall back on and needs `--vm-rootfs`.

### Know how the guest resolves names

libkrun's TSI network mode gives the guest no NIC, so there is no DHCP to hand it a `resolv.conf`, and a query reaches whatever nameserver the guest was told to use — the host's resolver settings never apply, only its routing and firewall rules. A fixed public resolver would therefore fail behind a firewall that allows DNS only to the site's resolver, and would be blind to internal names.

In order:

1. `--vm-dns <ADDR>` if passed, repeatable — always wins, and a loopback or link-local address is rejected.
2. Otherwise the host's own nameservers, read on every run by `dns::default_nameservers` (`scutil --dns`, then `/etc/resolv.conf`), minus the ones the guest cannot reach.
3. Otherwise `1.1.1.1`, the fallback the rootfs also ships.

They travel in `OPENSHELL_VM_DNS` (space-separated) through `krun_set_exec`'s `envp`; `vm-build` turns them into a `resolv.conf` on tmpfs and bind-mounts it over `/etc/resolv.conf`. It is never written into the rootfs — that is a cache directory shared by concurrent builds, and the embedded one is fixed at compile time. `-vv` logs what was discovered.

### Change what is inside the build VM

Edit `crates/vm-image-builder/vm-image/Containerfile` (what the VM contains) or `vm-build` (what runs inside it), then rebuild the rootfs. **The script needs Podman on a `linux/arm64` machine** — it does not run on an Intel host, and on macOS it needs a running `podman machine`.

```bash
# writes the directory and the tarball
./crates/vm-image-builder/vm-image/make-rootfs.sh ./vm-rootfs ./vm-rootfs.tar
```

Test against it directly:

```bash
./target/release/openshell-build-image --runtime vm --from docker.io/library/alpine:3.24 --vm-rootfs ./vm-rootfs myimage:latest
```

`make build-vm` embeds `vm-rootfs.tar` when it exists in the repository root.
For direct Cargo builds, pass the archive path in
`OPENSHELL_BUILD_IMAGE_VM_ROOTFS_ARCHIVE` and re-sign the result after rebuilding.

### Run the checks

`cargo test` and `cargo clippy` do **not** compile the VM FFI code by default. Run both forms:

```bash
cargo fmt --check && cargo clippy -- -D warnings && cargo test
make check-vm
```

## Errors and what they mean

| Message | Cause | Fix |
|---|---|---|
| `VM builds are not available: this binary was built without the 'vm' feature` | Built without `--features vm` | Rebuild with `--features vm` |
| `VM builds are not available: libkrun requires macOS on Apple Silicon` | Wrong platform | Nothing to fix — the backend cannot run there |
| `no VM rootfs is embedded in this build` | Built without `OPENSHELL_BUILD_IMAGE_VM_ROOTFS_ARCHIVE` | Pass `--vm-rootfs`, or rebuild with the variable set |
| `VM rootfs '<path>': not a directory` / `missing /usr/local/bin/vm-build` | `--vm-rootfs` points somewhere that is not a build rootfs | Point it at a directory made by `make-rootfs.sh` |
| `Couldn't find or load libkrunfw.5.dylib` | libkrun could not match the preloaded firmware by its install name | Restage the pinned pair and rebuild with `make build-vm` |
| `libkrun call krun_start_enter failed` with no other output | Signature lacks the hypervisor entitlement, or the host is not bare metal | Re-run `codesign` with `entitlements.plist`; check `sysctl -n kern.hv_support` is `1` |
| `Run make stage-vm-runtime before building with VM support` | The pinned libraries are missing from the staging directory | Run `make build-vm` or stage the libraries before invoking Cargo |
| The build dies out of memory inside the VM | `buildah` uses the `vfs` storage driver, which copies every layer | Raise `--vm-memory` (default 4096) |
| `cannot start a VM from a process with N threads` | `KrunRunner::run` forks; that is only safe single-threaded | Do not spawn threads before the build |
| `--vm-dns <addr> cannot be reached from inside the VM` | A loopback or link-local address means the VM, not the host | Pass the address the host's local resolver forwards to |
| A `FROM` or `RUN` in the VM cannot resolve a name the host resolves fine | The host's nameservers were not usable, so the VM fell back to `1.1.1.1` | Run with `-vv` to see which were discovered; pass `--vm-dns` |

## Where the code lives

| Path | What it holds |
|---|---|
| `src/main.rs` | `--vm-*` flags, `select_runtime` / `select_vm` / `vm_config` |
| `src/vm_rootfs.rs` | Unpacking the embedded rootfs, and its cache |
| `build.rs` | Compressing that rootfs into the binary at build time |
| `crates/vm-image-builder/runtime/` | Release pins and staging script for the macOS dylibs |
| `crates/vm-image-builder/build.rs` | Compresses the dylibs for Apple Silicon VM builds |
| `crates/vm-image-builder/src/embedded_runtime.rs` | Verifies and extracts the embedded dylibs |
| `crates/vm-image-builder/src/lib.rs` | `VmConfig`, `VmBuild`, `build()`, `build_with_request()`, the versioned JSON request, the `VmRunner` trait, `VmBuildError` |
| `crates/vm-image-builder/src/dns.rs` | Discovering the host's nameservers to give the guest |
| `crates/vm-image-builder/src/krun.rs` | The libkrun FFI calls, behind the `krun` feature |
| `crates/vm-image-builder/vm-image/Containerfile` | What the build VM contains |
| `crates/vm-image-builder/vm-image/vm-build` | What runs inside the VM; receives the staged request path, while the no-addon build still uses the generated Containerfile |
| `crates/vm-image-builder/vm-image/make-rootfs.sh` | Builds the rootfs directory and tarball |
| `.github/workflows/vm-runtime.yml` | CI that compiles and boots the VM backend |

## Checklist for changing the build VM

- [ ] Edited `Containerfile` or `vm-build`.
- [ ] Rebuilt with `make-rootfs.sh ./vm-rootfs ./vm-rootfs.tar` on `linux/arm64`.
- [ ] Ran a build with `--vm-rootfs ./vm-rootfs` and checked the output tarball.
- [ ] Rebuilt with `OPENSHELL_BUILD_IMAGE_VM_ROOTFS_ARCHIVE` set, re-signed, and ran once without `--vm-rootfs`.
- [ ] Ran both check suites (with and without `--features vm`).
- [ ] Updated the README if a requirement or flag changed.

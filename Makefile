# Copyright (C) 2026 Red Hat, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# SPDX-License-Identifier: Apache-2.0
#
# The VM targets stage the embedded libraries and sign the binary for
# Hypervisor.framework. These steps run on Apple Silicon.
#
# Targets come in pairs: build / build-vm, run / run-vm, check / check-vm.
# The -vm half compiles the libkrun FFI code, which the default feature set
# leaves out, and works only on an Apple Silicon Mac.

BINARY := target/release/openshell-build-image
VM_ROOTFS_DIR := vm-rootfs
VM_ROOTFS_ARCHIVE := $(CURDIR)/vm-rootfs.tar
OPENSHELL_BUILD_IMAGE_VM_RUNTIME_DIR ?= $(CURDIR)/target/vm-runtime
VM_RUNTIME_ENV := OPENSHELL_BUILD_IMAGE_VM_RUNTIME_DIR="$(OPENSHELL_BUILD_IMAGE_VM_RUNTIME_DIR)"

# Runtime for `make run`. The vm one has a target of its own.
RUNTIME ?= podman

# Embed the rootfs when one has been built. Without it the binary still
# compiles, and then needs --vm-rootfs at run time.
ifneq ($(wildcard $(VM_ROOTFS_ARCHIVE)),)
VM_ARCHIVE_ENV := OPENSHELL_BUILD_IMAGE_VM_ROOTFS_ARCHIVE=$(VM_ROOTFS_ARCHIVE)
endif

.PHONY: help
help:
	@echo "build              Build the binary"
	@echo "build-vm           Embed libkrun and sign the VM-enabled binary"
	@echo "                   Embeds '$(notdir $(VM_ROOTFS_ARCHIVE))' when available"
	@echo "stage-vm-runtime   Build the pinned libkrun and firmware libraries"
	@echo "build-vm-rootfs    Build the root filesystem the build VM boots from"
	@echo "                   (needs podman on linux/arm64)"
	@echo ""
	@echo "run                Build an image: make run FROM=myproject:dev TAG=myimage:latest [RUNTIME=docker]"
	@echo "run-vm             The same through a VM: make run-vm FROM=ghcr.io/example/myproject:dev TAG=myimage:latest"
	@echo "                   (the exported filesystem lands under target/)"
	@echo ""
	@echo "check              Format, lint and test — run this before committing"
	@echo "check-vm           The same suite with VM support compiled in"
	@echo "fmt                Apply rustfmt"
	@echo ""
	@echo "clean              Remove build output"
	@echo "clean-vm           Also remove the rootfs, its archive, and the unpacked copy"

.PHONY: build
build:
	cargo build --release

# Signing is part of building, not a step to remember: macOS refuses
# Hypervisor.framework to an unsigned binary, and compiling drops the
# signature every time.
.PHONY: build-vm
build-vm: stage-vm-runtime
ifeq ($(VM_ARCHIVE_ENV),)
	@echo "note: no $(notdir $(VM_ROOTFS_ARCHIVE)) to embed — run 'make build-vm-rootfs' first, or pass --vm-rootfs when running"
endif
	$(VM_ARCHIVE_ENV) $(VM_RUNTIME_ENV) cargo build --locked --release --features vm
	codesign --sign - --options runtime --entitlements entitlements.plist --force $(BINARY)
	@codesign -d --entitlements :- $(BINARY) 2>/dev/null | grep -q hypervisor \
		&& echo "signed with the hypervisor entitlement"

.PHONY: stage-vm-runtime
stage-vm-runtime:
	$(VM_RUNTIME_ENV) bash crates/vm-image-builder/runtime/stage.sh

.PHONY: build-vm-rootfs
build-vm-rootfs:
	./crates/vm-image-builder/vm-image/make-rootfs.sh $(VM_ROOTFS_DIR) $(VM_ROOTFS_ARCHIVE)

.PHONY: run
run: build
ifndef FROM
	$(error FROM is required: specify the project image with FROM=registry/project:tag)
endif
ifndef TAG
	$(error TAG is required: make run FROM=myproject:dev TAG=myimage:latest)
endif
	$(BINARY) --runtime $(RUNTIME) --from "$(FROM)" $(ARGS) $(TAG)

# The exported filesystem is a few hundred MB, so it goes under target/ rather
# than into the working copy, where it would sit untracked.
.PHONY: run-vm
run-vm: build-vm
ifndef FROM
	$(error FROM is required: specify the project image with FROM=registry/project:tag)
endif
ifndef TAG
	$(error TAG is required: make run-vm FROM=ghcr.io/example/myproject:dev TAG=myimage:latest)
endif
	$(BINARY) --runtime vm --from "$(FROM)" $(ARGS) --vm-output target/$(subst :,-,$(subst /,-,$(TAG))).tar $(TAG)

# --workspace because a plain `cargo test` runs only the root package, which
# leaves both library crates untested.
.PHONY: check
check:
	cargo fmt --check
	cargo clippy --workspace -- -D warnings
	cargo test --workspace

.PHONY: check-vm
check-vm:
	@if [ "$$(uname -s)-$$(uname -m)" = Darwin-arm64 ]; then $(MAKE) stage-vm-runtime; fi
	$(VM_RUNTIME_ENV) cargo clippy --locked --workspace --features vm -- -D warnings
	$(VM_RUNTIME_ENV) cargo test --locked --workspace --features vm

.PHONY: fmt
fmt:
	cargo fmt

.PHONY: clean
clean:
	cargo clean

.PHONY: clean-vm
clean-vm: clean
	rm -rf $(VM_ROOTFS_DIR) $(VM_ROOTFS_ARCHIVE)
	rm -rf "$(HOME)/Library/Application Support/openshell-build-image/vm-rootfs"

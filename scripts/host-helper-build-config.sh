#!/usr/bin/env bash

HOST_HELPER_ZIG_VERSION="0.17.0"
HOST_HELPER_ZIG_LINUX_X86_64_SHA256="1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026"
HOST_HELPER_ZIGBUILD_VERSION="0.22.1"
HOST_HELPER_ZIGBUILD_LINUX_X86_64_SHA256="b18ca96a420b4fce29cd397308289b1f34298ca9d425daa0b4450fc95ee3260b"

HOST_HELPER_TARGET_MATRIX=(
  "aarch64-apple-darwin|darwin-arm64|build"
  "x86_64-apple-darwin|darwin-x86_64|build"
  "aarch64-unknown-linux-musl|linux-arm64|zigbuild"
  "x86_64-unknown-linux-musl|linux-x86_64|zigbuild"
)

# Teramic's wgpu HAL patch

This directory contains the published `wgpu-hal` 30.0.1 sources and their
MIT and Apache-2.0 licenses. The source revision is recorded in
`.cargo_vcs_info.json`.

The change is in `src/vulkan/swapchain/native.rs`. On Windows, NVIDIA and
other adapters keep wgpu's acquire fence, as do AMD adapters using a
synchronized present mode. AMD adapters using Vulkan Immediate acquire
without the extra CPU-side fence. The acquire semaphore and the wait for
prior GPU submissions still synchronize swapchain image use.

This is a narrower backport of the fix for
[wgpu issue #9559](https://github.com/gfx-rs/wgpu/issues/9559).
[wgpu PR #10714](https://github.com/gfx-rs/wgpu/pull/10714) keeps the fence
for FIFO modes across all Windows adapters. Replace the Cargo patch once a
compatible registry release ships that fix and Teramic's native benchmark
confirms the result.

# Teramic's wgpu HAL patch

This directory contains the published `wgpu-hal` 30.0.1 sources and their
MIT and Apache-2.0 licenses. The source revision is recorded in
`.cargo_vcs_info.json`.

The change is in `src/vulkan/swapchain/native.rs`. Windows Vulkan uses the
CPU-side acquire fence in FIFO and FIFO Relaxed modes. Immediate and Mailbox
use the existing acquire semaphore and wait for prior GPU submissions to
synchronize swapchain image use.

This backports [wgpu PR #10714](https://github.com/gfx-rs/wgpu/pull/10714),
which addresses the acquire stalls in
[wgpu issue #9559](https://github.com/gfx-rs/wgpu/issues/9559). Replace the
Cargo patch once a compatible registry release ships that fix and Teramic's
native benchmark confirms the result.

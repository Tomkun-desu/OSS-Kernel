# Rodin OSS Kernel Manifest

Manifest for building the rodin (POCO X7 Pro) OSS GKI 6.6 kernel with Kleaf/Bazel.

## Getting Started

This guide walks you through downloading the kernel source and setting up the build tree.

## Download the Source

Create a directory and initialize the repo:

```bash
mkdir oss-kernel && cd oss-kernel
repo init -u https://github.com/Tomkun-desu/OSS-Kernel.git
```

Then sync the source code:

```bash
repo sync
```

## Included Repositories

| Path | Repository |
|------|------------|
| kernel_device_modules-6.6 | [Eron-Evan/android_kernel_device_modules-6.6](https://github.com/Eron-Evan/android_kernel_device_modules-6.6) |
| vendor/mediatek/kernel_modules | [Eron-Evan/android_vendor_mediatek_kernel_modules](https://github.com/Eron-Evan/android_vendor_mediatek_kernel_modules) |
| anykernel | [Eron-Evan/AnyKernel3](https://github.com/Eron-Evan/AnyKernel3) |

The rest of the tree (kernel/common, build tools, prebuilts) comes from AOSP and LineageOS.

## Credits

- Huge thanks to [@rexprjkt](https://github.com/rexprjkt) for the Rodin oss-kernel and oss-modules ❤️
- claxten10 for the common kernel modules bringup
- yorokobimaster for the mitee driver
- rexix01 for help with the touchscreen driver
- [@Eron-Evan](https://github.com/Eron-Evan) for maintaining this manifest and fixing bugs

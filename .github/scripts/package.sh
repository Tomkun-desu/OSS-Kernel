#!/usr/bin/env bash
set -euo pipefail

KERNEL="$WORK_DIR/kernel-6.6"
DIST="$WORK_DIR/out/mgk_64_k66/dist"
ARTIFACT="$ARTIFACT_DIR"

mk_val() {
  sed -n "s/^$1[[:space:]]*=[[:space:]]*//p" "$KERNEL/Makefile" | head -n1
}
VERSION="$(mk_val VERSION)"
PATCHLEVEL="$(mk_val PATCHLEVEL)"
SUBLEVEL="$(mk_val SUBLEVEL)"
KEXTRA="$(mk_val EXTRAVERSION)"
KVER="${VERSION}.${PATCHLEVEL}.${SUBLEVEL}"
[[ "$KVER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "ERROR: bad kernel version '$KVER'" >&2; exit 1; }
KVER_FULL="${KVER}${KEXTRA}"

[ -n "${KSU_SHA:-}" ] || { echo "ERROR: ksu_sha is empty" >&2; exit 1; }
[ -n "${KSU_VERSION:-}" ] || { echo "ERROR: ksu_version is empty" >&2; exit 1; }
[ -n "${KSU_TAG:-}" ] || { echo "ERROR: ksu_tag is empty" >&2; exit 1; }
[ -n "${SUSFS_PIN:-}" ] || { echo "ERROR: susfs_commit is empty" >&2; exit 1; }
[ -n "${SUSFS_VER:-}" ] || { echo "ERROR: susfs_ver is empty" >&2; exit 1; }

SHORT_SHA="${GITHUB_SHA:0:12}"
BASE="OSS-Kernel-${KVER}-${SHORT_SHA}"
echo "Artifact base: $BASE"

# Pick the kernel image from the build dist. Prefer raw Image, then Image.gz, then Image.lz4.
IMG_SRC=""
for cand in Image Image.gz Image.lz4 Image.gz-dtb; do
  if [ -f "$DIST/$cand" ]; then
    IMG_SRC="$DIST/$cand"
    break
  fi
done
if [ -z "$IMG_SRC" ]; then
  IMG_SRC="$(find -L "$WORK_DIR" -maxdepth 8 -path '*mgk_64_k66*' -name 'Image' -type f 2>/dev/null | head -n1 || true)"
fi
[ -n "$IMG_SRC" ] && [ -f "$IMG_SRC" ] || { echo "ERROR: built kernel image not found under $DIST" >&2; exit 1; }
# Keep the real filename: AnyKernel3 only decompresses Image.gz/Image.lz4 when the
# staged name says so, so renaming a compressed image to "Image" would flash garbage.
IMG_NAME="$(basename "$IMG_SRC")"
case "$IMG_NAME" in
  Image|Image.gz|Image.lz4|Image.gz-dtb) ;;
  *) echo "ERROR: unsupported kernel image name: $IMG_NAME" >&2; exit 1 ;;
esac
echo "Using kernel image: $IMG_SRC ($(stat -c%s "$IMG_SRC") bytes, staged as $IMG_NAME)"

# Stage the Eron AnyKernel3 rodin tree (already synced by repo).
AK_SRC="$WORK_DIR/anykernel"
[ -f "$AK_SRC/anykernel.sh" ] || { echo "ERROR: anykernel.sh missing in $AK_SRC" >&2; exit 1; }
[ -d "$AK_SRC/META-INF" ] || { echo "ERROR: META-INF missing in $AK_SRC" >&2; exit 1; }
[ -f "$AK_SRC/tools/ak3-core.sh" ] || { echo "ERROR: tools/ak3-core.sh missing" >&2; exit 1; }
for BIN in busybox fec httools_static lptools_static magiskboot magiskpolicy snapshotupdater_static; do
  test -s "$AK_SRC/tools/$BIN" || { echo "ERROR: AnyKernel3 tool missing: $BIN" >&2; exit 1; }
  MACH="$(od -A n -t x1 -j 18 -N 2 "$AK_SRC/tools/$BIN" | tr -d ' \n')"
  [ "$MACH" = "b700" ] || { echo "ERROR: AnyKernel3 tool $BIN not AArch64 (e_machine=$MACH)" >&2; exit 1; }
done

rm -rf "$ARTIFACT"
mkdir -p "$ARTIFACT"
cp -a "$AK_SRC/anykernel.sh" "$AK_SRC/META-INF" "$AK_SRC/tools" "$ARTIFACT/"
cp -a "$IMG_SRC" "$ARTIFACT/$IMG_NAME"
chmod 755 "$ARTIFACT/anykernel.sh" "$ARTIFACT/META-INF/com/google/android/update-binary" "$ARTIFACT/tools/"*
chmod 755 "$ARTIFACT/tools/ak3-core.sh"

# Update the flash-time kernel string with detected versions.
KSTRING="OSS Kernel ${KVER_FULL} - KSU-Next ${KSU_TAG} (${KSU_VERSION}) - SUSFS ${SUSFS_VER}"
sed -i "s|^kernel.string=.*|kernel.string=${KSTRING}|" "$ARTIFACT/anykernel.sh"
grep -qx "kernel.string=${KSTRING}" "$ARTIFACT/anykernel.sh"

# Optional simple banner.
printf '%s\n' \
  '+====================================+' \
  '|                                    |' \
  '|        O S S   K e r n e l         |' \
  '|        OSS Kernel by Tomkun        |' \
  '|                                    |' \
  '+====================================+' \
  > "$ARTIFACT/banner"

( cd "$ARTIFACT" && sha256sum "$IMG_NAME" > "$IMG_NAME.sha256" )
IMG_SIZE="$(stat -c%s "$ARTIFACT/$IMG_NAME")"
IMG_SHA="$(sha256sum "$ARTIFACT/$IMG_NAME" | cut -d' ' -f1)"

DS_PIN_VAL="${DS_PIN:-}"
NM_PIN_VAL="${NM_PIN:-}"
if [ "${USE_DS:-false}" = "true" ]; then
  [ -n "$DS_PIN_VAL" ] || { echo "ERROR: Droidspaces enabled but ds_commit is empty" >&2; exit 1; }
  DS_STATUS="enabled - ${DS_VER:-unknown} (${DS_PIN_VAL})"
else
  DS_STATUS="disabled"
  DS_VER="disabled"
fi
if [ "${USE_NOMOUNT:-false}" = "true" ]; then
  [ -n "$NM_PIN_VAL" ] || { echo "ERROR: NoMount enabled but nm_commit is empty" >&2; exit 1; }
  NM_STATUS="enabled - ${NM_VER:-unknown}, kernel wire ${NM_WIRE:-unknown} (${NM_PIN_VAL})"
else
  NM_STATUS="disabled"
  NM_VER="disabled"
fi

if [ "${SUSFS_FALLBACK:-false}" = "true" ]; then
  SUSFS_NOTE="${SUSFS_VER} (${SUSFS_PIN}, last known-good fallback: gki-android15-6.6 tip did not apply)"
else
  SUSFS_NOTE="${SUSFS_VER} (${SUSFS_PIN}, gki-android15-6.6 @ simonpunk/susfs4ksu)"
fi

BUILD_DATE="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
IN_REL="${RELEASE_TYPE:-}"
IN_DS="${USE_DS:-false}"
IN_NM="${USE_NOMOUNT:-false}"

cat > "$ARTIFACT/BuildInfo-$BASE.md" <<EOF
# OSS Kernel BuildInfo - $BASE

- Branch: ${GITHUB_REF_NAME}
- Manifest commit: ${GITHUB_SHA} (short: ${SHORT_SHA})
- Device: POCO X7 Pro (rodin)
- Kernel: ${KVER_FULL} (AOSP common ${KERNEL_REV:-unknown})
- KernelSU-Next: ${KSU_TAG} (${KSU_VERSION}, ${KSU_DESCRIBE:-$KSU_TAG}, dev-susfs @ pershoot/KernelSU-Next, commit ${KSU_SHA})
- SUSFS: ${SUSFS_NOTE}
- SUSFS preinit hooks: ${SUSFS_PREINIT:-none} (tiann-style preinit API vs KernelSU-Next)
- Droidspaces-OSS: ${DS_STATUS}
- NoMount: ${NM_STATUS}
- Eron device modules: 17.0 @ ${DEVICE_MODULES_SHA:-unknown}
- AnyKernel3: rodin @ ${ANYKERNEL_SHA:-unknown} (Eron-Evan/AnyKernel3)
- Toolchain: AOSP Clang (build.config.constants) + ThinLTO
- Build date: $BUILD_DATE
- Inputs: event=${GITHUB_EVENT_NAME}, release_type=${IN_REL:-default}, use_ds=${IN_DS}, use_nomount=${IN_NM}
- SUSFS pin source: $([ "${SUSFS_FALLBACK:-false}" = "true" ] && echo "last known-good fallback" || echo "floating gki-android15-6.6 tip")
- kernel.string: $KSTRING
- Image: $IMG_NAME, $IMG_SIZE bytes, sha256 $IMG_SHA
- Artifact: $BASE.zip (direct-flashable AnyKernel3 tree + this BuildInfo)
EOF

# Verify the staged tree zips cleanly and contains the required entries.
rm -f "$WORK_DIR/_verify_$BASE.zip"
( cd "$ARTIFACT" && zip -r -q -9 "$WORK_DIR/_verify_$BASE.zip" . )
ZIP_LIST="$(unzip -Z1 "$WORK_DIR/_verify_$BASE.zip")"
echo "$ZIP_LIST"
for ENTRY in 'META-INF/com/google/android/update-binary' 'anykernel.sh' "$IMG_NAME" 'banner' "BuildInfo-$BASE.md" "$IMG_NAME.sha256"; do
  grep -qx "$ENTRY" <<< "$ZIP_LIST" || { echo "ERROR: staged artifact missing entry: $ENTRY" >&2; exit 1; }
done
rm -f "$WORK_DIR/_verify_$BASE.zip"

{
  echo "## OSS Kernel Build - $BASE"
  echo ""
  echo "- Device: POCO X7 Pro (rodin)"
  echo "- Kernel: ${KVER_FULL} (AOSP common ${KERNEL_REV:-unknown})"
  echo "- KernelSU-Next: ${KSU_TAG} (${KSU_VERSION}) @ ${KSU_SHA}"
  echo "- SUSFS: ${SUSFS_VER} @ ${SUSFS_PIN} (preinit: ${SUSFS_PREINIT:-none}, fallback: ${SUSFS_FALLBACK:-false})"
  echo "- Droidspaces-OSS: ${DS_STATUS}"
  echo "- NoMount: ${NM_STATUS}"
  echo "- Eron device modules: 17.0 @ ${DEVICE_MODULES_SHA:-unknown}"
  echo "- AnyKernel3: rodin @ ${ANYKERNEL_SHA:-unknown}"
  echo "- Image: $(basename "$IMG_SRC"), ${IMG_SIZE} bytes, sha256 \`${IMG_SHA:0:16}...\`"
  echo "- Artifact: ${BASE}.zip (direct-flashable AnyKernel3 tree + BuildInfo)"
} >> "$GITHUB_STEP_SUMMARY"

{
  echo "artifact_name=$BASE"
  echo "kver=$KVER_FULL"
  echo "ds_ver_display=$DS_VER"
  echo "nm_ver_display=$NM_VER"
} >> "$GITHUB_OUTPUT"

#!/usr/bin/env bash
set -euo pipefail

RODIN_CONFIG="$WORK_DIR/kernel_device_modules-6.6/kernel/configs/rodin.config"
test -s "$RODIN_CONFIG"

set_cfg_file() {
  local file="$1" line="$2" sym
  case "$line" in
    '# CONFIG_'*' is not set')
      sym="${line#'# '}"; sym="${sym%' is not set'}"
      ;;
    CONFIG_*=*)
      sym="${line%%=*}"
      ;;
    *)
      echo "ERROR: unexpected config line: $line" >&2
      exit 1
      ;;
  esac
  sed -i "/^# ${sym} is not set$/d; /^${sym}=/d" "$file"
  printf '%s\n' "$line" >> "$file"
}

set_cfg() {
  set_cfg_file "$RODIN_CONFIG" "$1"
}

# KernelSU-Next + SUSFS.
set_cfg "CONFIG_KSU=y"
set_cfg "# CONFIG_KSU_DEBUG is not set"
set_cfg "# CONFIG_KSU_DISABLE_MANAGER is not set"
set_cfg "# CONFIG_KSU_DISABLE_POLICY is not set"
for sym in \
  CONFIG_KSU_SUSFS \
  CONFIG_KSU_SUSFS_SUS_PATH \
  CONFIG_KSU_SUSFS_SUS_MOUNT \
  CONFIG_KSU_SUSFS_SUS_KSTAT \
  CONFIG_KSU_SUSFS_SPOOF_UNAME \
  CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
  CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG \
  CONFIG_KSU_SUSFS_OPEN_REDIRECT \
  CONFIG_KSU_SUSFS_SUS_MAP; do
  set_cfg "${sym}=y"
done

# Droidspaces-OSS IPC/namespace fragment.
if [ "${USE_DS:-false}" = "true" ]; then
  DS_REQUIRED=(
    CONFIG_PID_NS
    CONFIG_SYSVIPC
    CONFIG_POSIX_MQUEUE
    CONFIG_IPC_NS
    CONFIG_DEVTMPFS
    CONFIG_BINFMT_MISC
    CONFIG_BINFMT_SCRIPT
    CONFIG_BINFMT_ELF
  )
  DS_EXTRA=(
    CONFIG_NETFILTER_XT_MATCH_ADDRTYPE
    CONFIG_IP6_NF_NAT
    CONFIG_IP6_NF_TARGET_MASQUERADE
    CONFIG_MACVLAN
    CONFIG_TMPFS_POSIX_ACL
    CONFIG_TMPFS_XATTR
  )
  for sym in "${DS_REQUIRED[@]}" "${DS_EXTRA[@]}"; do
    set_cfg "${sym}=y"
  done
  set_cfg "# CONFIG_USER_NS is not set"

  # The kernel Image is built from kernel-6.6/arch/arm64/configs/gki_defconfig
  # alone (the ack build config skips DEFCONFIG_OVERLAYS), so the device-modules
  # overlay never reaches it. Edit gki_defconfig in place and re-minimize it so
  # AOSP's POST_DEFCONFIG_CMDS=check_defconfig still matches the defconfig.
  GKI_DEFCONFIG="$WORK_DIR/kernel-6.6/arch/arm64/configs/gki_defconfig"
  test -s "$GKI_DEFCONFIG"
  cp "$GKI_DEFCONFIG" "$RUNNER_TEMP/gki.orig.defconfig"
  for sym in "${DS_REQUIRED[@]}" "${DS_EXTRA[@]}"; do
    set_cfg_file "$GKI_DEFCONFIG" "${sym}=y"
  done
  set_cfg_file "$GKI_DEFCONFIG" "# CONFIG_USER_NS is not set"

  KOUT="$RUNNER_TEMP/gki-savedefconfig"
  rm -rf "$KOUT"
  mkdir -p "$KOUT"
  CLANG_VERSION="$(sed -n 's/^CLANG_VERSION=//p' "$WORK_DIR/kernel-6.6/build.config.constants" 2>/dev/null | head -n1)"
  CLANG_BIN="$WORK_DIR/prebuilts/clang/host/linux-x86/clang-${CLANG_VERSION}/bin"
  if [ -z "$CLANG_VERSION" ] || [ ! -x "$CLANG_BIN/clang" ]; then
    CLANG_BIN="$(ls -d "$WORK_DIR"/prebuilts/clang/host/linux-x86/clang-*/bin 2>/dev/null | head -n1 || true)"
  fi
  if [ -n "$CLANG_BIN" ] && [ -d "$CLANG_BIN" ]; then
    export PATH="$CLANG_BIN:$PATH"
  fi
  if [ -d "$WORK_DIR/build/kernel/build-tools/path/linux-x86" ]; then
    export PATH="$WORK_DIR/build/kernel/build-tools/path/linux-x86:$PATH"
  fi
  make -s -C "$WORK_DIR/kernel-6.6" O="$KOUT" ARCH=arm64 LLVM=1 gki_defconfig
  for sym in "${DS_REQUIRED[@]}" "${DS_EXTRA[@]}"; do
    grep -qx "${sym}=y" "$KOUT/.config" || {
      echo "ERROR: ${sym}=y missing from gki_defconfig result" >&2
      exit 1
    }
  done
  grep -qx '# CONFIG_USER_NS is not set' "$KOUT/.config" || {
    echo "ERROR: CONFIG_USER_NS must stay disabled" >&2
    exit 1
  }
  grep -qx '# CONFIG_CFS_BANDWIDTH is not set' "$KOUT/.config" || {
    echo "ERROR: CONFIG_CFS_BANDWIDTH must stay disabled on GKI" >&2
    exit 1
  }
  grep -qx '# CONFIG_CGROUP_PIDS is not set' "$KOUT/.config" || {
    echo "ERROR: CONFIG_CGROUP_PIDS must stay disabled on GKI" >&2
    exit 1
  }
  make -s -C "$WORK_DIR/kernel-6.6" O="$KOUT" ARCH=arm64 LLVM=1 savedefconfig
  test -s "$KOUT/defconfig"

  # The runner's plain `make savedefconfig` lacks pahole/installed headers, so
  # Kconfig drops environment-gated options (DEBUG_INFO_BTF, UAPI_HEADER_TEST)
  # that Kleaf's toolchain enables. Restore only those known symbols from the
  # original defconfig; other missing symbols are defaults savedefconfig omits.
  python3 - "$RUNNER_TEMP/gki.orig.defconfig" "$KOUT/defconfig" <<'PY'
import sys
from pathlib import Path

RESTORE = {
    "CONFIG_DEBUG_INFO_BTF",
    "CONFIG_MODULE_ALLOW_BTF_MISMATCH",
    "CONFIG_UAPI_HEADER_TEST",
}

def cfg_lines(path):
    out = []
    for raw in Path(path).read_text().splitlines():
        line = raw.strip()
        if line.startswith("CONFIG_") or line.startswith("# CONFIG_"):
            out.append(line)
    return out

def sym(line):
    if line.startswith("# CONFIG_"):
        return line[2:].split(" ", 1)[0]
    return line.split("=", 1)[0]

orig_path, new_path = sys.argv[1:3]
orig = cfg_lines(orig_path)
new = cfg_lines(new_path)
present = {sym(line) for line in new}
to_restore = {sym(line) for line in orig} & RESTORE
if not to_restore:
    sys.exit("ERROR: none of the expected BTF/UAPI symbols found in original gki_defconfig")

for i, line in enumerate(orig):
    s = sym(line)
    if s not in to_restore or s in present:
        continue
    anchor = next((x for x in orig[i + 1:] if sym(x) in present), None)
    if anchor is not None:
        new.insert(new.index(anchor), line)
    else:
        prev = next((x for x in reversed(orig[:i]) if sym(x) in present), None)
        if prev is not None:
            new.insert(new.index(prev) + 1, line)
        else:
            new.append(line)
    present.add(s)

Path(new_path).write_text("\n".join(new) + "\n")
PY

  for sym in CONFIG_DEBUG_INFO_BTF CONFIG_MODULE_ALLOW_BTF_MISMATCH CONFIG_UAPI_HEADER_TEST; do
    grep -qx "${sym}=y" "$KOUT/defconfig" || {
      echo "ERROR: ${sym} lost from savedefconfig" >&2
      exit 1
    }
  done
  cp "$KOUT/defconfig" "$GKI_DEFCONFIG"
  echo "===== effective gki Droidspaces config ====="
  grep -E '^(CONFIG_(SYSVIPC|POSIX_MQUEUE|IPC_NS|PID_NS|DEVTMPFS|NETFILTER_XT_MATCH_ADDRTYPE|IP6_NF_NAT|IP6_NF_TARGET_MASQUERADE|MACVLAN|TMPFS_POSIX_ACL|TMPFS_XATTR)=y|# CONFIG_USER_NS is not set)' "$KOUT/.config" || true
  echo "===== end effective gki config ====="
fi

# NoMount.
if [ "${USE_NOMOUNT:-false}" = "true" ]; then
  set_cfg "CONFIG_NOMOUNT=y"
fi

# Preserve the rodin baseband_guard LSM entry and require it to stay intact.
grep -q 'baseband_guard' "$RODIN_CONFIG" || { echo "ERROR: baseband_guard missing from rodin.config" >&2; exit 1; }
grep -qx 'CONFIG_KSU=y' "$RODIN_CONFIG"
grep -qx 'CONFIG_KSU_SUSFS=y' "$RODIN_CONFIG"
echo "===== rodin.config added lines ====="
grep -E '^(CONFIG_KSU|CONFIG_NOMOUNT|CONFIG_PID_NS|CONFIG_SYSVIPC|CONFIG_POSIX_MQUEUE|CONFIG_IPC_NS|CONFIG_DEVTMPFS|CONFIG_BINFMT_|# CONFIG_USER_NS)' "$RODIN_CONFIG" || true
echo "===== end rodin.config ====="

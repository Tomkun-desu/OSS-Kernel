#!/usr/bin/env bash
set -euo pipefail

KERNEL="$WORK_DIR/kernel-6.6"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUSFS_URL="https://gitlab.com/simonpunk/susfs4ksu.git"
SUSFS_MIRROR="https://github.com/ShirkNeko/susfs4ksu.git"
SUSFS_BRANCH="gki-android15-6.6"
SUSFS_TIP=""

if [ -n "${SUSFS_PIN_INPUT:-}" ]; then
  [[ "$SUSFS_PIN_INPUT" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: susfs_pin must be a 40-char commit SHA" >&2; exit 1; }
  SUSFS_TIP="$SUSFS_PIN_INPUT"
  echo "SUSFS pin forced by dispatch input: $SUSFS_TIP"
fi

if [ -z "$SUSFS_TIP" ]; then
  for remote in "$SUSFS_URL" "$SUSFS_MIRROR"; do
    for i in 1 2 3 4 5; do
      SUSFS_TIP="$(git ls-remote "$remote" "refs/heads/$SUSFS_BRANCH" | awk '{print $1; exit}' || true)"
      [[ "$SUSFS_TIP" =~ ^[0-9a-f]{40}$ ]] && break || { SUSFS_TIP=""; sleep 15; }
    done
    if [[ "$SUSFS_TIP" =~ ^[0-9a-f]{40}$ ]]; then
      SUSFS_URL="$remote"
      break
    fi
  done
fi
[[ "$SUSFS_TIP" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: could not resolve SUSFS tip" >&2; exit 1; }
[ "$SUSFS_URL" = "$SUSFS_MIRROR" ] && echo "WARNING: GitLab unreachable, using GitHub mirror ($SUSFS_MIRROR)" >&2
echo "SUSFS tip: $SUSFS_TIP"

ensure_susfs_pin() {
  local pin="$1" remote i
  for remote in "$SUSFS_URL" "$SUSFS_MIRROR"; do
    if [ ! -d "$RUNNER_TEMP/susfs4ksu/.git" ]; then
      for i in 1 2 3 4 5; do
        rm -rf "${RUNNER_TEMP:?}/susfs4ksu"
        git clone --depth=1 -b "$SUSFS_BRANCH" "$remote" "$RUNNER_TEMP/susfs4ksu" && break || sleep 5
      done
    fi
    [ -d "$RUNNER_TEMP/susfs4ksu/.git" ] || continue
    for i in 1 2 3; do
      git -C "$RUNNER_TEMP/susfs4ksu" fetch --depth=1 origin "$pin" >/dev/null 2>&1 \
        && git -C "$RUNNER_TEMP/susfs4ksu" checkout -q "$pin" >/dev/null 2>&1 && break || sleep 10
    done
    if [ "$(git -C "$RUNNER_TEMP/susfs4ksu" rev-parse HEAD 2>/dev/null || true)" = "$pin" ]; then
      return 0
    fi
    rm -rf "${RUNNER_TEMP:?}/susfs4ksu"
  done
  return 1
}

SUSFS_PATCH=""
stage_susfs() {
  local pin="$1"
  ensure_susfs_pin "$pin" || { echo "ERROR: could not fetch SUSFS pin $pin" >&2; return 1; }
  rm -f "$KERNEL/fs/susfs.c" "$KERNEL/include/linux/susfs.h" \
        "$KERNEL/include/linux/susfs_def.h" "$KERNEL/"50_add_susfs_in_*.patch
  local candidates=( "$RUNNER_TEMP"/susfs4ksu/kernel_patches/50_add_susfs_in_*.patch )
  [ "${#candidates[@]}" -eq 1 ] || { echo "ERROR: expected exactly one 50_add_susfs patch, found ${#candidates[@]} at $pin" >&2; return 1; }
  SUSFS_PATCH="$(basename "${candidates[0]}")"
  cp -f "$RUNNER_TEMP/susfs4ksu/kernel_patches/fs/"* "$KERNEL/fs/"
  cp -f "$RUNNER_TEMP/susfs4ksu/kernel_patches/include/linux/"* "$KERNEL/include/linux/"
  cp -f "$RUNNER_TEMP/susfs4ksu/kernel_patches/$SUSFS_PATCH" "$KERNEL/"
  rm -f "$RUNNER_TEMP/susfs-adapted.patch"
  SUSFS_VER="$(grep -m1 '#define SUSFS_VERSION' "$RUNNER_TEMP/susfs4ksu/kernel_patches/include/linux/susfs.h" | awk -F'"' '{print $2}')"
  [ -n "$SUSFS_VER" ] || { echo "ERROR: SUSFS_VERSION not found at $pin" >&2; return 1; }
  echo "SUSFS patch file: $SUSFS_PATCH"
  echo "SUSFS_VERSION at ${pin:0:12}: $SUSFS_VER"
}

stage_susfs "$SUSFS_TIP" || exit 1
SUSFS_STAGED="$SUSFS_TIP"

SUSFS_TIP2="$(git ls-remote "$SUSFS_URL" "refs/heads/$SUSFS_BRANCH" | awk '{print $1; exit}' || true)"
if [ -n "${SUSFS_TIP2:-}" ] && [ "$SUSFS_TIP2" != "$SUSFS_TIP" ]; then
  echo "WARNING: SUSFS tip moved during fetch ($SUSFS_TIP -> $SUSFS_TIP2); building pinned $SUSFS_TIP" >&2
fi

TASK_MMU="$KERNEL/fs/proc/task_mmu.c"
TASK_MMU_BACKUP="$RUNNER_TEMP/task_mmu.c.susfs-orig"
cp -f "$TASK_MMU" "$TASK_MMU_BACKUP"
apply_susfs() {
  git -C "$KERNEL" apply --check "./$SUSFS_PATCH" 2>"$RUNNER_TEMP/susfs-apply.err" \
    && git -C "$KERNEL" apply "./$SUSFS_PATCH"
}
apply_susfs_adapted() {
  local adapted="$RUNNER_TEMP/susfs-adapted.patch"
  if [ ! -s "$adapted" ]; then
    python3 "$SCRIPT_DIR/normalize-susfs-patch.py" "$KERNEL/$SUSFS_PATCH" "$KERNEL" "$adapted" \
      || { echo "normalize-susfs-patch made no changes" >&2; return 1; }
  fi
  git -C "$KERNEL" apply --check "$adapted" 2>"$RUNNER_TEMP/susfs-apply.err" \
    && git -C "$KERNEL" apply "$adapted"
}
apply_susfs_adaptive() {
  apply_susfs && return 0
  echo "WARNING: $SUSFS_PATCH does not apply to the pristine tree:" >&2
  cat "$RUNNER_TEMP/susfs-apply.err" >&2 || true
  if apply_susfs_adapted; then
    echo "Applied context-normalized SUSFS patch (upstream context drift only)"
    return 0
  fi
  cat "$RUNNER_TEMP/susfs-apply.err" >&2 || true
  grep -q 'vma_data_pages' "$TASK_MMU" || return 1
  echo "Retrying with pgsize_migration symbol normalization (vma_data_pages -> vma_pages)..." >&2
  cp -f "$TASK_MMU_BACKUP" "$TASK_MMU"
  sed -i 's/vma_data_pages/vma_pages/g' "$TASK_MMU"
  if apply_susfs; then return 0; fi
  rm -f "$RUNNER_TEMP/susfs-adapted.patch"
  if apply_susfs_adapted; then
    echo "Applied context-normalized SUSFS patch after pgsize_migration normalization"
    return 0
  fi
  cat "$RUNNER_TEMP/susfs-apply.err" >&2 || true
  return 1
}

# Roll back only the staged SUSFS tree state before trying another pin.
reset_susfs_tree() {
  if [ -f "$TASK_MMU_BACKUP" ]; then
    cp -f "$TASK_MMU_BACKUP" "$TASK_MMU"
  else
    git -C "$KERNEL" checkout -- fs/proc/task_mmu.c 2>/dev/null || true
  fi
}

last_good_susfs_pin() {
  local tag url pin
  tag="$(gh api "repos/$GITHUB_REPOSITORY/releases?per_page=30" \
           --jq '[.[] | select((.tag_name | startswith("oss-kernel-")) or (.tag_name | startswith("eroxcore-")))][0].tag_name' 2>/dev/null || true)"
  [ -n "$tag" ] && [ "$tag" != "null" ] || return 1
  url="$(gh api "repos/$GITHUB_REPOSITORY/releases/tags/$tag" \
           --jq '[.assets[] | select(.name | startswith("BuildInfo"))][0].url' 2>/dev/null || true)"
  [ -n "$url" ] && [ "$url" != "null" ] || return 1
  pin="$(gh api -H "Accept: application/octet-stream" "$url" 2>/dev/null | awk '/^- SUSFS:/ {print; exit}' | grep -oE '[0-9a-f]{40}' | head -1 || true)"
  [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s' "$pin"
}

SUSFS_PIN_USED="$SUSFS_TIP"
SUSFS_FALLBACK="false"
if ! apply_susfs_adaptive; then
  echo "ERROR: SUSFS tip $SUSFS_TIP cannot be applied to this tree" >&2
  reset_susfs_tree
  LAST_GOOD="$(last_good_susfs_pin || true)"
  if [ -n "${LAST_GOOD:-}" ] && [ "$LAST_GOOD" != "$SUSFS_TIP" ]; then
    echo "WARNING: falling back to last known-good SUSFS pin $LAST_GOOD" >&2
    stage_susfs "$LAST_GOOD" || { echo "ERROR: could not stage fallback pin $LAST_GOOD" >&2; exit 1; }
    apply_susfs_adaptive || { echo "ERROR: fallback pin $LAST_GOOD does not apply either" >&2; exit 1; }
    SUSFS_PIN_USED="$LAST_GOOD"
    SUSFS_FALLBACK="true"
  else
    echo "ERROR: no known-good SUSFS pin available; pass susfs_pin or wait for upstream fix" >&2
    exit 1
  fi
fi

# scripts/kallsyms.c fixup: declare the iterator when the SUSFS patch forgets it.
if grep -q 'for (p = ksu_susfs_prefixes' "$KERNEL/scripts/kallsyms.c" 2>/dev/null \
   && ! grep -qE 'const char \* ?const \*p;' "$KERNEL/scripts/kallsyms.c"; then
  sed -i 's/^\([[:space:]]*\)static const char \* const ksu_susfs_prefixes\[\] = {/\1const char * const *p;\n&/' "$KERNEL/scripts/kallsyms.c"
  grep -qE 'const char \* ?const \*p;' "$KERNEL/scripts/kallsyms.c" \
    || { echo "ERROR: could not declare p for ksu_susfs_prefixes in scripts/kallsyms.c" >&2; exit 1; }
  echo "kallsyms fixup: declared p for ksu_susfs_prefixes"
fi

# KernelSU preinit API drift guard.
SUSFS_PREINIT="none"
EXEC_C="$KERNEL/fs/exec.c"
SUSFS_DEF="$KERNEL/include/linux/susfs_def.h"
KSU_SRC="$(readlink -f "$KERNEL/drivers/kernelsu" 2>/dev/null || true)"
[ -n "$KSU_SRC" ] && [ -d "$KSU_SRC" ] || KSU_SRC=""
echo "KernelSU sources used for the preinit API check: ${KSU_SRC:-<not found>}"
if grep -q 'ksu_setup_preinit_file\|ksu_preinit_handle_post_execveat' "$EXEC_C"; then
  if [ -n "$KSU_SRC" ] && grep -rqs 'ksu_setup_preinit_file' "$KSU_SRC"; then
    SUSFS_PREINIT="enabled"
    echo "SUSFS preinit hooks: KernelSU provides the tiann API, left enabled."
  elif grep -q '^#define KSU_NO_PREINIT' "$SUSFS_DEF"; then
    SUSFS_PREINIT="disabled"
    echo "SUSFS preinit hooks: KSU_NO_PREINIT already present in susfs_def.h."
  else
    if [ -z "$KSU_SRC" ]; then
      echo "WARNING: KernelSU sources not found; assuming no tiann preinit API." >&2
    fi
    echo "WARNING: defining KSU_NO_PREINIT in include/linux/susfs_def.h to compile out preinit calls." >&2
    printf '\n/* OSS Kernel: KernelSU does not expose the tiann-style preinit API. */\n#define KSU_NO_PREINIT\n' >> "$SUSFS_DEF"
    SUSFS_PREINIT="disabled"
  fi
  awk '/#ifndef[ \t]+KSU_NO_PREINIT/ { d++ }
       /#endif.*KSU_NO_PREINIT/ { if (d > 0) d-- }
       /ksu_setup_preinit_file|ksu_preinit_handle_post_execveat/ { if (d <= 0) { printf "UNGUARDED preinit symbol at fs/exec.c:%d\n", NR; bad = 1 } }
       END { exit bad ? 1 : 0 }' "$EXEC_C" \
    || { echo "ERROR: preinit symbols in fs/exec.c are not fully guarded; refusing to continue" >&2; exit 1; }
fi
# Gate KernelSU-Next SUSFS supercalls when the floating 6.6 SUSFS branch lags
# behind KernelSU-Next's ABI (self-disabling when the ABI is present).
if grep -qs 'define CMD_SUSFS_SET_SUS_PATH_UID_FILTER' "$SUSFS_DEF" "$KERNEL/include/linux/susfs.h"; then
  echo "SUSFS provides sus_path_uid_filter: KernelSU call sites left enabled."
else
  echo "SUSFS lacks sus_path_uid_filter: gating KernelSU call sites."
  if [ -n "$KSU_SRC" ] && [ -d "$KSU_SRC" ]; then
    python3 - "$KSU_SRC" <<'PY'
import sys
from pathlib import Path

root = Path(sys.argv[1])

def replace_once(rel, old, new, label):
    p = root / rel
    if not p.exists():
        print("skip missing: " + rel)
        return
    s = p.read_text()
    if new in s:
        print("already gated: " + label)
        return
    n = s.count(old)
    if n == 0:
        print("not present: " + label)
        return
    p.write_text(s.replace(old, new, 1))
    print("gated: " + label)

replace_once(
    "supercall/dispatch.c",
    "        case CMD_SUSFS_SET_SUS_PATH_UID_FILTER:\n"
    "            susfs_set_sus_path_uid_filter(arg);\n"
    "            return 0;\n",
    "#ifdef CMD_SUSFS_SET_SUS_PATH_UID_FILTER\n"
    "        case CMD_SUSFS_SET_SUS_PATH_UID_FILTER:\n"
    "            susfs_set_sus_path_uid_filter(arg);\n"
    "            return 0;\n"
    "#endif\n",
    "dispatch.c sus_path_uid_filter",
)
replace_once(
    "supercall/dispatch.c",
    "#ifdef CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER\n"
    "        case CMD_SUSFS_SET_PRIORITY_UID_FILTER:\n",
    "#if defined(CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER) && defined(CMD_SUSFS_SET_PRIORITY_UID_FILTER)\n"
    "        case CMD_SUSFS_SET_PRIORITY_UID_FILTER:\n",
    "dispatch.c priority_uid_filter",
)
replace_once(
    "manager/throne_tracker.h",
    "#ifdef CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER\n"
    "\t// Renew the priority uid bitmap filter\n"
    "\tsusfs_parse_priority_app_strings();\n"
    "#endif\n",
    "#if defined(CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER) && defined(CMD_SUSFS_SET_PRIORITY_UID_FILTER)\n"
    "\t// Renew the priority uid bitmap filter\n"
    "\tsusfs_parse_priority_app_strings();\n"
    "#endif\n",
    "throne_tracker.h priority renew",
)
replace_once(
    "manager/throne_tracker.h",
    "#ifdef CONFIG_KSU_SUSFS_SUS_PATH\n"
    "\t// Renew the sus path uid bitmap filter\n"
    "\tsusfs_parse_sus_path_app_strings();\n"
    "#endif\n",
    "#if defined(CONFIG_KSU_SUSFS_SUS_PATH) && defined(CMD_SUSFS_SET_SUS_PATH_UID_FILTER)\n"
    "\t// Renew the sus path uid bitmap filter\n"
    "\tsusfs_parse_sus_path_app_strings();\n"
    "#endif\n",
    "throne_tracker.h sus_path renew",
)
p = root / "manager/pkg_observer.c"
if p.exists():
    s = p.read_text()
    old = (
        "    // Renew the sus path uid bitmap filter\n"
        "    susfs_parse_sus_path_app_strings();\n"
    )
    new = (
        "#ifdef CMD_SUSFS_SET_SUS_PATH_UID_FILTER\n"
        "    // Renew the sus path uid bitmap filter\n"
        "    susfs_parse_sus_path_app_strings();\n"
        "#endif\n"
    )
    n = s.count(old)
    if n and new not in s:
        p.write_text(s.replace(old, new))
        print(f"gated: pkg_observer.c sus_path renew x{n}")
    elif n:
        print("already gated: pkg_observer.c sus_path renew")
    else:
        print("not present: pkg_observer.c sus_path renew")
PY
  else
    echo "WARNING: KernelSU sources not found; cannot gate SUSFS ABI call sites." >&2
  fi
fi

echo "susfs_commit=$SUSFS_PIN_USED" >> "$GITHUB_OUTPUT"
echo "susfs_ver=$SUSFS_VER" >> "$GITHUB_OUTPUT"
echo "susfs_fallback=$SUSFS_FALLBACK" >> "$GITHUB_OUTPUT"
echo "susfs_preinit=$SUSFS_PREINIT" >> "$GITHUB_OUTPUT"

# Restore the stock pgsize_migration symbol on the two pre-existing call sites.
# Only when the base tree actually carries pgsize_migration (AOSP 6.6.143 does);
# otherwise keep the adaptive vma_pages spelling that just applied cleanly.
if [ -f "$KERNEL/include/linux/pgsize_migration.h" ]; then
  sed -i 's/^\tif (vma_pages(vma))$/\tif (vma_data_pages(vma))/; s/^\tif (!vma_pages(vma))$/\tif (!vma_data_pages(vma))/' "$TASK_MMU"
fi

# VMA_PAD_START fallback when the base tree lacks pgsize_migration helpers.
if grep -q 'VMA_PAD_START(' "$TASK_MMU" && ! grep -qE '#include <linux/pgsize_migration(_inline)?\.h>|define VMA_PAD_START' "$TASK_MMU"; then
  sed -i '1a #ifndef VMA_PAD_START\n#define VMA_PAD_START(vma) ((vma)->vm_end)\n#endif' "$TASK_MMU"
fi

echo "SUSFS pin used: $SUSFS_PIN_USED (staged tip was $SUSFS_STAGED, fallback=$SUSFS_FALLBACK)"
echo "SUSFS_VERSION: $SUSFS_VER"
echo "SUSFS preinit hooks: $SUSFS_PREINIT"
ls -l "$KERNEL/fs/susfs.c" "$KERNEL/include/linux/susfs.h" "$KERNEL/include/linux/susfs_def.h"

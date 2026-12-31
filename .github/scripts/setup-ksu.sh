#!/usr/bin/env bash
set -euo pipefail

KERNEL="$WORK_DIR/kernel-6.6"
KSU_URL="https://github.com/pershoot/KernelSU-Next.git"
KSU_BRANCH="dev-susfs"
KSU_DIR="$KERNEL/KernelSU-Next"

if [ -n "${KSU_PIN_INPUT:-}" ]; then
  [[ "$KSU_PIN_INPUT" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: ksu_pin must be a 40-char commit SHA" >&2; exit 1; }
  KSU_TIP="$KSU_PIN_INPUT"
  echo "KernelSU-Next pin forced by dispatch input: $KSU_TIP"
else
  KSU_TIP="$(git ls-remote "$KSU_URL" "refs/heads/$KSU_BRANCH" | awk '{print $1; exit}')"
  [[ "$KSU_TIP" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: could not resolve KernelSU-Next $KSU_BRANCH tip" >&2; exit 1; }
fi
echo "KernelSU-Next tip: $KSU_TIP"

if [ ! -d "$KSU_DIR/.git" ]; then
  rm -rf "$KSU_DIR"
  ok=false
  for i in 1 2 3; do
    if git clone "$KSU_URL" "$KSU_DIR"; then ok=true; break; fi
    rm -rf "$KSU_DIR"
    sleep 10
  done
  [ "$ok" = true ] || { echo "ERROR: KernelSU-Next clone failed" >&2; exit 1; }
fi

ok=false
for i in 1 2 3; do
  if git -C "$KSU_DIR" fetch --tags "$KSU_URL" \
      "+refs/heads/$KSU_BRANCH:refs/remotes/origin/$KSU_BRANCH" \
      "+refs/heads/dev:refs/remotes/origin/dev"; then
    ok=true
    break
  fi
  sleep 10
done
[ "$ok" = true ] || { echo "ERROR: KernelSU-Next fetch failed" >&2; exit 1; }

# Force-pushed KernelSU-Next tips can vanish from git history while GitHub's
# codeload archive for the pinned SHA remains available. Prefer git (needed to
# compute the versionCode from rev-list), and fall back to the archive for a
# small allowlist of tested pins with their known version metadata.
if git -C "$KSU_DIR" cat-file -e "${KSU_TIP}^{commit}" 2>/dev/null || \
   git -C "$KSU_DIR" fetch "$KSU_URL" "$KSU_TIP" 2>/dev/null; then
  # Full clone is required: Kbuild derives versionCode from git rev-list --count.
  if [ "$(git -C "$KSU_DIR" rev-parse --is-shallow-repository)" != "false" ]; then
    echo "ERROR: KernelSU-Next clone is shallow; versionCode would be wrong" >&2
    exit 1
  fi

  git -C "$KSU_DIR" checkout -B "$KSU_BRANCH" "$KSU_TIP"
  [ "$(git -C "$KSU_DIR" rev-parse HEAD)" = "$KSU_TIP" ] || { echo "ERROR: KernelSU-Next checkout mismatch" >&2; exit 1; }
  [ "$(git -C "$KSU_DIR" branch --show-current)" = "$KSU_BRANCH" ] || { echo "ERROR: KernelSU-Next branch mismatch" >&2; exit 1; }

  # Mirror kernel/Kbuild: 30000 + rev-list --count $(merge-base HEAD origin/dev).
  BASE_COMMIT="$(git -C "$KSU_DIR" merge-base HEAD refs/remotes/origin/dev 2>/dev/null || true)"
  [ -n "$BASE_COMMIT" ] || { echo "ERROR: KernelSU-Next merge-base with origin/dev not found" >&2; exit 1; }
  KSU_VERSION=$((30000 + $(git -C "$KSU_DIR" rev-list --count "$BASE_COMMIT")))
  KSU_TAG="$(git -C "$KSU_DIR" describe --tags --abbrev=0 "$BASE_COMMIT" 2>/dev/null || echo unknown)"
  KSU_DESCRIBE="$(git -C "$KSU_DIR" describe --tags --long --abbrev=8 "$BASE_COMMIT" 2>/dev/null || echo "$KSU_TAG")"
else
  echo "WARNING: KernelSU-Next commit $KSU_TIP vanished from git history; using codeload archive" >&2
  case "$KSU_TIP" in
    a5438d941958064fa35bb46c0d7dc77eb1d8f6ac)
      TARBALL_SHA256=7a1df0950d1c271c09fba2fd08f69ea1efd3ca402fe63a882f42dd4a3652fbd9
      KSU_VERSION=33796; KSU_TAG=v3.4.2; KSU_DESCRIBE=v3.4.2-441-g71390fb5 ;;
    99b6f4c123bad9e4fb4b904447e24f9d0ca95b36)
      TARBALL_SHA256=8b23836d6389c6554925b7ee79528a5acecfc87eb5c1812aa0af2f71f0229997
      KSU_VERSION=33794; KSU_TAG=v3.4.2; KSU_DESCRIBE=v3.4.2-439-g44e01302 ;;
    5cb78aaeedb16e160c8a939fc6dcc7823d36bdc5)
      TARBALL_SHA256=c5b2a18f8f595188786e13137c15a13f87015275166063f5db7b92138c8b43f5
      KSU_VERSION=33793; KSU_TAG=v3.4.2; KSU_DESCRIBE=v3.4.2-438-g7f295cc4 ;;
    63da0cb80ed5da28cdaa6c6c13dd0f79c832c2a3)
      TARBALL_SHA256=6f874830f2c54abbfadfdda49622954ae97494213f3e0af32db67dbe5308f0c8
      KSU_VERSION=33777; KSU_TAG=v3.4.2; KSU_DESCRIBE=v3.4.2-422-g5f62366c ;;
    *)
      echo "ERROR: KernelSU-Next commit $KSU_TIP is not fetchable and not in the archive allowlist" >&2
      exit 1 ;;
  esac
  TMP_TGZ="$RUNNER_TEMP/ksu-$KSU_TIP.tar.gz"
  curl -fsSL --retry 5 --retry-delay 5 -o "$TMP_TGZ" \
    "https://codeload.github.com/pershoot/KernelSU-Next/tar.gz/$KSU_TIP"
  echo "$TARBALL_SHA256  $TMP_TGZ" | sha256sum -c -
  rm -rf "$KSU_DIR"
  mkdir -p "$KSU_DIR"
  tar -xzf "$TMP_TGZ" -C "$KSU_DIR" --strip-components=1
  rm -f "$TMP_TGZ"
  test -s "$KSU_DIR/kernel/Kbuild"
fi
echo "KernelSU-Next versionCode: $KSU_VERSION"
echo "KernelSU-Next tag: $KSU_TAG ($KSU_DESCRIBE)"

# Kleaf's source filegroup excludes dotfiles, so KernelSU-Next/.git may not be
# visible inside the Bazel sandbox. Hard-code the same values as the fallback
# constants in kernel/Kbuild so KSU_VERSION never degrades to 1.
KSU_KBUILD="$KSU_DIR/kernel/Kbuild"
[ -f "$KSU_KBUILD" ] || { echo "ERROR: $KSU_KBUILD not found" >&2; exit 1; }
grep -q '^KSU_VERSION_FALLBACK := ' "$KSU_KBUILD" || { echo "ERROR: KSU_VERSION_FALLBACK not found in Kbuild" >&2; exit 1; }
grep -q '^KSU_VERSION_TAG_FALLBACK := ' "$KSU_KBUILD" || { echo "ERROR: KSU_VERSION_TAG_FALLBACK not found in Kbuild" >&2; exit 1; }
sed -i "s/^KSU_VERSION_FALLBACK := .*/KSU_VERSION_FALLBACK := $KSU_VERSION/" "$KSU_KBUILD"
sed -i "s/^KSU_VERSION_TAG_FALLBACK := .*/KSU_VERSION_TAG_FALLBACK := $KSU_TAG/" "$KSU_KBUILD"
grep -qx "KSU_VERSION_FALLBACK := $KSU_VERSION" "$KSU_KBUILD"
grep -qx "KSU_VERSION_TAG_FALLBACK := $KSU_TAG" "$KSU_KBUILD"
echo "KernelSU-Next Kbuild fallback pinned to version $KSU_VERSION / tag $KSU_TAG"

# Wire KernelSU-Next as drivers/kernelsu.
if [ -e "$KERNEL/drivers/kernelsu" ] && [ ! -L "$KERNEL/drivers/kernelsu" ]; then
  echo "ERROR: $KERNEL/drivers/kernelsu exists and is not a symlink" >&2
  exit 1
fi
ln -sfn ../KernelSU-Next/kernel "$KERNEL/drivers/kernelsu"
test -d "$KERNEL/drivers/kernelsu"

if ! grep -q 'source "drivers/kernelsu/Kconfig"' "$KERNEL/drivers/Kconfig"; then
  printf '\nsource "drivers/kernelsu/Kconfig"\n' >> "$KERNEL/drivers/Kconfig"
fi
if ! grep -q 'obj-$(CONFIG_KSU) += kernelsu/' "$KERNEL/drivers/Makefile"; then
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KERNEL/drivers/Makefile"
fi
grep -q 'source "drivers/kernelsu/Kconfig"' "$KERNEL/drivers/Kconfig"
grep -q 'obj-$(CONFIG_KSU) += kernelsu/' "$KERNEL/drivers/Makefile"

{
  echo "ksu_sha=$KSU_TIP"
  echo "ksu_version=$KSU_VERSION"
  echo "ksu_tag=$KSU_TAG"
  echo "ksu_describe=$KSU_DESCRIBE"
} >> "$GITHUB_OUTPUT"

#!/bin/sh
# Package MuseLauncher-1.5.7-source.zip from the WORKTREE, by manifest.
#
# Why this script exists (the three-way trap): HEAD, the git index and the
# worktree can all disagree (staged-but-then-edited files show as MM,
# new files may be untracked, deletions unstaged). Packaging from HEAD
# (`git archive HEAD`) ships the old committed tree; packaging from the
# index ships a half-staged mix; a bare `zip -r .` ships build junk and
# anything else lying around. The source of truth for a release package
# is the worktree, restricted to Scripts/source-manifest.txt.
#
# Divergence is therefore an ERROR by default, not a warning that scrolls
# past: if HEAD, the index and the worktree do not all describe the same
# 57-file tree, this script lists exactly how they differ and exits 1.
# Packaging a diverged worktree is still supported -- that is the normal
# "push the zip to an old main" flow -- but only when the packager says
# so explicitly with --allow-diverged-worktree, so nobody ships a
# half-staged mix by accident or pushes a zip believing it matches HEAD.
#
# This script also:
#   * takes exactly the manifest files, from the worktree, nothing else;
#   * refuses missing/empty/symlinked manifest files and hidden/;
#   * refuses untracked, non-ignored files that are NOT in the manifest
#     (they would otherwise be silently left out of the package);
#   * runs the structured validator (plist/privacy pairing/strings/
#     L10n/icon/project values) before packaging;
#   * enforces the same size caps unpack-source.yml enforces
#     (zip <= 16 MiB, total uncompressed <= 64 MiB, per file <= 8 MiB,
#     entries <= 512), so a package that passes here cannot fail there;
#   * writes a deterministic zip (manifest order, fixed 1980 timestamp)
#     and verifies its listing, CRCs and bundled plist/privacy before
#     reporting.
#
# Usage:
#   Scripts/package-source.sh [--check] [--allow-diverged-worktree] [output]
# --check validates everything (including the divergence gate) and
# writes nothing. Output, if given, must be a path whose basename is
# exactly MuseLauncher-1.5.7-source.zip, in an existing directory, and
# either the repo root or outside the repo -- never a manifest file,
# never a repo subdirectory (the zip would become stray tree content).
# Default output: MuseLauncher-1.5.7-source.zip in the repo root.
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
MANIFEST="Scripts/source-manifest.txt"
CHECK=0
ALLOW_DIVERGED=0
OUT=""
for arg in "$@"; do
  case "$arg" in
    --check) CHECK=1 ;;
    --allow-diverged-worktree) ALLOW_DIVERGED=1 ;;
    -*) echo "error: unknown option $arg" >&2; exit 2 ;;
    *)
      [ -z "$OUT" ] || { echo "error: more than one output path given" >&2; exit 2; }
      OUT="$arg" ;;
  esac
done
[ -n "$OUT" ] || OUT="MuseLauncher-1.5.7-source.zip"
case "$OUT" in
  */*) OUT_DIR="${OUT%/*}"; OUT_BASE="${OUT##*/}" ;;
  *) OUT_DIR="."; OUT_BASE="$OUT" ;;
esac
[ -n "$OUT_DIR" ] || OUT_DIR="/"
[ "$OUT_BASE" = "MuseLauncher-1.5.7-source.zip" ] \
  || { echo "error: output basename must be MuseLauncher-1.5.7-source.zip, got $OUT_BASE" >&2; exit 2; }
[ -d "$OUT_DIR" ] || { echo "error: output directory does not exist: $OUT_DIR" >&2; exit 2; }
OUT_ABS="$(CDPATH= cd -- "$OUT_DIR" && pwd)/$OUT_BASE"
case "$OUT_ABS" in
  "$ROOT/$OUT_BASE") ;;
  "$ROOT"/*)
    echo "error: output inside the repo is only allowed at the repo root: $OUT_ABS" >&2
    exit 2 ;;
esac
[ ! -L "$OUT_ABS" ] || { echo "error: output is a symlink: $OUT_ABS" >&2; exit 1; }
test -f "$MANIFEST" || { echo "error: $MANIFEST missing" >&2; exit 1; }
if [ -e hidden ] || [ -L hidden ]; then
  echo "error: hidden/ must not be in the repository or the package" >&2; exit 1
fi
command -v python3 >/dev/null 2>&1 || { echo "error: python3 required" >&2; exit 1; }
# Structured validation replaces the old grep pins (version/Bundle ID/
# privacy category<->reason pairing/permission keys/document types/
# bilingual strings/L10n/icon/manifest-vs-tree/script exec bits).
sh Scripts/validate-swift-syntax.sh --structured "$ROOT"
# Manifest hygiene: sorted, unique, exactly the 1.5.7 (47) 57-file set.
LIST="$(grep -v '^#' "$MANIFEST" | grep -v '^$')"
COUNT="$(printf '%s\n' "$LIST" | wc -l | tr -d ' ')"
[ "$COUNT" -eq 57 ] || { echo "error: manifest has $COUNT entries, expected exactly 57 for 1.5.7 (47)" >&2; exit 1; }
printf '%s\n' "$LIST" | LC_ALL=C sort -c 2>/dev/null \
  || { echo "error: $MANIFEST list is not sorted" >&2; exit 1; }
DUPES="$(printf '%s\n' "$LIST" | uniq -d)"
[ -z "$DUPES" ] || { echo "error: duplicate manifest entries: $DUPES" >&2; exit 1; }
TOTAL=0
for f in $LIST; do
  case "$f" in
    hidden|hidden/*) echo "error: manifest must not contain hidden/: $f" >&2; exit 1 ;;
    /*|*..*) echo "error: bad manifest path: $f" >&2; exit 1 ;;
  esac
  [ ! -L "$f" ] || { echo "error: manifest file is a symlink: $f" >&2; exit 1; }
  [ -f "$f" ] || { echo "error: manifest file missing from worktree: $f" >&2; exit 1; }
  [ -s "$f" ] || { echo "error: manifest file is empty: $f" >&2; exit 1; }
  SIZE="$(wc -c < "$f" | tr -d ' ')"
  [ "$SIZE" -le 8388608 ] || { echo "error: $f is $SIZE bytes (> 8 MiB cap)" >&2; exit 1; }
  TOTAL=$((TOTAL + SIZE))
done
[ "$TOTAL" -le 67108864 ] || { echo "error: total uncompressed $TOTAL bytes (> 64 MiB cap)" >&2; exit 1; }
# Three-way divergence gate: HEAD tree vs index vs worktree vs manifest.
DIVERGED=0
if git rev-parse --git-dir >/dev/null 2>&1; then
  HEAD_SHA="$(git rev-parse HEAD 2>/dev/null || echo none)"
  echo "HEAD:    $HEAD_SHA"
  WORKTMP="$(mktemp -d)"
  trap 'rm -rf "$WORKTMP"' EXIT INT TERM
  printf '%s\n' "$LIST" | LC_ALL=C sort > "$WORKTMP/manifest.txt"
  if [ "$HEAD_SHA" != "none" ]; then
    git ls-tree -r --name-only HEAD | LC_ALL=C sort > "$WORKTMP/head.txt"
  else
    : > "$WORKTMP/head.txt"
  fi
  git ls-files | LC_ALL=C sort > "$WORKTMP/index.txt"
  STAGED="$(git diff --cached --name-only)"
  UNSTAGED="$(git diff --name-only)"
  UNTRACKED="$(git ls-files --others --exclude-standard)"
  echo "index vs HEAD: $(printf '%s' "$STAGED" | grep -c . || true) staged file(s); worktree vs index: $(printf '%s' "$UNSTAGED" | grep -c . || true) unstaged file(s)"
  if ! cmp -s "$WORKTMP/manifest.txt" "$WORKTMP/head.txt"; then
    DIVERGED=1
    echo "DIVERGENCE: HEAD tree file set != 57-file manifest (< manifest, > HEAD):" >&2
    diff "$WORKTMP/manifest.txt" "$WORKTMP/head.txt" >&2 || true
  fi
  if ! cmp -s "$WORKTMP/manifest.txt" "$WORKTMP/index.txt"; then
    DIVERGED=1
    echo "DIVERGENCE: index file set != 57-file manifest (< manifest, > index):" >&2
    diff "$WORKTMP/manifest.txt" "$WORKTMP/index.txt" >&2 || true
  fi
  if [ -n "$STAGED" ]; then
    DIVERGED=1
    echo "DIVERGENCE: staged changes not in HEAD:" >&2
    printf '%s\n' "$STAGED" | sed 's/^/  staged: /' >&2
  fi
  if [ -n "$UNSTAGED" ]; then
    DIVERGED=1
    echo "DIVERGENCE: unstaged worktree changes not in the index:" >&2
    printf '%s\n' "$UNSTAGED" | sed 's/^/  unstaged: /' >&2
  fi
  # Untracked files outside the manifest would be silently omitted:
  # refuse regardless of --allow-diverged-worktree (except the output).
  for f in $UNTRACKED; do
    [ "$ROOT/$f" = "$OUT_ABS" ] && continue
    if printf '%s\n' "$LIST" | grep -qx "$f"; then
      DIVERGED=1
      echo "DIVERGENCE: manifest file is untracked (not in HEAD/index): $f" >&2
    else
      echo "error: untracked file not in manifest (would be omitted): $f" >&2; exit 1
    fi
  done
  if [ "$DIVERGED" -eq 1 ]; then
    if [ "$ALLOW_DIVERGED" -eq 1 ]; then
      echo "WARNING: packaging the WORKTREE manifest despite the divergence above"
      echo "         (--allow-diverged-worktree). The zip will NOT match HEAD"
      echo "         ($HEAD_SHA) or the index. Push only the zip; do not use"
      echo "         git archive HEAD or the index as the package source."
    else
      echo "error: HEAD / index / worktree disagree (see DIVERGENCE lines above)." >&2
      echo "       Refusing to package: a zip built now would not match HEAD or" >&2
      echo "       the index, and pushing the wrong tree builds/publishes stale" >&2
      echo "       source or trips the CI guard. Either commit/stage so all" >&2
      echo "       three agree, or re-run with --allow-diverged-worktree to" >&2
      echo "       package the worktree manifest deliberately." >&2
      exit 1
    fi
  else
    echo "HEAD / index / worktree agree on the 57-file manifest."
  fi
else
  echo "WARNING: not a git worktree; divergence check skipped" >&2
fi
echo "Manifest: $COUNT files, $TOTAL bytes uncompressed (caps: 512 / 64 MiB)"
if [ "$CHECK" -eq 1 ]; then
  echo "Check passed. (No zip written; this is not a package.)"
  exit 0
fi
TMP="$OUT_ABS.tmp.$$"
trap 'rm -f "$TMP"; [ -n "${WORKTMP:-}" ] && rm -rf "$WORKTMP" || true' EXIT INT TERM
printf '%s\n' "$LIST" | python3 -c '
import sys, zipfile
out = sys.argv[1]
names = [line.rstrip("\n") for line in sys.stdin if line.strip()]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for name in names:
        info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        info.create_system = 3
        info.external_attr = (0o755 if name.endswith(".sh") else 0o644) << 16
        with open(name, "rb") as fh:
            z.writestr(info, fh.read())
' "$TMP"
ZSIZE="$(wc -c < "$TMP" | tr -d ' ')"
[ "$ZSIZE" -le 16777216 ] || { echo "error: zip is $ZSIZE bytes (> 16 MiB cap)" >&2; exit 1; }
# Verify the written zip: exact manifest listing/order, CRCs, exec bits,
# and that the bundled plist/privacy still parse with exact pairing.
printf '%s\n' "$LIST" | python3 -c '
import plistlib, sys, zipfile
expected = [line.rstrip("\n") for line in sys.stdin if line.strip()]
with zipfile.ZipFile(sys.argv[1]) as z:
    bad = z.testzip()
    assert bad is None, f"corrupt entry: {bad}"
    assert z.namelist() == expected, "zip listing != manifest"
    for info in z.infolist():
        mode = (info.external_attr >> 16) & 0o777
        want = 0o755 if info.filename.endswith(".sh") else 0o644
        assert mode == want, f"{info.filename} mode {oct(mode)} != {oct(want)}"
    plistlib.loads(z.read("Info.plist"))
    privacy = plistlib.loads(z.read("PrivacyInfo.xcprivacy"))
    got = {e["NSPrivacyAccessedAPIType"]: e["NSPrivacyAccessedAPITypeReasons"]
           for e in privacy["NSPrivacyAccessedAPITypes"]}
    assert got == {
        "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
        "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
        "NSPrivacyAccessedAPICategoryDiskSpace": ["E174.1"],
    }, f"privacy pairing in zip wrong: {got}"
' "$TMP"
mv "$TMP" "$OUT_ABS"
trap - EXIT INT TERM
[ -n "${WORKTMP:-}" ] && rm -rf "$WORKTMP" || true
ls -lh "$OUT_ABS"
if command -v sha256sum >/dev/null 2>&1; then sha256sum "$OUT_ABS"; else shasum -a 256 "$OUT_ABS"; fi
echo "Packaged $COUNT worktree files into $OUT_ABS"

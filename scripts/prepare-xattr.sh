#!/usr/bin/env bash
#
# Unpack the exact `xattr` crate the lockfile pins and teach it about iOS.
#
# iOS has Darwin's getxattr/setxattr/listxattr/removexattr, byte for byte the
# same as macOS, but the crate's platform table lists only macos. Unpatched, it
# compiles its `unsupported` fallback and every call fails at runtime -- which
# is what `cp -a` reports as
#
#   cp: setting attributes for '...': unsupported platform
#
# Cargo cannot subtract or amend a registry dependency in place, so the source
# is taken from the registry cache (the .crate tarball cargo already verified
# against the lockfile checksum), patched, and handed back through
# `--config patch.crates-io.xattr.path=...`. No fork, no vendored tree: the
# patch applies to a byte-identical copy of the published crate.
#
# Prints the patched source directory on stdout (the last line).

set -Eeuo pipefail

if [[ "$#" -ne 3 ]]; then
    echo "usage: $0 <cargo-root> <cargo-home> <work-dir>" >&2
    exit 64
fi

cargo_root="$1"
cargo_home="$2"
work_dir="$3"
repository_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
patch_file="$repository_root/patches/dependencies/xattr-0001-support-ios.patch"

[[ -f "$patch_file" ]] || { echo "error: missing $patch_file" >&2; exit 66; }
[[ -f "$cargo_root/Cargo.lock" ]] || { echo "error: no Cargo.lock in $cargo_root" >&2; exit 66; }

version="$(
    awk '
        $0 == "name = \"xattr\"" { in_xattr = 1; next }
        in_xattr && $1 == "version" { gsub(/"/, "", $3); print $3; exit }
    ' "$cargo_root/Cargo.lock"
)"
[[ -n "$version" ]] || { echo "error: Cargo.lock pins no xattr version" >&2; exit 65; }

export CARGO_HOME="$cargo_home"
mkdir -p "$cargo_home" "$work_dir"

# Populate the registry cache if this is a cold build.
tarball=""
for attempt in 1 2; do
    tarball="$(find "$cargo_home/registry/cache" -name "xattr-$version.crate" -print -quit 2>/dev/null || true)"
    [[ -n "$tarball" ]] && break
    ((attempt == 1)) || break
    echo "fetching dependencies to populate the registry cache" >&2
    (cd "$cargo_root" && cargo fetch) >&2
done
[[ -n "$tarball" ]] || {
    echo "error: xattr-$version.crate is not in $cargo_home/registry/cache" >&2
    exit 66
}

source_dir="$work_dir/xattr-$version"
stamp_file="$source_dir/.owngoal-xattr-stamp"
stamp="$(shasum -a 256 "$0" "$repository_root/scripts/apply-patch.py" "$patch_file" "$tarball" | shasum -a 256 | cut -d ' ' -f 1)"

if [[ -f "$stamp_file" && "$(cat "$stamp_file")" == "$stamp" ]]; then
    printf '%s\n' "$source_dir"
    exit 0
fi

rm -rf -- "$source_dir"
tar -xzf "$tarball" -C "$work_dir"
[[ -d "$source_dir" ]] || { echo "error: $tarball did not unpack to $source_dir" >&2; exit 65; }

if grep -qF '"ios"' "$source_dir/src/sys/mod.rs" && grep -qF 'target_os = "ios"' "$source_dir/Cargo.toml"; then
    printf '%s\n' "$stamp" >"$stamp_file"
    echo "xattr $version already supports iOS natively" >&2
    printf '%s\n' "$source_dir"
    exit 0
fi

git -C "$source_dir" init --quiet
if ! python3 "$repository_root/scripts/apply-patch.py" "$source_dir" "$patch_file"; then
    # Cargo.toml's trailing context is the rustix version pin, which bumps on
    # almost every xattr release. Retry by patching that single cfg header
    # generically and applying the remaining source hunks through apply-patch.py.
    if ! python3 - "$source_dir" "$patch_file" "$repository_root/scripts/apply-patch.py" <<'PY'
from pathlib import Path
import re, subprocess, sys, tempfile

source = Path(sys.argv[1])
patch_path = Path(sys.argv[2])
apply_patch = sys.argv[3]

cargo_toml = source / "Cargo.toml"
text = cargo_toml.read_text()
pattern = re.compile(
    r"""^(\[target\.'cfg\(any\([^\n']*target_os = "macos")([^\n']*'\.dependencies\.rustix\])$""",
    re.MULTILINE,
)
matches = list(pattern.finditer(text))
if len(matches) != 1:
    sys.exit(f"error: expected 1 macos rustix target cfg in xattr Cargo.toml, found {len(matches)}")
if 'target_os = "ios"' not in matches[0].group(0):
    cargo_toml.write_text(pattern.sub(r'\1, target_os = "ios"\2', text, count=1))

sections = re.split(r"(?=^diff --git )", patch_path.read_text(), flags=re.MULTILINE)
non_cargo = "".join(s for s in sections if s and not s.startswith("diff --git a/Cargo.toml "))
if not non_cargo:
    sys.exit("error: xattr patch contains no source hunks")

with tempfile.NamedTemporaryFile("w", suffix=".patch", delete=False) as tmp:
    tmp.write(non_cargo)
    tmp_path = Path(tmp.name)
try:
    subprocess.run([sys.executable, apply_patch, str(source), str(tmp_path)], check=True)
finally:
    tmp_path.unlink(missing_ok=True)
PY
    then
        echo "error: $(basename "$patch_file") does not apply to xattr $version" >&2
        echo "       the lockfile moved to a version the patch was not written for" >&2
        exit 65
    fi
    echo "patched xattr $version Cargo.toml rustix target cfg after version drift" >&2
fi

grep -qF 'target_os = "ios"' "$source_dir/Cargo.toml" || {
    echo "error: patched xattr Cargo.toml still does not enable rustix on ios" >&2
    exit 65
}
grep -qF '"ios"' "$source_dir/src/sys/mod.rs" || {
    echo "error: patched xattr still does not list ios as supported" >&2
    exit 65
}

printf '%s\n' "$stamp" >"$stamp_file"
echo "patched xattr $version for iOS" >&2
printf '%s\n' "$source_dir"

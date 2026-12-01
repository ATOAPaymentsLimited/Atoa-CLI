#!/bin/sh
# Builds the installer test fixtures (BUD-219) from a real release's files.
#
#   make-fixtures.sh <tag> <release-dir> <out-dir> [installers-dir]
#
# <release-dir> holds what `gh release download <tag>` fetched: any subset of the archives,
# plus SHA256SUMS, SHA256SUMS.asc, atoa-release-signing-key.asc, install.sh and install.ps1.
# With [installers-dir], its install.sh / install.ps1 are used instead, stamped with <tag>
# as the release job does, so a pull request tests the installers it changes.
#
# <out-dir>, served over http://127.0.0.1, then holds:
#   good/          laid out like cli.atoa.me: latest/VERSION, latest/*, <tag>/*, plus v0.0.0/*,
#                  the same files as a second version for the version-selection cases
#   second-version that second version (v0.0.0)
#   n1/<tag>/      N1  one byte flipped in each archive
#   n2/<tag>/      N2  as n1, SHA256SUMS recomputed, original SHA256SUMS.asc
#   n3/<tag>/      N3  as n2, re-signed with attacker.asc, a throwaway key made here (needs gpg)
#   n4/<tag>/      N4  no SHA256SUMS.asc
#   n8/<tag>/      N8  macOS: one byte flipped inside the signed binary, checksum recomputed
#   n11/<tag>/     N11 archives missing from SHA256SUMS
#   n12/<tag>/     N12 .tar.gz archives with no atoa inside, checksum recomputed
#   n19-missing/   N19 no latest/VERSION
#   n19-bad/       N19 latest/VERSION that isn't a version
# Changes inside the .zip (N5-N7, N12 on Windows) are made by run-cases.ps1.
set -eu

[ $# -ge 3 ] || { echo "usage: $0 <tag> <release-dir> <out-dir> [installers-dir]" >&2; exit 2; }
tag=$1 rel=$2 out=$3 installers=${4:-$2}
prev=v0.0.0
export COPYFILE_DISABLE=1 # no macOS ._ files in rebuilt archives

archives=$(cd "$rel" && ls atoa-*.tar.gz atoa-*.zip 2>/dev/null) || true
[ -n "$archives" ] || { echo "make-fixtures: no atoa-* archives in $rel" >&2; exit 1; }

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum <"$1"; else shasum -a 256 <"$1"; fi | cut -d' ' -f1
}

# Puts <file>'s new hash into the SHA256SUMS next to it.
resum() {
  h=$(sha256 "$1")
  f=$(basename "$1")
  awk -v f="$f" -v h="$h" '$2 == f { print h "  " f; next } { print }' "$(dirname "$1")/SHA256SUMS" >"$1.sums"
  mv "$1.sums" "$(dirname "$1")/SHA256SUMS"
}

# Flips the lowest bit of the byte in the middle of <file>.
flip() {
  off=$(($(wc -c <"$1") / 2))
  b=$(od -An -tu1 -j "$off" -N1 "$1" | tr -d ' ')
  printf '%b' "\0$(printf '%03o' $((b ^ 1)))" | dd of="$1" bs=1 seek="$off" conv=notrunc 2>/dev/null
}

# Copies the release's archives and signed checksums into <dir>.
release_copy() {
  mkdir -p "$1"
  for f in $archives SHA256SUMS SHA256SUMS.asc atoa-release-signing-key.asc; do cp "$rel/$f" "$1/"; done
}

# Copies the installers into <dir>, stamped with <tag> (whatever tag they carried before).
stamp() {
  sed "s/^RELEASE_TAG=\".*\"\$/RELEASE_TAG=\"$2\"/" "$installers/install.sh" >"$1/install.sh"
  sed "s/^  \$ReleaseTag = '.*'\$/  \$ReleaseTag = '$2'/" "$installers/install.ps1" >"$1/install.ps1"
  grep -qx "RELEASE_TAG=\"$2\"" "$1/install.sh" || { echo "make-fixtures: could not stamp $2 into install.sh" >&2; exit 1; }
  grep -qx "  \$ReleaseTag = '$2'" "$1/install.ps1" || { echo "make-fixtures: could not stamp $2 into install.ps1" >&2; exit 1; }
}

rm -rf "$out"
for v in "$tag" "$prev"; do
  release_copy "$out/good/$v"
  stamp "$out/good/$v" "$v"
done
mkdir -p "$out/good/latest"
cp "$out/good/$tag"/* "$out/good/latest/"
echo "$tag" >"$out/good/latest/VERSION"
echo "$prev" >"$out/second-version" # run-cases reads the second version from here

for n in n1 n2 n3; do
  release_copy "$out/$n/$tag"
  for a in $archives; do
    flip "$out/$n/$tag/$a"
    [ "$n" = n1 ] || resum "$out/$n/$tag/$a"
  done
done
if command -v gpg >/dev/null 2>&1; then
  GNUPGHOME=$(mktemp -d)
  export GNUPGHOME
  gpg --batch --quiet --pinentry-mode loopback --passphrase '' \
    --quick-gen-key 'Test attacker <attacker@example.invalid>' ed25519 sign never
  gpg --batch --yes --armor --output "$out/n3/$tag/SHA256SUMS.asc" --detach-sign "$out/n3/$tag/SHA256SUMS"
  gpg --batch --armor --export attacker@example.invalid >"$out/attacker.asc"
  gpgconf --kill gpg-agent 2>/dev/null || true
  rm -rf "$GNUPGHOME"
else
  rm -rf "$out/n3"
  echo "make-fixtures: no gpg, so no n3 (N3 skips)" >&2
fi

release_copy "$out/n4/$tag"
rm "$out/n4/$tag/SHA256SUMS.asc"

release_copy "$out/n8/$tag"
for a in $archives; do
  case "$a" in atoa-darwin-*) ;; *) continue ;; esac
  x="$out/n8/x"
  mkdir -p "$x"
  tar -xzf "$out/n8/$tag/$a" -C "$x"
  flip "$x/atoa"
  tar -czf "$out/n8/$tag/$a" -C "$x" atoa
  rm -rf "$x"
  resum "$out/n8/$tag/$a"
done

release_copy "$out/n11/$tag"
grep -Ev ' atoa-.*\.(tar\.gz|zip)$' "$rel/SHA256SUMS" >"$out/n11/$tag/SHA256SUMS" || true

release_copy "$out/n12/$tag"
for a in $archives; do
  case "$a" in *.tar.gz) ;; *) continue ;; esac
  x="$out/n12/x"
  mkdir -p "$x"
  echo "no binary here" >"$x/README"
  tar -czf "$out/n12/$tag/$a" -C "$x" README
  rm -rf "$x"
  resum "$out/n12/$tag/$a"
done

mkdir -p "$out/n19-missing" "$out/n19-bad/latest"
echo "<html>not found</html>" >"$out/n19-bad/latest/VERSION"
echo "make-fixtures: $out ready for $tag ($(echo "$archives" | tr '\n' ' '))"

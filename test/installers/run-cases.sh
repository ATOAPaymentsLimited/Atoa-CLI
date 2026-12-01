#!/bin/sh
# Runs the BUD-219 installer cases for install.sh on Linux and macOS. Each case runs the
# installer the way `curl ... | sh` does, with its own HOME, TMPDIR and install directory.
#
#   FIXTURES  URL of the make-fixtures.sh output (served on 127.0.0.1)
#   TAG       the release under test, e.g. v0.4.0
#   BASE      where P1-P6 install from (https://cli.atoa.me on release runs); default:
#             the fixture's good/ tree. Every other case uses the fixtures.
#   REQUIRE   cases that must not skip ("all", or a space-separated list); a skipped
#             required case counts as a failure
#
# Runs P1-P7 and P11-P15 (P11: the shadow warning; reusing a real npm install's credentials is
# a manual QA check), N1-N4, N8 (macOS), N9-N13, N16, N18 and N19. The Windows cases are in
# run-cases.ps1; N15 and N17 are checked by binaries.yml. Exits 1 if any case fails.
set -u
: "${FIXTURES:?}" "${TAG:?}"
GOOD="$FIXTURES/good"
BASE="${BASE:-$GOOD}"
REQUIRE="${REQUIRE:-}"
EXPECTED="${TAG#v}"
EXPECTED="${EXPECTED%%-*}" # the binary reports package.json's version, without -rc.N
REPO="${GITHUB_REPOSITORY:-ATOAPaymentsLimited/Atoa-CLI}"
WORK="$(mktemp -d)"
trap 'chmod -R u+w "$WORK"; rm -rf "$WORK"' EXIT
trap 'exit 1' INT TERM
FAILED=0
PREV_TAG="$(curl -fsSL "$FIXTURES/second-version")" || { echo "cannot read $FIXTURES/second-version" >&2; exit 1; }
# The release key fingerprint the installer pins, to check the test keyring holds it.
KEY_FPR="$(curl -fsSL "$GOOD/$TAG/install.sh" | grep '^ATOA_KEY_FPR=' | cut -d'"' -f2)"
[ -n "$KEY_FPR" ] || { echo "no ATOA_KEY_FPR in $GOOD/$TAG/install.sh" >&2; exit 1; }

# A fresh case: its own HOME / TMPDIR / gpg home, installing into $C/bin without
# touching PATH, from the release's own installer in the fixtures.
new_case() {
  C="$(mktemp -d "$WORK/case.XXXXXX")"
  mkdir -p "$C/home" "$C/tmp" "$C/bin"
  mkdir -m 700 "$C/gnupg"
  URL="$GOOD/$TAG/install.sh" E_DL="$GOOD" E_VERSION="" E_DIR="$C/bin" E_NOPATH=1 E_PATH="$PATH"
  E_HOME="$C/home" E_SHELL=/bin/zsh
  out="" rc=0 why="" note=""
}

# Runs the installer at $URL with the case's environment; installer arguments are "$@".
inst() {
  curl -fsSL "$URL" -o "$C/installer.sh" || { rc=99; out="could not fetch $URL"; return; }
  out="$(env HOME="$E_HOME" TMPDIR="$C/tmp" SHELL="$E_SHELL" GNUPGHOME="$C/gnupg" PATH="$E_PATH" \
    ATOA_DOWNLOAD_URL="$E_DL" ATOA_VERSION="$E_VERSION" ATOA_INSTALL_DIR="$E_DIR" ATOA_NO_MODIFY_PATH="$E_NOPATH" \
    sh -s -- "$@" <"$C/installer.sh" 2>&1)"
  rc=$?
}

has() { case "$out" in *"$1"*) return 0 ;; esac; why="output lacks '$1'"; return 1; }
ok() { [ "$rc" -eq 0 ] || { why="exit $rc"; return 1; }; }
downloaded() { has "($1)"; }
seed() { echo sentinel >"$C/bin/atoa"; }
has_gpg() { command -v gpg >/dev/null 2>&1; }

# Imports the key at <url> into the case's gpg home and checks <key id> is now there.
import_key() {
  if ! curl -fsSL "$1" | env GNUPGHOME="$C/gnupg" gpg --batch --quiet --import \
    || ! env GNUPGHOME="$C/gnupg" gpg --batch --list-keys "$2" >/dev/null; then
    why="could not import $1 as $2"
    return 1
  fi
}

# Every negative case: non-zero exit, the expected message, the existing install untouched
# and no temporary files left behind.
refused() {
  [ "$rc" -ne 0 ] || { why="exit 0"; return 1; }
  [ -z "${1:-}" ] || has "$1" || return 1
  untouched
}
untouched() {
  [ "$(cat "$C/bin/atoa")" = sentinel ] || { why="existing install changed"; return 1; }
  [ -z "$(ls -A "$C/tmp")" ] || { why="temporary files left in TMPDIR"; return 1; }
}

installed() {
  v="$("$1" --version 2>&1)" || { why="$1 --version failed"; return 1; }
  [ "$v" = "$EXPECTED" ] || { why="$1 --version printed '$v', expected $EXPECTED"; return 1; }
  "$1" --help >/dev/null 2>&1 || { why="$1 --help failed"; return 1; }
}

# The startup file install.sh edits for <shell>, as a path under $E_HOME.
rc_file() {
  case "$1" in
    zsh) echo "$E_HOME/.zshrc" ;;
    bash) if [ "$(uname -s)" = Darwin ]; then echo "$E_HOME/.bash_profile"; else echo "$E_HOME/.bashrc"; fi ;;
    fish) echo "$E_HOME/.config/fish/config.fish" ;;
    *) echo "$E_HOME/.profile" ;;
  esac
}

# Runs "$@" once per installed shell (zsh, bash, fish, sh) with E_SHELL / E_HOME set for it.
each_shell() {
  tried=""
  for s in zsh bash fish sh; do
    path="$(command -v "$s")" || { note="$note $s not installed;"; continue; }
    E_SHELL="$path" E_HOME="$C/home-$s"
    mkdir -p "$E_HOME"
    "$@" "$s" || { why="$s: $why"; return 1; }
    tried="$tried $s"
  done
  note="ran with:$tried;$note"
}

P1() { # default location: /usr/local/bin when writable, else ~/.local/bin
  E_DIR="" E_NOPATH=""
  if [ "$(id -u)" -eq 0 ] || [ -w /usr/local/bin ]; then dest=/usr/local/bin; else dest="$C/home/.local/bin"; fi
  if [ -e "$dest/atoa" ] || [ -L "$dest/atoa" ]; then cp -P -p "$dest/atoa" "$C/atoa.before"; fi
  inst
  r=0
  { ok && installed "$dest/atoa"; } || r=1
  rm -f "$dest/atoa"
  if [ -e "$C/atoa.before" ] || [ -L "$C/atoa.before" ]; then cp -P -p "$C/atoa.before" "$dest/atoa"; fi
  return $r
}
P2_with() {
  E_NOPATH=""
  inst && ok && inst && ok || return 1
  n="$(grep -c 'Added by the Atoa CLI installer' "$(rc_file "$1")")"
  [ "$n" = 1 ] || { why="$n PATH blocks in $(rc_file "$1")"; return 1; }
}
P2() { URL="$BASE/$TAG/install.sh" E_DL="$BASE"; each_shell P2_with; }
P3() { # pinned to the release, GPG-verified when gpg is installed
  URL="$BASE/$TAG/install.sh" E_DL="$BASE" E_VERSION="$TAG"
  if has_gpg; then import_key "$GOOD/$TAG/atoa-release-signing-key.asc" "$KEY_FPR" || return 1; fi
  inst
  ok && downloaded "$TAG" && installed "$C/bin/atoa" || return 1
  if has_gpg; then has "GPG signature OK"; else note="gpg not installed, signature not checked"; fi
}
P4_with() {
  E_DIR="$C/my tools $1/bin" E_NOPATH=""
  inst
  ok && installed "$E_DIR/atoa" || return 1
  case "$1" in fish) line="fish_add_path \"$E_DIR\"" ;; *) line="export PATH=\"$E_DIR:\$PATH\"" ;; esac
  grep -qxF "$line" "$(rc_file "$1")" || { why="no quoted PATH line in $(rc_file "$1")"; return 1; }
}
P4() { URL="$BASE/$TAG/install.sh" E_DL="$BASE"; each_shell P4_with; }
P5() {
  URL="$BASE/$TAG/install.sh" E_DL="$BASE"
  inst
  ok && has "Installed atoa -> $C/bin/atoa" || return 1
  [ -z "$(ls -A "$C/home")" ] || { why="files written to HOME: $(ls -A "$C/home")"; return 1; }
}
P6_with() { # a new shell finds atoa through the startup file the installer wrote
  E_DIR="$C/bin-$1" E_NOPATH=""
  inst
  ok || return 1
  startup="$(rc_file "$1")"
  case "$1" in
    fish) found="$(env -i HOME="$E_HOME" PATH=/usr/bin:/bin fish -c "source '$startup'; command -v atoa")" ;;
    *) found="$(env -i HOME="$E_HOME" PATH=/usr/bin:/bin "$1" -c ". \"\$1\"; command -v atoa" "$1" "$startup")" ;;
  esac
  [ "$found" = "$E_DIR/atoa" ] || { why="a new $1 resolves atoa to '$found'"; return 1; }
}
P6() { URL="$BASE/$TAG/install.sh" E_DL="$BASE"; each_shell P6_with; }
P7() {
  [ -n "${GH_TOKEN:-}" ] || { why="needs GH_TOKEN"; return 3; }
  command -v gh >/dev/null 2>&1 || { why="needs gh"; return 3; }
  inst
  ok || return 1
  gh attestation verify "$C/bin/atoa" -R "$REPO" >/dev/null 2>&1 || { why="gh attestation verify failed"; return 1; }
}
P11() {
  mkdir -p "$C/npm"
  printf '#!/bin/sh\necho 0.3.0\n' >"$C/npm/atoa"
  chmod +x "$C/npm/atoa"
  E_PATH="$C/npm:$PATH"
  inst
  ok && has "another atoa at $C/npm/atoa"
}
P12() { # downgrade, then back to latest
  latest="$(curl -fsSL "$GOOD/latest/VERSION" | tr -d '[:space:]')"
  E_VERSION="$PREV_TAG"
  inst
  ok && downloaded "$PREV_TAG" || return 1
  E_VERSION="" URL="$GOOD/latest/install.sh"
  inst
  ok && downloaded "$latest"
}
P13() {
  URL="$GOOD/$PREV_TAG/install.sh"
  inst
  ok && downloaded "$PREV_TAG"
}
P14() {
  URL="$GOOD/latest/install.sh"
  inst --version "${PREV_TAG#v}"
  ok && downloaded "$PREV_TAG" || return 1
  inst --version="$PREV_TAG"
  ok && downloaded "$PREV_TAG"
}
P15() {
  URL="$GOOD/latest/install.sh" E_VERSION="$TAG"
  inst --version "$PREV_TAG"
  ok && downloaded "$PREV_TAG" || return 1 # the flag wins over ATOA_VERSION
  URL="$GOOD/$PREV_TAG/install.sh"
  inst
  ok && downloaded "$TAG" # ATOA_VERSION wins over the stamped tag
}

tamper() { seed; E_DL="$FIXTURES/$1" E_VERSION="$TAG"; }
N1() { tamper n1; inst; refused "checksum verification failed"; }
N2() {
  has_gpg || { why="gpg not installed"; return 3; }
  tamper n2
  import_key "$GOOD/$TAG/atoa-release-signing-key.asc" "$KEY_FPR" || return 1
  inst
  refused "GPG signature is INVALID"
}
N3() {
  has_gpg || { why="gpg not installed"; return 3; }
  tamper n3
  import_key "$GOOD/$TAG/atoa-release-signing-key.asc" "$KEY_FPR" || return 1
  import_key "$FIXTURES/attacker.asc" attacker@example.invalid || return 1
  inst
  refused "GPG signature is INVALID"
}
N4() {
  has_gpg || { why="gpg not installed"; return 3; }
  tamper n4
  import_key "$GOOD/$TAG/atoa-release-signing-key.asc" "$KEY_FPR" || return 1
  inst
  refused "no SHA256SUMS.asc"
}
N8() { tamper n8; inst; refused "was changed after signing"; }
N9() { seed; E_DL="http://example.com"; inst; refused "must be an https:// URL"; }
N10() { # a download cut off anywhere runs nothing, ending just before the final `main "$@"`
  seed
  curl -fsSL "$URL" -o "$C/installer.sh" || { why="could not fetch $URL"; return 1; }
  size="$(wc -c <"$C/installer.sh")"
  cuts=2048
  # Byte offset just past the first line containing each pattern (BusyBox grep has no -b).
  for pattern in 'mktemp -d' 'install -m 0755 '; do
    end="$(LC_ALL=C awk -v p="$pattern" '{ n += length($0) + 1 } index($0, p) { print n; exit }' "$C/installer.sh")"
    [ -n "$end" ] || { why="installer has no line with '$pattern'"; return 1; }
    cuts="$cuts $end"
  done
  cuts="$cuts $((size - 10))" # strlen('main "$@"\n')
  for cut in $cuts; do
    head -c "$cut" "$C/installer.sh" >"$C/truncated.sh"
    env HOME="$C/home" TMPDIR="$C/tmp" ATOA_INSTALL_DIR="$C/bin" ATOA_DOWNLOAD_URL="$GOOD" ATOA_VERSION="$TAG" \
      sh <"$C/truncated.sh" >/dev/null 2>&1
    untouched || { why="cut at byte $cut: $why"; return 1; }
    [ -z "$(ls -A "$C/home")" ] || { why="cut at byte $cut: files written to HOME"; return 1; }
  done
  note="cuts at bytes $cuts of $size"
}
N11() { tamper n11; inst; refused "not listed in SHA256SUMS"; }
N12() { tamper n12; inst; refused "could not unpack atoa"; }
N13() { # install directory not writable: refused after verification, existing atoa untouched
  seed
  undo=""
  if [ "$(id -u)" -ne 0 ]; then
    chmod 444 "$C/bin/atoa"
    chmod 555 "$C/bin"
    undo="chmod 755 $C/bin"
  elif chattr +i "$C/bin/atoa" 2>/dev/null; then
    undo="chattr -i $C/bin/atoa"
  else # root without chattr: a path no one can create
    : >"$C/blocker"
    E_DIR="$C/blocker/bin"
    note="root without chattr +i: unwritable path instead"
  fi
  inst
  $undo
  [ "$rc" -ne 0 ] || { why="exit 0"; return 1; }
  has "Checksum OK." || return 1
  case "$out" in
    *"atoa install: could not install"* | *"atoa install: could not create"*) ;;
    *) why="no 'could not install' / 'could not create' message"; return 1 ;;
  esac
  untouched
}
N16() { # macOS older than 13.5, faked with uname / sw_vers stubs
  seed
  mkdir -p "$C/stub"
  cat >"$C/stub/uname" <<'STUB'
#!/bin/sh
case "$1" in -m) echo arm64 ;; *) echo Darwin ;; esac
STUB
  printf '#!/bin/sh\necho 13.4\n' >"$C/stub/sw_vers"
  chmod +x "$C/stub/uname" "$C/stub/sw_vers"
  E_PATH="$C/stub:$PATH"
  inst
  refused "needs macOS 13.5 or later"
}
N18() { # rejected before any download (nothing listens on port 9)
  seed
  E_DL="http://127.0.0.1:9"
  for v in 1.2 1.0.0/../x; do
    E_VERSION="$v"
    inst
    refused "invalid version" || return 1
  done
  E_VERSION=""
  inst --bogus
  refused "unknown option: --bogus" || return 1
  inst --version
  refused "--version needs a value"
}
N19() {
  seed
  E_VERSION=latest
  for n in n19-missing n19-bad; do
    E_DL="$FIXTURES/$n"
    inst
    refused "$FIXTURES/$n/latest/VERSION" || return 1
  done
}

required() { case " $REQUIRE " in *" all "* | *" $1 "*) return 0 ;; esac; return 1; }

t() { # <case> <title>
  new_case
  "$1"
  r=$?
  if [ "$r" -eq 3 ] && required "$1"; then why="required case skipped: $why"; r=1; fi
  case $r in
    0) echo "PASS $1 $2${note:+ ($note)}" ;;
    3) echo "SKIP $1 $2: $why" ;;
    *)
      echo "FAIL $1 $2: $why"
      printf '%s\n' "$out" | sed 's/^/    | /'
      FAILED=$((FAILED + 1))
      ;;
  esac
}

echo "install.sh cases: $TAG (P1-P6 from $BASE) on $(uname -s) $(uname -m)"
t P1 "fresh install, default location"
t P2 "re-run upgrades in place, one PATH line"
t P3 "ATOA_VERSION pinned to the release"
t P4 "install dir with a space"
t P5 "ATOA_NO_MODIFY_PATH=1"
t P6 "new shell finds atoa"
t P7 "attestation verifies on the installed binary"
t P11 "npm-installed atoa first on PATH: warning"
t P12 "downgrade, then back to latest"
t P13 "versioned installer, no arguments"
t P14 "latest installer with --version v and --version=v"
t P15 "flag > ATOA_VERSION > stamped tag"
t N1 "archive byte flipped"
t N2 "archive and SHA256SUMS altered, key imported"
t N3 "SHA256SUMS signed by another key"
t N4 "SHA256SUMS.asc missing, key imported"
if [ "$(uname -s)" = Darwin ]; then t N8 "signed binary modified"; fi
t N9 "plain HTTP mirror"
t N10 "truncated download"
t N11 "archive not in SHA256SUMS"
t N12 "archive without atoa"
t N13 "install dir not writable"
t N16 "macOS older than 13.5"
t N18 "bad version or option"
t N19 "latest/VERSION missing or malformed"

[ "$FAILED" -eq 0 ] || { echo "$FAILED case(s) failed"; exit 1; }

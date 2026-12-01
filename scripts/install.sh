#!/bin/sh
# Atoa CLI installer for Linux and macOS.
#
#   Latest:            curl -fsSL https://cli.atoa.me/latest/install.sh | sh
#   A given version:   curl -fsSL https://cli.atoa.me/v0.4.0/install.sh | sh
#               or:    curl -fsSL https://cli.atoa.me/latest/install.sh | sh -s -- --version 0.4.0
#
# Downloads the standalone `atoa` binary (.tar.gz) for your OS/CPU, verifies its
# checksum (and GPG signature, if our public key is imported), and installs it onto
# your PATH. No Node.js required. Re-run it to upgrade.
# Non-interactive: safe for CI and AI agents. Exits non-zero on any failure.
#
# Version, first match wins: --version <version>, then ATOA_VERSION, then the release
# this installer was downloaded from.
#
# Environment overrides:
#   ATOA_VERSION         version to install (e.g. 0.4.0 or v0.4.0).
#   ATOA_INSTALL_DIR     target directory. Default: /usr/local/bin (root or writable)
#                        or ~/.local/bin otherwise.
#   ATOA_NO_MODIFY_PATH  set to 1 to never edit shell startup files.
#   ATOA_DOWNLOAD_URL    download from a mirror with the same layout as cli.atoa.me
#                        (<url>/latest/VERSION, <url>/v<version>/<file>). GitHub works
#                        for a given version:
#                        https://github.com/ATOAPaymentsLimited/Atoa-CLI/releases/download
set -eu

# The release workflow replaces "latest" with the release's own tag in the copy it
# publishes, so an installer downloaded from a given release installs that release.
RELEASE_TAG="latest"
# Who signs what this installer accepts. The release job checks these against the
# key and certificates it actually signed with.
ATOA_KEY_FPR="CD41B3FD0E27808CAF7D7BDF5C3CBA695F1BE613" # GPG key that signs SHA256SUMS
ATOA_TEAM_ID="93322BSZUH"                             # Apple Developer ID team (macOS)
MACOS_MIN="13.5"                                      # oldest macOS the embedded Node 24 runs on

err() {
  echo "atoa install: $1" >&2
  exit 1
}

is_version() {
  printf '%s' "$1" | grep -Eq '^v?[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$'
}

# Everything runs from main, called on the last line, so a download cut off
# part-way through runs nothing instead of half an installer.
main() {
DOWNLOADS="${ATOA_DOWNLOAD_URL:-https://cli.atoa.me}"
DOWNLOADS="${DOWNLOADS%/}"
# Plain HTTP only for a local test server; everything else must be HTTPS.
case "$DOWNLOADS" in
  *@*) err "ATOA_DOWNLOAD_URL must not contain '@' (got '$DOWNLOADS')" ;;
  https://*) secure=1 ;;
  http://localhost | http://localhost:* | http://localhost/* | http://127.0.0.1 | http://127.0.0.1:* | http://127.0.0.1/*) secure=0 ;;
  *) err "ATOA_DOWNLOAD_URL must be an https:// URL (got '$DOWNLOADS')" ;;
esac

VERSION="${ATOA_VERSION:-$RELEASE_TAG}"
while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      [ $# -ge 2 ] || err "--version needs a value, e.g. --version 0.4.0"
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#--version=}"
      shift
      ;;
    *) err "unknown option: $1 (supported: --version <version>)" ;;
  esac
done
[ "$VERSION" = "latest" ] || is_version "$VERSION" \
  || err "invalid version '$VERSION' (expected e.g. 0.4.0, v0.4.0 or latest)"

# --- platform detection -----------------------------------------------------
os="$(uname -s)"
case "$os" in
  Linux)  os_name="linux" ;;
  Darwin) os_name="darwin" ;;
  *) err "unsupported OS: $os (Windows: use install.ps1). Try: npm install -g @atoapayments/atoa-cli" ;;
esac

case "$(uname -m)" in
  x86_64 | amd64) arch="x64" ;;
  aarch64 | arm64) arch="arm64" ;;
  *) err "unsupported architecture: $(uname -m). Try: npm install -g @atoapayments/atoa-cli" ;;
esac

# An x64 shell running under Rosetta on Apple silicon still gets the native binary.
if [ "$os_name" = "darwin" ] && [ "$arch" = "x64" ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = "1" ]; then
  arch="arm64"
fi

if [ "$os_name" = "darwin" ]; then
  macos="$(sw_vers -productVersion)"
  oldest="$(printf '%s\n%s\n' "$MACOS_MIN" "$macos" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)"
  [ "$oldest" = "$MACOS_MIN" ] || err "atoa needs macOS ${MACOS_MIN} or later (this Mac runs ${macos})."
fi

asset="atoa-${os_name}-${arch}.tar.gz"
sums="SHA256SUMS"

command -v tar >/dev/null 2>&1 || err "need tar to unpack the download."

# --- download tool ----------------------------------------------------------
# HTTPS with TLS 1.2+, and redirects may not drop to plain HTTP. BusyBox wget has
# no --https-only and follows any redirect; the checksum (and GPG, if the key is
# imported) still guards what it downloads.
if command -v curl >/dev/null 2>&1; then
  if [ "$secure" = 1 ]; then
    dl() { curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "$1" -o "$2"; }
  else
    dl() { curl -fsSL "$1" -o "$2"; }
  fi
elif command -v wget >/dev/null 2>&1; then
  if [ "$secure" = 1 ] && wget --help 2>&1 | grep -q -- --https-only; then
    dl() { wget -q --https-only --secure-protocol=TLSv1_2 -O "$2" "$1"; }
  else
    dl() { wget -qO "$2" "$1"; }
  fi
else
  err "need curl or wget to download."
fi

# "latest" resolves to an exact version first, and every file then comes from that
# version's folder, so an install never mixes files from two releases.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

if [ "$VERSION" = "latest" ]; then
  dl "${DOWNLOADS}/latest/VERSION" "${tmp}/VERSION" || err "could not read the latest version from ${DOWNLOADS}/latest/VERSION"
  VERSION="$(tr -d '[:space:]' <"${tmp}/VERSION")"
  is_version "$VERSION" || err "unexpected latest version '$VERSION' from ${DOWNLOADS}/latest/VERSION"
fi
VERSION="v${VERSION#v}"
base="${DOWNLOADS}/${VERSION}"

echo "Downloading ${asset} (${VERSION})..."
dl "${base}/${asset}" "${tmp}/${asset}" || err "download failed for ${base}/${asset}"
dl "${base}/${sums}" "${tmp}/${sums}" || err "could not fetch ${base}/${sums}"
dl "${base}/${sums}.asc" "${tmp}/${sums}.asc" 2>/dev/null || rm -f "${tmp}/${sums}.asc" # optional; checked below

# --- verify checksum --------------------------------------------------------
(
  cd "$tmp"
  grep " ${asset}\$" "${sums}" >expected.sums \
    || { echo "atoa install: ${asset} not listed in ${sums}" >&2; exit 1; }
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c expected.sums >/dev/null
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -c expected.sums >/dev/null
  else
    echo "atoa install: need sha256sum or shasum to verify the download" >&2
    exit 1
  fi
) || err "checksum verification failed."
echo "Checksum OK."

# --- verify GPG signature ---------------------------------------------------
# If you have imported Atoa's release key (atoa-release-signing-key.asc, attached
# to every release), SHA256SUMS must carry a valid signature from exactly that
# key, or the install aborts. Without the key we can't authenticate, so warn
# (the checksum is still verified).
if command -v gpg >/dev/null 2>&1 && gpg --list-keys "$ATOA_KEY_FPR" >/dev/null 2>&1; then
  [ -f "${tmp}/${sums}.asc" ] || err "no ${sums}.asc found, so the download can't be authenticated. Aborting."
  gpg --status-fd 1 --verify "${tmp}/${sums}.asc" "${tmp}/${sums}" 2>/dev/null \
    | grep -q "^\[GNUPG:\] VALIDSIG .*${ATOA_KEY_FPR}" \
    || err "GPG signature is INVALID or not from Atoa — the download may have been tampered with. Aborting."
  echo "GPG signature OK."
else
  echo "atoa install: GPG signature not checked (import atoa-release-signing-key.asc to authenticate; checksum verified)." >&2
fi

# --- unpack (only after the archive has been verified) ----------------------
tar -xzf "${tmp}/${asset}" -C "$tmp" atoa 2>/dev/null || err "could not unpack atoa from ${asset}."

# --- verify the macOS code signature ---------------------------------------
# Unchanged since signing, and signed by a Developer ID certificate that Apple issued
# to Atoa's team: the requirement is anchored in Apple's root, so a self-made
# certificate claiming the same Team ID doesn't pass.
if [ "$os_name" = "darwin" ]; then
  requirement="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"${ATOA_TEAM_ID}\""
  if ! codesign --verify --strict -R="$requirement" "${tmp}/atoa" 2>/dev/null; then
    team="$(codesign -dv --verbose=4 "${tmp}/atoa" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
    err "atoa is not signed by Atoa's Developer ID (Team ID ${ATOA_TEAM_ID}; found '${team:-none}') or was changed after signing. Aborting."
  fi
  echo "Code signature OK (Atoa Developer ID, Team ID ${ATOA_TEAM_ID})."
fi

# --- install ----------------------------------------------------------------
if [ -n "${ATOA_INSTALL_DIR:-}" ]; then
  dest="$ATOA_INSTALL_DIR"
elif [ "$(id -u)" -eq 0 ] || [ -w /usr/local/bin ]; then
  dest="/usr/local/bin"
else
  dest="$HOME/.local/bin"
fi

mkdir -p "$dest" 2>"${tmp}/install.err" \
  || err "could not create ${dest}: $(cat "${tmp}/install.err"). Set ATOA_INSTALL_DIR to a folder you can write to."
dest="$(cd "$dest" && pwd)" # absolute, so the PATH entry works from any directory
install -m 0755 "${tmp}/atoa" "${dest}/atoa" 2>"${tmp}/install.err" \
  || err "could not install ${dest}/atoa: $(cat "${tmp}/install.err"). Set ATOA_INSTALL_DIR to a folder you can write to."
echo "Installed atoa -> ${dest}/atoa"

# curl-downloaded binaries usually aren't quarantined, but strip the attribute
# if it's present so macOS Gatekeeper doesn't block the first run.
if [ "$os_name" = "darwin" ]; then
  xattr -d com.apple.quarantine "${dest}/atoa" 2>/dev/null || true
fi

# --- PATH -------------------------------------------------------------------
case ":${PATH}:" in
  *":${dest}:"*) ;;
  *)
    if [ -n "${ATOA_NO_MODIFY_PATH:-}" ]; then
      echo "atoa install: ${dest} is not on your PATH. Add it with: export PATH=\"${dest}:\$PATH\"" >&2
    else
      case "$(basename "${SHELL:-sh}")" in
        zsh) rc="$HOME/.zshrc"; line="export PATH=\"${dest}:\$PATH\"" ;;
        # macOS Terminal opens login shells, which read ~/.bash_profile, not ~/.bashrc.
        bash) if [ "$os_name" = "darwin" ]; then rc="$HOME/.bash_profile"; else rc="$HOME/.bashrc"; fi
          line="export PATH=\"${dest}:\$PATH\"" ;;
        fish) rc="$HOME/.config/fish/config.fish"; line="fish_add_path \"${dest}\"" ;;
        *) rc="$HOME/.profile"; line="export PATH=\"${dest}:\$PATH\"" ;;
      esac
      mkdir -p "$(dirname "$rc")"
      if ! grep -qsF "$line" "$rc"; then
        printf '\n# Added by the Atoa CLI installer\n%s\n' "$line" >>"$rc"
      fi
      echo "Added ${dest} to your PATH in ${rc}. Open a new terminal, or run: ${line}"
    fi
    ;;
esac

found="$(command -v atoa 2>/dev/null || true)"
if [ -n "$found" ] && [ "$found" != "${dest}/atoa" ]; then
  echo "atoa install: another atoa at ${found} comes first on your PATH (e.g. an npm install). Remove it (npm uninstall -g @atoapayments/atoa-cli) or put ${dest} first." >&2
fi

"${dest}/atoa" --version || err "installed ${dest}/atoa but 'atoa --version' failed."
echo "Run 'atoa login' to get started."
}

main "$@"

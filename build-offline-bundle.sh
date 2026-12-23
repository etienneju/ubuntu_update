#!/usr/bin/env bash
# build-offline-bundle.sh
# Build an offline update bundle for Ubuntu 24.04.
# Run it on a CLEAN, NOT-yet-updated Ubuntu 24.04 machine that has internet access.
# Output: a tar.gz (with install.sh inside) to carry to the offline machine.
#
# Usage:
#   sudo ./build-offline-bundle.sh -m base               # system updates only (default)
#   sudo ./build-offline-bundle.sh -m xconnect           # system updates + nginx
#   sudo ./build-offline-bundle.sh -m xconnect-plus      # system updates + nginx + s3cmd (+ logstash if available)
#   sudo ./build-offline-bundle.sh -m xensor             # system updates + built-in Xensor package list
#   sudo ./build-offline-bundle.sh -x DIR_OR_DEB         # system updates + Xensor dependencies resolved
#                                                        #   automatically (implies -m xensor)
#   sudo ./build-offline-bundle.sh -m xensor -p "vim"    # mode packages + extra packages
#   sudo ./build-offline-bundle.sh -f pkgs.txt           # extra packages from a file (one per line)
#   sudo ./build-offline-bundle.sh -s "firefox"          # also bundle snaps
#   sudo ./build-offline-bundle.sh -o /srv/out           # output directory
#   ./build-offline-bundle.sh -m xensor -n               # only list the packages, no download, no root
#
# Options:
#   -m MODE   base | xconnect | xconnect-plus | xensor   (default: base)
#   -x PATH   Xensor install folder (containing Xensor_*.deb) or the .deb itself.
#             The Xensor install is simulated with "apt-get -s" and the packages it
#             would newly install are bundled. Replaces the built-in Xensor list.
#   -p PKGS   extra packages, space separated
#   -f FILE   extra packages from a file (blank lines and lines starting with # are ignored)
#   -s SNAPS  snaps to bundle, space separated
#   -o DIR    output directory (default: current directory)
#   -n        list the packages that would be bundled and exit (no download, no root needed)
#   -h        show this help
#
# Modes:
#   base      Ubuntu system updates only
#   xconnect  base + nginx
#   xconnect-plus  xconnect + s3cmd + logstash, with their dependencies.
#             logstash is not in the Ubuntu archive: it is bundled only if apt can find it
#             (e.g. the Elastic APT repo is configured on the build machine), otherwise skipped.
#   xensor    base + Xensor dependency packages
#
# Note: always run on a clean (not updated) VM snapshot. Restore the snapshot before every build.

set -euo pipefail

# Force English output so that apt messages can be parsed reliably on any locale.
export LC_ALL=C

OUT_DIR="$PWD"
USER_PKGS=""
PKG_FILE=""
SNAPS=""
MODE="base"
XENSOR_SRC=""
LIST_ONLY=0
SIM_FILE=""
XENSOR_DEB=""
XENSOR_DYN_PKGS=""
EXTRA_PKGS=""
SKIPPED_PKGS=""

# ---------- Packages per mode ----------
# XConnect: nginx only
XCONNECT_PKGS="nginx"
# XConnect-plus: XConnect + s3cmd. Dependencies are pulled in by apt automatically.
XCONNECT_PLUS_PKGS="$XCONNECT_PKGS s3cmd"
# Optional: bundled only if apt has an install candidate (logstash is not in the Ubuntu archive).
XCONNECT_PLUS_OPT_PKGS="logstash"
# Xensor: built-in fallback list (used when -x is not given).
# Regenerate it with -x when the Xensor version changes.
XENSOR_PKGS="libevent-2.1-7t64 libgmp3-dev libgmp-dev libgmpxx4ldbl
libgnutls28-dev libgnutls-dane0t64 libgnutls-openssl27t64 libidn2-dev
libp11-kit-dev libtasn1-6-dev libtasn1-doc libunbound8 nettle-dev
net-tools nginx nginx-common ntpdate ntpsec-ntpdate ntpsec-ntpdig python3-ntp"

log() { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[-]\033[0m %s\n' "$*" >&2; }
err() { printf '\033[1;31m[!]\033[0m %s\n' "$*" >&2; }

usage() {
  awk 'NR>1 && /^#/{sub(/^# ?/,""); print; next} NR>1{exit}' "$0"
  exit "${1:-0}"
}

trap 'rm -f "${SIM_FILE:-}"' EXIT

while getopts "m:x:o:p:f:s:nh" opt; do
  case "$opt" in
    m) MODE="$OPTARG" ;;
    x) XENSOR_SRC="$OPTARG" ;;
    o) OUT_DIR="$OPTARG" ;;
    p) USER_PKGS="$OPTARG" ;;
    f) PKG_FILE="$OPTARG" ;;
    s) SNAPS="$OPTARG" ;;
    n) LIST_ONLY=1 ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done

# ---------- Resolve mode ----------
if [[ -n "$XENSOR_SRC" ]]; then
  case "$MODE" in
    base|xensor) MODE="xensor" ;;
    *) err "-x can only be used with -m xensor (got -m $MODE)"; exit 1 ;;
  esac
fi

case "$MODE" in
  base)     MODE_PKGS="" ;;
  xconnect) MODE_PKGS="$XCONNECT_PKGS" ;;
  xconnect-plus) MODE_PKGS="$XCONNECT_PLUS_PKGS" ;;
  xensor)   MODE_PKGS="$XENSOR_PKGS" ;;
  *) err "Unknown mode: $MODE (valid: base / xconnect / xconnect-plus / xensor)"; exit 1 ;;
esac
OPT_PKGS=""
[[ "$MODE" == "xconnect-plus" ]] && OPT_PKGS="$XCONNECT_PLUS_OPT_PKGS"
# With -x the dependencies are resolved dynamically and replace the built-in list.
[[ -n "$XENSOR_SRC" ]] && MODE_PKGS=""

FILE_PKGS=""
if [[ -n "$PKG_FILE" ]]; then
  [[ -f "$PKG_FILE" ]] || { err "Package list file not found: $PKG_FILE"; exit 1; }
  FILE_PKGS="$(grep -Ev '^[[:space:]]*(#|$)' "$PKG_FILE" | tr -d '\r' | tr '\n' ' ')"
fi

# Merge and de-duplicate: mode packages + Xensor (resolved) + file packages + -p packages
build_pkg_list() {
  # shellcheck disable=SC2086
  EXTRA_PKGS="$(printf '%s\n' $MODE_PKGS $XENSOR_DYN_PKGS $FILE_PKGS $USER_PKGS \
    | sort -u | tr '\n' ' ' | sed 's/ *$//')"
}

# Keep the optional packages that apt can install; skip (with a warning) the ones it cannot find.
resolve_optional_pkgs() {
  local p cand
  for p in $OPT_PKGS; do
    cand="$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/{print $2; exit}' || true)"
    if [[ -n "$cand" && "$cand" != "(none)" ]]; then
      MODE_PKGS="$MODE_PKGS $p"
    else
      SKIPPED_PKGS="$SKIPPED_PKGS $p"
      warn "Skipping $p: not found in the apt sources of this machine (not in the Ubuntu archive)"
    fi
  done
  SKIPPED_PKGS="${SKIPPED_PKGS# }"
  return 0
}

# Simulate the Xensor install with apt (nothing is installed) and collect the NEW packages.
resolve_xensor_pkgs() {
  local src="$1" p want_headers=0 want_tools=0

  if [[ -d "$src" ]]; then
    XENSOR_DEB="$(ls "$src"/Xensor_*.deb 2>/dev/null | head -n 1 || true)"
  else
    XENSOR_DEB="$src"
  fi
  [[ -n "$XENSOR_DEB" && -f "$XENSOR_DEB" ]] || { err "Xensor .deb not found: $src"; exit 1; }
  XENSOR_DEB="$(cd "$(dirname "$XENSOR_DEB")" && pwd)/$(basename "$XENSOR_DEB")"

  if dpkg-query -W -f='${Status}' xensor 2>/dev/null | grep -q 'install ok installed'; then
    err "xensor is already installed on this machine. Restore the clean snapshot first."
    exit 1
  fi

  log "Simulating install of $(basename "$XENSOR_DEB") (apt-get -s, nothing is installed)"
  SIM_FILE="$(mktemp /tmp/xensor-sim.XXXXXX)"
  # APT_EXTRA_OPTS is for testing only.
  # shellcheck disable=SC2086
  apt-get ${APT_EXTRA_OPTS:-} -s install "$XENSOR_DEB" > "$SIM_FILE" 2>&1 || {
    err "Simulation failed. Last lines of the apt output:"
    tail -n 20 "$SIM_FILE" >&2
    exit 1
  }

  XENSOR_DYN_PKGS=""
  while read -r p; do
    case "$p" in
      xensor) ;;                                        # Xensor itself
      linux-headers-[0-9]*) want_headers=1 ;;           # tied to one kernel version -> use the metapackage
      linux-tools-[0-9]*)   want_tools=1 ;;
      linux-image-[0-9]*|linux-modules-[0-9]*|linux-modules-extra-[0-9]*) ;;  # kernel itself comes with dist-upgrade
      *) XENSOR_DYN_PKGS="$XENSOR_DYN_PKGS $p" ;;
    esac
  done < <(awk '/^The following NEW packages will be installed:/{f=1;next} f&&/^  /{print;next} f{f=0}' "$SIM_FILE" \
             | tr -s ' ' '\n' | grep -v '^$' | sort -u)
  [[ $want_headers -eq 1 ]] && XENSOR_DYN_PKGS="$XENSOR_DYN_PKGS linux-headers-generic"
  [[ $want_tools   -eq 1 ]] && XENSOR_DYN_PKGS="$XENSOR_DYN_PKGS linux-tools-generic"
  # shellcheck disable=SC2086
  XENSOR_DYN_PKGS="$(printf '%s\n' $XENSOR_DYN_PKGS | sort -u | tr '\n' ' ' | sed 's/ *$//')"
  return 0
}

# ---------- List-only mode (-n): no root, no download ----------
if [[ "$LIST_ONLY" -eq 1 ]]; then
  if [[ -n "$XENSOR_SRC" ]]; then
    echo "Note: using the existing apt package lists (run 'sudo apt-get update' first for fresh results)."
    resolve_xensor_pkgs "$XENSOR_SRC"
  fi
  resolve_optional_pkgs
  build_pkg_list
  echo "Mode: $MODE"
  [[ -n "$SKIPPED_PKGS" ]] && echo "Skipped (not available): $SKIPPED_PKGS"
  # shellcheck disable=SC2086
  echo "Extra packages ($(printf '%s\n' $EXTRA_PKGS | grep -c . || true)):"
  # shellcheck disable=SC2086
  [[ -n "$EXTRA_PKGS" ]] && printf '  %s\n' $EXTRA_PKGS
  exit 0
fi

# ---------- Pre-checks ----------
[[ $EUID -eq 0 ]] || { err "Please run as root (sudo)"; exit 1; }

. /etc/os-release
if [[ "${VERSION_ID:-}" != "24.04" ]]; then
  err "This script is for Ubuntu 24.04, current system is ${PRETTY_NAME:-unknown}"
  exit 1
fi

ARCH="$(dpkg --print-architecture)"
STAMP="$(date +%Y%m%d-%H%M%S)"
MODE_TAG=""; [[ "$MODE" != "base" ]] && MODE_TAG="-${MODE}"
NAME="ubuntu2404-offline-${ARCH}${MODE_TAG}-${STAMP}"
WORK="$(mktemp -d /tmp/offline-build.XXXXXX)"
BUNDLE="$WORK/$NAME"
REPO="$BUNDLE/repo"
trap 'rm -rf "$WORK" "${SIM_FILE:-}"' EXIT

mkdir -p "$REPO/partial" "$OUT_DIR"

# ---------- 1. Refresh package index ----------
log "apt-get update"
apt-get update -qq

if [[ -n "$XENSOR_SRC" ]]; then
  resolve_xensor_pkgs "$XENSOR_SRC"
  cp "$SIM_FILE" "$BUNDLE/xensor-sim.txt"
fi
resolve_optional_pkgs
build_pkg_list

# ---------- 2. Download updates (separate cache dir, the system cache is not touched) ----------
APT_OPTS=(-o "Dir::Cache::archives=$REPO" -o Debug::NoLocking=0 -o APT::Sandbox::User=root)

log "Downloading dist-upgrade packages"
DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" \
  dist-upgrade --download-only -y

if [[ -n "$EXTRA_PKGS" ]]; then
  log "Downloading extra packages (mode $MODE): $EXTRA_PKGS"
  # shellcheck disable=SC2086
  DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" \
    install --download-only -y $EXTRA_PKGS
fi

rm -rf "$REPO/partial" "$REPO/lock"

DEB_COUNT=$(find "$REPO" -maxdepth 1 -name '*.deb' | wc -l)
if [[ "$DEB_COUNT" -eq 0 ]]; then
  err "No .deb downloaded. The system may already be up to date."
  exit 1
fi
log "Total .deb files: $DEB_COUNT"

# ---------- 3. Build the local repo index ----------
log "Creating Packages.gz"
apt-get install -y -qq dpkg-dev >/dev/null
( cd "$REPO" && dpkg-scanpackages --multiversion . /dev/null 2>/dev/null | gzip -9c > Packages.gz )

# ---------- 4. (Optional) Download snaps ----------
if [[ -n "$SNAPS" ]]; then
  command -v snap >/dev/null || { err "snap command not found on this machine"; exit 1; }
  mkdir -p "$BUNDLE/snaps"
  for s in $SNAPS; do
    log "Downloading snap: $s"
    ( cd "$BUNDLE/snaps" && snap download "$s" )
  done
fi

# ---------- 5. Generate install.sh for the offline machine ----------
cat > "$BUNDLE/install.sh" <<'INSTALL_EOF'
#!/usr/bin/env bash
# Offline machine installer.
# Usage:
#   sudo ./install.sh                    # install (extra-package behaviour depends on the bundle mode)
#   sudo ./install.sh --dry-run          # simulate only, nothing is changed
#   sudo ./install.sh --install-extras   # extra packages are installed even if not installed yet
#   sudo ./install.sh --upgrade-only     # extra packages are only upgraded if already installed
# Default: "xensor" / "xconnect-plus" bundles install extra packages; "base" / "xconnect" bundles only upgrade
# the ones that are already installed.
set -euo pipefail

# Force English output.
export LC_ALL=C

# Do not let needrestart restart services (including ssh) during the install; list only.
export NEEDRESTART_MODE=l
export NEEDRESTART_SUSPEND=1

DRY=""
NEWINSTALL=""
for a in "$@"; do
  case "$a" in
    --dry-run) DRY="-s" ;;
    --install-extras) NEWINSTALL=1 ;;
    --upgrade-only) NEWINSTALL=0 ;;
    *) echo "Unknown option: $a"; echo "Usage: sudo ./install.sh [--dry-run] [--install-extras | --upgrade-only]"; exit 1 ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "Please run as root (sudo)"; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
DEST=/opt/localrepo

MODE="$(cat "$HERE/MODE" 2>/dev/null || echo base)"
if [[ -z "$NEWINSTALL" ]]; then
  case "$MODE" in
    xensor|xconnect-plus) NEWINSTALL=1 ;;
    *) NEWINSTALL=0 ;;
  esac
fi
echo "[+] Bundle mode: $MODE (extra packages: $([[ "$NEWINSTALL" -eq 1 ]] && echo 'install + upgrade' || echo 'upgrade installed ones only'))"

echo "[+] Verifying file integrity"
( cd "$HERE" && sha256sum -c SHA256SUMS --quiet )

echo "[+] Copying repo to $DEST"
mkdir -p "$DEST"
cp -a "$HERE/repo/." "$DEST/"

# Use a separate apt source list and index dir; the system apt sources are not modified.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/lists/partial"
echo "deb [trusted=yes] file:$DEST ./" > "$TMP/offline.list"

APT=(apt-get
  -o "Dir::Etc::SourceList=$TMP/offline.list"
  -o "Dir::Etc::SourceParts=/dev/null"
  -o "Dir::State::Lists=$TMP/lists"
  -o Acquire::Languages=none
  -o Dpkg::Options::=--force-confold)

echo "[+] apt-get update (local repo only)"
"${APT[@]}" update

echo "[+] dist-upgrade ${DRY:+(dry-run)}"
DEBIAN_FRONTEND=noninteractive "${APT[@]}" $DRY dist-upgrade -y

# Extra packages (if any)
if [[ -f "$HERE/EXTRA_PACKAGES" && -s "$HERE/EXTRA_PACKAGES" ]]; then
  PKGS="$(cat "$HERE/EXTRA_PACKAGES")"
  if [[ "$NEWINSTALL" -eq 1 ]]; then
    echo "[+] Installing/upgrading extra packages: $PKGS"
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive "${APT[@]}" $DRY install -y $PKGS
  else
    echo "[+] Upgrading extra packages (only if already installed): $PKGS"
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive "${APT[@]}" $DRY install --only-upgrade -y $PKGS
  fi
fi

# Snaps (if any)
if [[ -z "$DRY" && -d "$HERE/snaps" ]]; then
  for a in "$HERE"/snaps/*.assert; do
    [[ -e "$a" ]] || continue
    base="${a%.assert}"
    echo "[+] Installing snap: $(basename "$base")"
    snap ack "$a"
    snap install "$base.snap" || snap refresh --amend "$base.snap" || true
  done
fi

echo "[+] Done."
[[ -f /var/run/reboot-required ]] && echo "[!] Reboot required: sudo reboot"
INSTALL_EOF
chmod +x "$BUNDLE/install.sh"

printf '%s\n' "$EXTRA_PKGS" > "$BUNDLE/EXTRA_PACKAGES"
printf '%s\n' "$MODE" > "$BUNDLE/MODE"

# ---------- 6. Checksums and packaging ----------
log "Generating SHA256SUMS"
( cd "$BUNDLE" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )

{
  echo "mode=$MODE"
  echo "built_at=$STAMP"
  echo "arch=$ARCH"
  echo "base_os=$PRETTY_NAME"
  echo "kernel_running=$(uname -r)"
  echo "deb_count=$DEB_COUNT"
  echo "extra_packages=$EXTRA_PKGS"
  echo "skipped_packages=$SKIPPED_PKGS"
  echo "xensor_deb=$(basename "${XENSOR_DEB:-none}")"
  echo "snaps=$SNAPS"
} > "$BUNDLE/MANIFEST.txt"

TARBALL="$OUT_DIR/$NAME.tar.gz"
log "Creating archive: $TARBALL"
tar -C "$WORK" -czf "$TARBALL" "$NAME"
sha256sum "$TARBALL" > "$TARBALL.sha256"

log "Done"
ls -lh "$TARBALL"
echo
echo "On the offline machine:"
echo "  sha256sum $(basename "$TARBALL")      # compare with the .sha256 file"
echo "  tar xzf $(basename "$TARBALL")"
echo "  cd $NAME"
echo "  sudo ./install.sh --dry-run          # simulate first"
echo "  sudo ./install.sh                    # install (mode: $MODE)"
echo "  sudo ./install.sh --install-extras   # force: also install extra packages that are missing"
echo "  sudo ./install.sh --upgrade-only     # force: only upgrade extra packages already installed"

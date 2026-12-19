#!/usr/bin/env bash
#
# Builds a lightweight Ubuntu-based image for the Orange Pi 4 Pro (Allwinner
# A733), ready for Open5GS, using the official orangepi-build system:
#   - kernel with SCTP, TUN, IPv6 NAT and 48-bit virtual addresses (MongoDB 8.0)
#   - minimal profile, without documentation
#   - MongoDB 8.0 and Open5GS preinstalled (userpatches/customize-image.sh)
#
# Usage (on Ubuntu 20.04, 22.04 or 24.04 x86_64, physical machine or VM):
#   sudo bash build-open5gs-image.sh
#
# Optional variables:
#   BRANCH=current|legacy       kernel 6.6 (default) or 5.15
#   RELEASE=noble|jammy         Ubuntu 24.04 (default) or 22.04 (noble requires BRANCH=current)
#   BUILD_MINIMAL=yes|no        minimal (default) or standard orangepi-build profile
#   BUILD_DESKTOP=no|yes        server (default) or desktop image (jammy only)
#   DESKTOP_ENVIRONMENT=xfce    desktop environment if BUILD_DESKTOP=yes
#   BUILD_DIR=<path>            where to clone orangepi-build (default ~/orangepi-build)
#   GITEE_SERVER=yes            download the sources from gitee instead of GitHub
#
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $EUID -ne 0 ]]; then
	exec sudo --preserve-env=BRANCH,RELEASE,BUILD_MINIMAL,BUILD_DESKTOP,DESKTOP_ENVIRONMENT,BUILD_DIR,GITEE_SERVER,DOWNLOAD_MIRROR \
		bash "${BASH_SOURCE[0]}" "$@"
fi

# Clean PATH: orangepi-build passes PATH through an eval, and user-added entries
# containing spaces or parentheses would break the U-Boot build.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

BOARD=orangepi4pro
LINUXFAMILY=sun60iw2
BRANCH="${BRANCH:-current}"
RELEASE="${RELEASE:-noble}"
BUILD_MINIMAL="${BUILD_MINIMAL:-yes}"
BUILD_DESKTOP="${BUILD_DESKTOP:-no}"
REPO_URL="https://github.com/orangepi-xunlong/orangepi-build.git"
REPO_BRANCH="next"

REAL_USER="${SUDO_USER:-root}"
REAL_HOME="$(getent passwd "$REAL_USER" | cut -d: -f6)"
BUILD_DIR="${BUILD_DIR:-$REAL_HOME/orangepi-build}"

log()  { printf '\e[1;32m[open5gs-build]\e[0m %s\n' "$*"; }
die()  { printf '\e[1;31m[open5gs-build] ERROR:\e[0m %s\n' "$*" >&2; exit 1; }

# --- Checks --------------------------------------------------------------------
case "$BRANCH:$RELEASE" in
	current:jammy|legacy:jammy) ;;
	current:noble)
		# Ubuntu 24.04: supported by orangepi-build but not declared by Orange Pi
		# for this board (DISTRIB_TYPE_CURRENT). The release-specific parts of the
		# sun60iw2 family only concern the desktop.
		log "WARNING: Ubuntu 24.04 (noble) is not officially declared for the Orange Pi 4 Pro"
		[[ "$BUILD_DESKTOP" == yes ]] && die "noble is only supported for server images (BUILD_DESKTOP=no)"
		;;
	*) die "unsupported combination: BRANCH=$BRANCH RELEASE=$RELEASE (valid: current+noble, current+jammy, legacy+jammy)" ;;
esac
[[ "$(uname -m)" == x86_64 ]] || die "an x86_64 host is required"
# Supported hosts: Ubuntu 20.04, 22.04 and 24.04, on a physical machine or VM.
# WSL is not supported.
grep -qiE 'microsoft|wsl' /proc/version && die "WSL is not supported: use Ubuntu on a physical machine or a VM"
HOST_ID="$(. /etc/os-release && echo "${ID:-}")"
HOST_CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
[[ "$HOST_ID" == ubuntu ]] || die "an Ubuntu host is required (found: ${HOST_ID:-unknown})"
case "$HOST_CODENAME" in
	focal|jammy|noble) ;;
	*) die "Ubuntu $HOST_CODENAME is not supported as a build host: use 20.04, 22.04 or 24.04" ;;
esac

LINUXCONFIG="linux-${LINUXFAMILY}-${BRANCH}-a733"
FRAGMENT="$PROJECT_DIR/userpatches/kernel.config"
[[ -f "$FRAGMENT" ]] || die "missing $FRAGMENT"

# --- Prerequisites -------------------------------------------------------------
# Only git is needed to clone orangepi-build, which installs all its other
# dependencies (~130 packages) by itself on the first run.
if ! command -v git >/dev/null; then
	log "Installing git"
	apt-get update -qq
	DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends git ca-certificates
fi

# qemu-aarch64 must be registered in binfmt_misc to run ARM64 programs in the
# rootfs chroot. orangepi-build tries to do it but ignores any failure, which
# only shows up much later ("Exec format error").
NEED_PKGS=()
[[ -x /usr/bin/qemu-aarch64-static ]] || NEED_PKGS+=(qemu-user-static)
command -v update-binfmts >/dev/null || NEED_PKGS+=(binfmt-support)
if (( ${#NEED_PKGS[@]} )); then
	log "Installing ${NEED_PKGS[*]}"
	apt-get update -qq
	DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${NEED_PKGS[@]}"
fi
mountpoint -q /proc/sys/fs/binfmt_misc || mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true
if [[ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
	systemctl restart systemd-binfmt 2>/dev/null || true
	[[ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]] || update-binfmts --enable qemu-aarch64 2>/dev/null || true
fi
if ! grep -q '^enabled' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null; then
	die "qemu-aarch64 is not registered in binfmt_misc. Containers (LXC/Proxmox, Docker) are not
       supported as build hosts: use a physical machine or a VM.
       Diagnostics: systemd-detect-virt; ls /proc/sys/fs/binfmt_misc/"
fi
log "OK: qemu-aarch64 registered in binfmt_misc"

# --- orangepi-build sources ----------------------------------------------------
if [[ ! -d "$BUILD_DIR/.git" ]]; then
	log "Cloning orangepi-build ($REPO_BRANCH) into $BUILD_DIR"
	sudo -u "$REAL_USER" git clone --depth 1 -b "$REPO_BRANCH" "$REPO_URL" "$BUILD_DIR"
fi
BASE_CONFIG="$BUILD_DIR/external/config/kernel/$LINUXCONFIG.config"
[[ -f "$BASE_CONFIG" ]] || die "base kernel config not found: $BASE_CONFIG"

# --- Kernel config (SCTP, TUN, 48-bit VA) --------------------------------------
USERPATCHES="$BUILD_DIR/userpatches"
mkdir -p "$USERPATCHES"
OUT_CONFIG="$USERPATCHES/$LINUXCONFIG.config"
TMP_CONFIG="$(mktemp)"
trap 'rm -f "$TMP_CONFIG"' EXIT

log "Generating $OUT_CONFIG (Orange Pi base + kernel.config)"
cp "$BASE_CONFIG" "$TMP_CONFIG"
mapfile -t KEYS < <(sed 's/\r$//' "$FRAGMENT" | sed -nE 's/^(CONFIG_[A-Za-z0-9_]+)=.*/\1/p; s/^# (CONFIG_[A-Za-z0-9_]+) is not set$/\1/p')
for k in "${KEYS[@]}"; do
	sed -i -E "/^${k}=|^# ${k} is not set\$/d" "$TMP_CONFIG"
done
{
	cat "$TMP_CONFIG"
	echo
	echo "# --- userpatches/kernel.config (added by build-open5gs-image.sh) ---"
	sed 's/\r$//' "$FRAGMENT" | grep -E '^(CONFIG_[A-Za-z0-9_]+=|# CONFIG_[A-Za-z0-9_]+ is not set$)'
} > "$TMP_CONFIG.new"

# If the config has changed, delete the kernel packages already built:
# orangepi-build does not rebuild the kernel if the .deb already exists.
if ! cmp -s "$TMP_CONFIG.new" "$OUT_CONFIG"; then
	log "Kernel config changed: removing the ${BRANCH}-${LINUXFAMILY} kernel packages already built"
	rm -f "$BUILD_DIR"/output/debs/linux-{image,dtb,headers,source}-"${BRANCH}-${LINUXFAMILY}"_*.deb
fi
mv "$TMP_CONFIG.new" "$OUT_CONFIG"

# orangepi-build reads lib.config AFTER choosing the mirrors: the rootfs and the
# image use the official Ubuntu repository instead of the Chinese one.
cat > "$USERPATCHES/lib.config" <<'EOF'
# Generated by build-open5gs-image.sh
UBUNTU_MIRROR='ports.ubuntu.com/'
EOF

sed 's/\r$//' "$PROJECT_DIR/userpatches/customize-image.sh" > "$USERPATCHES/customize-image.sh"
chmod +x "$USERPATCHES/customize-image.sh"
chown -R "$(stat -c %U:%G "$BUILD_DIR")" "$USERPATCHES"

# --- Build ---------------------------------------------------------------------
ARGS=(
	BOARD="$BOARD"
	BRANCH="$BRANCH"
	RELEASE="$RELEASE"
	BUILD_OPT=image
	BUILD_MINIMAL="$BUILD_MINIMAL"
	BUILD_DESKTOP="$BUILD_DESKTOP"
	KERNEL_CONFIGURE=no
	KERNEL_KEEP_CONFIG=no
	# Toolchains are downloaded from the tsinghua/bfsu mirrors (Orange Pi's
	# default): with any other value orangepi-build uses redirect.armbian.com,
	# which does not respond, and skips the toolchains without an error. Ubuntu
	# packages still come from the official repository (see lib.config above).
	DOWNLOAD_MIRROR="${DOWNLOAD_MIRROR:-china}"
)
if [[ "$BUILD_DESKTOP" == yes ]]; then
	ARGS+=(
		DESKTOP_ENVIRONMENT="${DESKTOP_ENVIRONMENT:-xfce}"
		DESKTOP_ENVIRONMENT_CONFIG_NAME=config_base
		DESKTOP_APPGROUPS_SELECTED=""
	)
fi
[[ -n "${GITEE_SERVER:-}" ]] && ARGS+=(GITEE_SERVER="$GITEE_SERVER")

STAMP="$(mktemp)"
log "Starting orangepi-build: ${ARGS[*]}"
if ! ( cd "$BUILD_DIR" && ./build.sh "${ARGS[@]}" ); then
	die "orangepi-build failed (see the messages above)"
fi
# orangepi-build sometimes exits with 0 even after an error: the checks below
# make sure that the kernel package and the image actually exist.

# --- Verification --------------------------------------------------------------
KDEB="$(ls -t "$BUILD_DIR"/output/debs/linux-image-"${BRANCH}-${LINUXFAMILY}"_*.deb 2>/dev/null | head -1 || true)"
[[ -n "$KDEB" ]] || die "kernel package not found in $BUILD_DIR/output/debs"
log "Checking $(basename "$KDEB")"
dpkg-deb -c "$KDEB" | grep '/kernel/net/sctp/sctp\.ko' \
	|| die "sctp.ko is NOT in the kernel package"
dpkg-deb -c "$KDEB" | grep '/kernel/drivers/net/tun\.ko' \
	|| die "tun.ko is NOT in the kernel package (required by the Open5GS UPF)"
KTMP="$(mktemp -d)"
dpkg-deb -x "$KDEB" "$KTMP"
for opt in CONFIG_IP_SCTP=m CONFIG_TUN=m CONFIG_ARM64_VA_BITS=48; do
	if ! grep -qx "$opt" "$KTMP"/boot/config-*; then
		rm -rf "$KTMP"
		die "$opt not found in the kernel package's /boot/config-*"
	fi
	log "OK: $opt"
done
rm -rf "$KTMP"
log "OK: sctp.ko and tun.ko are in the kernel package"

IMG="$(find "$BUILD_DIR/output/images" -type f -name '*.img' -newer "$STAMP" 2>/dev/null | head -1 || true)"
rm -f "$STAMP"
[[ -n "$IMG" ]] || die "image not found in $BUILD_DIR/output/images"

mkdir -p "$PROJECT_DIR/output"
log "Copying $(basename "$IMG") to $PROJECT_DIR/output/"
cp -f "$IMG" "$PROJECT_DIR/output/"
for extra in "${IMG}.sha" "${IMG%.img}.img.sha"; do
	[[ -f "$extra" ]] && cp -f "$extra" "$PROJECT_DIR/output/"
done
log "Done: $PROJECT_DIR/output/$(basename "$IMG")"

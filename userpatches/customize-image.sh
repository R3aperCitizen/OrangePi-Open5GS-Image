#!/bin/bash
# Run by orangepi-build inside the rootfs chroot, before the image is created.
# Arguments: $1=RELEASE $2=LINUXFAMILY $3=BOARD $4=BUILD_DESKTOP $5=ARCH
#
# Prepares a lightweight image for Open5GS:
#   - official Ubuntu apt repository instead of the Chinese mirror
#   - no documentation, man pages or translations
#   - SCTP loaded at boot, lksctp-tools
#   - MongoDB 8.0 (official MongoDB repository) and Open5GS (official PPA)
#   - IPv4 forwarding and NAT for the UEs (sysctl + iptables-persistent)

set -e

RELEASE=$1
BOARD=$3
export DEBIAN_FRONTEND=noninteractive

echo ">>> customize-image: Open5GS + SCTP for ${BOARD} (${RELEASE})"

case "$RELEASE" in
	jammy|noble) ;;
	*)
		echo ">>> ERROR: unsupported RELEASE=$RELEASE (supported: jammy, noble)" >&2
		exit 1
		;;
esac

# --- Apt repositories ---------------------------------------------------------
# orangepi-build uses Chinese mirrors by default (DOWNLOAD_MIRROR=china ->
# repo.huaweicloud.com): switch back to the official Ubuntu repository for ARM.
for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
	[ -f "$f" ] || continue
	sed -i -E 's#https?://(repo\.huaweicloud\.com|mirrors\.tuna\.tsinghua\.edu\.cn|mirrors\.bfsu\.edu\.cn|mirrors\.ustc\.edu\.cn)/ubuntu-ports/?#http://ports.ubuntu.com/ubuntu-ports/#g' "$f"
done

# --- No documentation, man pages or translations (like Ubuntu minimal images) ---
cat > /etc/dpkg/dpkg.cfg.d/01-open5gs-minimize <<'EOF'
# Lightweight image: dpkg does not install documentation, man pages or translations
path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/lintian/*
path-exclude=/usr/share/locale/*/LC_MESSAGES/*.mo
EOF

# --- Unneeded packages ----------------------------------------------------------
# Removes a package only if apt does not have to remove anything else with it
# (i.e. no board package depends on it). Orphaned dependencies are removed by
# the "apt-get autoremove" that orangepi-build runs after this script.
purge_if_leaf() {
	local p n
	for p in "$@"; do
		dpkg -s "$p" >/dev/null 2>&1 || continue
		n=$(apt-get -s purge "$p" 2>/dev/null | grep -c '^Purg ' || true)
		if [ "$n" = 1 ]; then
			apt-get purge -y -qq "$p" >/dev/null
			echo ">>> removed $p"
		else
			echo ">>> keeping $p (required by other packages)"
		fi
	done
}
purge_if_leaf mc iozone3 network-manager-openvpn openvpn alsa-utils sysstat man-db

# --- MongoDB 8.0 and Open5GS repositories ---------------------------------------
# Downloads a key and checks its fingerprint before trusting it.
add_key() {
	local url=$1 fpr=$2 dest=$3 got gh
	gh=$(mktemp -d)
	curl -fsSL "$url" -o "$dest.tmp"
	got=$(GNUPGHOME="$gh" gpg --show-keys --with-colons "$dest.tmp" 2>/dev/null | awk -F: '/^fpr/ {print $10; exit}')
	rm -rf "$gh"
	if [ "$got" != "$fpr" ]; then
		rm -f "$dest.tmp"
		echo ">>> ERROR: fingerprint of key $url = '$got', expected $fpr" >&2
		exit 1
	fi
	mv "$dest.tmp" "$dest"
}

add_key https://pgp.mongodb.com/server-8.0.asc \
	4B0752C1BCA238C0B4EE14DC41DE058A4E7DCA05 /usr/share/keyrings/mongodb-server-8.0.asc
echo "deb [arch=arm64 signed-by=/usr/share/keyrings/mongodb-server-8.0.asc] https://repo.mongodb.org/apt/ubuntu ${RELEASE}/mongodb-org/8.0 multiverse" \
	> /etc/apt/sources.list.d/mongodb-org-8.0.list

add_key "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0xCA542085D893C03492F35E1EACC46E8E238249B1" \
	CA542085D893C03492F35E1EACC46E8E238249B1 /usr/share/keyrings/open5gs-ppa.asc
echo "deb [signed-by=/usr/share/keyrings/open5gs-ppa.asc] https://ppa.launchpadcontent.net/open5gs/latest/ubuntu ${RELEASE} main" \
	> /etc/apt/sources.list.d/open5gs.list

echo ">>> apt sources:"; grep -rhE '^(deb |URIs:)' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null || true

# --- Installation ---------------------------------------------------------------
#   mongodb-org-server      the mongod server only (no mongos)
#   mongodb-mongosh         shell, used by open5gs-dbctl to manage subscribers
#   mongodb-database-tools  mongodump/mongorestore (backup and restore), mongoimport/mongoexport
#   open5gs                 all 5G and 4G network functions (AMF, SMF, UPF, MME, ...)
#   iptables-persistent     NAT for UE traffic, restored at every boot
#   lksctp-tools            SCTP tools (checksctp, sctp_test)
#
# When installed, iptables-persistent offers to save the active rules: in the
# chroot those would be the build machine's rules, so disable that and write
# the rules explicitly further below.
echo "iptables-persistent iptables-persistent/autosave_v4 boolean false" | debconf-set-selections
echo "iptables-persistent iptables-persistent/autosave_v6 boolean false" | debconf-set-selections
apt-get update
apt-get install -y --no-install-recommends \
	mongodb-org-server mongodb-mongosh mongodb-database-tools \
	open5gs iptables iptables-persistent lksctp-tools

# MongoDB does not enable itself at boot
systemctl enable mongod

# ogstun is created by systemd-networkd (/etc/systemd/network/99-open5gs.*).
# Enabling networkd also enables systemd-networkd-wait-online, which is not
# needed here (networkd only manages ogstun, with RequiredForOnline=false) and
# can delay boot until it times out: NetworkManager-wait-online already takes
# care of waiting for the network.
systemctl enable systemd-networkd
systemctl disable systemd-networkd-wait-online.service 2>/dev/null || true

# NetworkManager must leave ogstun alone (systemd-networkd manages it)
cat > /etc/udev/rules.d/90-open5gs-ogstun-unmanaged.rules <<'EOF'
SUBSYSTEM=="net", KERNEL=="ogstun", ENV{NM_UNMANAGED}="1"
EOF

# open5gs-dbctl (adds/removes subscribers from the command line) is not in the
# packages: download it from the source tree of the installed version.
O5GS_VER=$(dpkg-query -W -f='${Version}' open5gs-common | sed -E 's/[~+-].*//')
if curl -fsSL "https://raw.githubusercontent.com/open5gs/open5gs/v${O5GS_VER}/misc/db/open5gs-dbctl" \
	-o /usr/local/bin/open5gs-dbctl; then
	chmod 755 /usr/local/bin/open5gs-dbctl
	echo ">>> open5gs-dbctl ${O5GS_VER} installed"
else
	rm -f /usr/local/bin/open5gs-dbctl
	echo ">>> WARNING: could not download open5gs-dbctl ${O5GS_VER}"
fi

# --- SCTP -----------------------------------------------------------------------
echo "sctp" > /etc/modules-load.d/sctp.conf

# Remove any sctp blacklist entries (some hardening configurations disable it)
if grep -rlsE '^\s*(blacklist\s+sctp|install\s+sctp\s+/bin/(true|false))' /etc/modprobe.d/ >/dev/null; then
	grep -rlsE '^\s*(blacklist\s+sctp|install\s+sctp\s+/bin/(true|false))' /etc/modprobe.d/ | while read -r f; do
		sed -i -E 's/^\s*(blacklist\s+sctp|install\s+sctp\s+\/bin\/(true|false))/# &/' "$f"
		echo ">>> sctp blacklist commented out in $f"
	done
fi

# --- Forwarding and NAT for the UEs ---------------------------------------------
# Equivalent to:
#   sudo sysctl -w net.ipv4.ip_forward=1
#   echo "net.ipv4.ip_forward=1" | sudo tee /etc/sysctl.d/99-open5gs.conf
#   sudo iptables -t nat -A POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE
#   sudo apt install -y iptables-persistent   (saving the current rules)
# 10.45.0.0/16 is the default UE subnet in /etc/open5gs/upf.yaml.
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-open5gs.conf

# Rules loaded by netfilter-persistent at every boot (iptables-save format)
mkdir -p /etc/iptables
cat > /etc/iptables/rules.v4 <<'EOF'
*nat
:PREROUTING ACCEPT [0:0]
:INPUT ACCEPT [0:0]
:OUTPUT ACCEPT [0:0]
:POSTROUTING ACCEPT [0:0]
-A POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE
COMMIT
EOF
systemctl enable netfilter-persistent

# --- Cleanup --------------------------------------------------------------------
# Documentation, man pages and translations installed before 01-open5gs-minimize
find /usr/share/doc -mindepth 1 ! -type d ! -name copyright -delete
find /usr/share/doc -mindepth 1 -type d -empty -delete
rm -rf /usr/share/man/* /usr/share/info/* /usr/share/lintian/*
find /usr/share/locale -type f -name '*.mo' -delete

# Apt cache and indexes: run "apt update" on the board to regenerate them
apt-get clean
rm -rf /var/lib/apt/lists/*

echo ">>> customize-image: done"

# Orange Pi 4 Pro image for Open5GS

This project builds a lightweight image, based on Ubuntu 24.04, for the **Orange Pi 4 Pro** (Allwinner A733), ready to run **Open5GS**:

- a kernel with **SCTP** (`sctp.ko`), **TUN** (the UPF's `ogstun` interface) and a **48-bit** virtual address space, which MongoDB 8.0 needs;
- the **minimal** orangepi-build profile, without documentation, man pages or translations;
- **MongoDB 8.0** and **Open5GS** preinstalled from their official repositories, with IPv4 forwarding and NAT for the UEs already configured.

The build uses the official [orangepi-build](https://github.com/orangepi-xunlong/orangepi-build) system (`next` branch) without changing its configuration files. All customizations go through its `userpatches` mechanism.

> **Unofficial project.** It is not affiliated with or endorsed by Orange Pi, Allwinner, Canonical, Open5GS or MongoDB. All trademarks belong to their respective owners.

## Differences from the official image

| | Official | This image |
|---|---|---|
| `CONFIG_IP_SCTP` | not set | `m` (`sctp.ko` module, loaded at boot) |
| `CONFIG_TUN` | not set | `m`: without it, the `ogstun` interface cannot be created |
| `CONFIG_ARM64_VA_BITS` | 39 | 48: with 39 bits MongoDB 8.0 exits with `MmapAligned() failed` |
| `CONFIG_IP6_NF_TARGET_MASQUERADE` | not set | `m` (IPv6 NAT for the UEs) |
| Package profile | standard (compilers, dkms, SELinux, plymouth…) | minimal |
| Documentation, man pages, translations | yes | no (also excluded for packages installed later) |
| MongoDB | no | 8.0 (`mongodb-org-server`, `mongosh`, and `mongodb-database-tools` with `mongodump`/`mongorestore`), started at boot |
| Open5GS | no | latest version from the official `open5gs/latest` PPA |
| `open5gs-dbctl` | no | in `/usr/local/bin`, to manage subscribers |
| IPv4 forwarding | no | yes (`/etc/sysctl.d/99-open5gs.conf`) |
| IPv4 NAT for the UEs | no | `MASQUERADE` for `10.45.0.0/16` in `/etc/iptables/rules.v4`, loaded at boot by `iptables-persistent` |
| `lksctp-tools`, `iptables-persistent` | no | yes |
| Apt repository | Chinese mirror (`repo.huaweicloud.com`) | `ports.ubuntu.com` (official) |

> The toolchains are downloaded from Chinese mirrors (tsinghua/bfsu, the Orange Pi default). The alternative, the Armbian mirrors behind `redirect.armbian.com`, does not respond, and orangepi-build then skips the toolchains without reporting an error. The rootfs and the image use the official `ports.ubuntu.com` repository instead: the build script sets it in `userpatches/lib.config` inside the orangepi-build directory, and `customize-image.sh` checks the final apt sources again.

The GPG keys for MongoDB and the Open5GS PPA are downloaded during the build and accepted only if their fingerprints match the ones in `customize-image.sh`.

## Project structure

```
build-open5gs-image.sh          build script (Ubuntu)
userpatches/kernel.config       kernel config fragment (SCTP, TUN, 48-bit VA, IPv6 NAT)
userpatches/customize-image.sh  rootfs customization (Open5GS, MongoDB, size reduction)
output/                         final image (.img) and build.log (created by the build)
```

## Requirements

- An **x86_64** machine running **Ubuntu 20.04, 22.04 or 24.04**, either physical or a VM. WSL is not supported, and the script stops immediately if it detects it. LXC and Docker containers do not work either, because qemu cannot be registered in binfmt_misc there.
- About 50 GB of free disk space, 8 GB of RAM or more, and an internet connection
- Root privileges (`sudo`)
- The `universe` repository enabled (it is by default on Ubuntu)

You only need `git` to clone this repository. orangepi-build installs all its other dependencies on the first run.

> The build installs about 130 packages on the host (cross-compilers, qemu-user-static, debootstrap, nfs-kernel-server…) and clones orangepi-build into `~/orangepi-build`. A dedicated machine or VM is recommended.

## Build

```bash
git clone https://github.com/R3aperCitizen/OrangePi-Open5GS-Image.git
cd OrangePi-Open5GS-Image
mkdir -p output && sudo bash build-open5gs-image.sh 2>&1 | tee output/build.log
```

Variants (not tested):

```bash
sudo RELEASE=jammy bash build-open5gs-image.sh                 # Ubuntu 22.04
sudo BUILD_MINIMAL=no bash build-open5gs-image.sh              # standard orangepi-build profile
sudo BRANCH=legacy RELEASE=jammy bash build-open5gs-image.sh   # kernel 5.15
```

Run `bash build-open5gs-image.sh` rather than `./build-open5gs-image.sh`: the executable permission may be lost, for example when the files are copied from Windows.

The first build takes from one to several hours. Later builds are faster thanks to the caches and ccache. If the kernel config changes, the script deletes the kernel packages already built and forces a rebuild.

At the end, the script checks that the kernel package contains `sctp.ko` and `tun.ko`, and that its config has `CONFIG_IP_SCTP=m`, `CONFIG_TUN=m` and `CONFIG_ARM64_VA_BITS=48`. It then copies the image to `output/`.

## Writing the microSD card and first boot

Write `output/*.img` with [balenaEtcher](https://etcher.balena.io/) or Rufus.

> **Change the default passwords at first login.** The Orange Pi default credentials are `orangepi` / `orangepi`, and `orangepi` for root. Use `passwd` and `sudo passwd root`.

The apt indexes have been removed to save space. Run `sudo apt update` before installing anything.

Hold the kernel packages, so that an upgrade does not replace them with the Orange Pi ones, which lack SCTP, TUN and 48-bit addresses:

```bash
sudo apt-mark hold linux-image-current-sun60iw2 linux-dtb-current-sun60iw2
```

## Checks on the board

```bash
zcat /proc/config.gz 2>/dev/null | grep -E 'VA_BITS=|CONFIG_TUN=|IP_SCTP=' \
  || grep -E 'VA_BITS=|CONFIG_TUN=|IP_SCTP=' /boot/config-$(uname -r)
lsmod | grep sctp                     # module loaded
checksctp                             # "SCTP supported"
systemctl status mongod               # active (running)
systemctl list-units 'open5gs-*'      # all network functions active
ip addr show ogstun                   # 10.45.0.1/16 and 2001:db8:cafe::1/48
sysctl net.ipv4.ip_forward            # = 1
sudo iptables -t nat -S POSTROUTING   # MASQUERADE rule for 10.45.0.0/16
```

Alternatively, you can install the Open5GS WebUI (it requires Node.js) by following the [official guide](https://open5gs.org/open5gs/docs/guide/01-quickstart/).

### NAT for the UEs

The image already applies IPv4 NAT to the default UE subnet, `10.45.0.0/16`. This is equivalent to:

```bash
sudo sysctl -w net.ipv4.ip_forward=1
echo "net.ipv4.ip_forward=1" | sudo tee /etc/sysctl.d/99-open5gs.conf
sudo iptables -t nat -A POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE
sudo apt install -y iptables-persistent     # saving the current rules
```

If you change the UE subnet in `upf.yaml`, or add rules, edit the active ones with `iptables` and save them with `sudo netfilter-persistent save`. Alternatively, edit `/etc/iptables/rules.v4` directly and reload it with `sudo netfilter-persistent reload`.

IPv6 NAT is not configured, but the kernel supports it. To enable it:

```bash
sudo sysctl -w net.ipv6.conf.all.forwarding=1
echo "net.ipv6.conf.all.forwarding=1" | sudo tee -a /etc/sysctl.d/99-open5gs.conf
sudo ip6tables -t nat -A POSTROUTING -s 2001:db8:cafe::/48 ! -o ogstun -j MASQUERADE
sudo netfilter-persistent save
```

## Changing the kernel options

Edit `userpatches/kernel.config` and run the build again. Each option in the fragment replaces the one in the official config, then `olddefconfig` resolves the dependencies.

To update only the kernel on a board that is already set up, without rewriting the microSD card, copy the new package from `~/orangepi-build/output/debs/` to the board and install it:

```bash
sudo apt-mark unhold linux-image-current-sun60iw2
sudo dpkg -i linux-image-current-sun60iw2_*.deb
sudo apt-mark hold linux-image-current-sun60iw2
sudo reboot
```

## License

The scripts and configuration files in this repository are released under the [MIT License](LICENSE).

The images they build contain third-party software under its own licenses, including the Linux kernel (GPL-2.0), Open5GS (AGPL-3.0), MongoDB (SSPL), Ubuntu packages, and proprietary firmware from the board vendor. If you redistribute an image, you are responsible for complying with those licenses and with the trademark policies that apply.

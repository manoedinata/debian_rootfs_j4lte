#!/bin/bash
#
# Turns the generic Ubuntu Server arm64 cloud-image rootfs into a J4 stowaway
# rootfs (booted by the 6.12 RECOVERY kernel with j4.stowaway=/.stowaways/ubuntu,
# see initramfs/init) and packs it as a tarball for extraction on the phone.
#
# usage: ./build_ubuntu_stowaway.sh [rootfs.tar.xz] [output.tar.gz]
#   default input:  misc-files/ubuntu/ubuntu-24.04-server-cloudimg-arm64-root.tar.xz
#     (https://cloud-images.ubuntu.com/releases/noble/release/)
#   default output: misc-files/ubuntu/ubuntu-stowaway-rootfs.tar.gz
#
# Changes applied to the image:
#   - cloud-init disabled, hostname galaxy-j4, timezone Asia/Jakarta
#   - fstab: no root entry (p25 belongs to Android), /vendor + /efs read-only
#   - USB tether as a router: NetworkManager shared connection usb-share on
#     rndis0 (phone 172.16.42.1, DHCP + DNS via dnsmasq, NAT out of wlan0 with
#     the nftables backend: the kernel has no xtables MASQUERADE)
#   - NetworkManager (installed in a qemu chroot) as netplan renderer for WiFi;
#     p2p0 unmanaged; NM waits for /vendor + /efs (firmware, MAC)
#   - upstream regulatory.db (WiFi/BT firmware: the kernel reads /vendor/etc/wifi
#     directly, CONFIG_SCSC_CORE_FW_LOCATION)
#   - kernel modules from MODULES (modules_install output of build-6.12)
#   - root + user nata (uid 1000, password 1234, sudo) get the PC's SSH key;
#     sshd generates its host keys on first start (ssh-keygen -A)
#
# Needs: sudo, qemu-aarch64 binfmt (flag F), network for apt in the chroot.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IN="${1:-$ROOT/misc-files/ubuntu/ubuntu-24.04-server-cloudimg-arm64-root.tar.xz}"
OUT="${2:-$ROOT/misc-files/ubuntu/ubuntu-stowaway-rootfs.tar.gz}"
MODULES="${MODULES:-$ROOT/build-6.12-modinst-ubuntu/lib/modules}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_rsa.pub}"
R="${WORK:-$ROOT/ubuntu-rootfs}"

for f in "$IN" "$SSH_KEY"; do
	[ -f "$f" ] || { echo "error: missing $f" >&2; exit 1; }
done
[ -d "$MODULES" ] || { echo "error: missing $MODULES (make modules_install INSTALL_MOD_PATH=...)" >&2; exit 1; }
grep -q " $R/" /proc/mounts && { echo "error: something is still mounted under $R" >&2; exit 1; }

echo "==> extracting $(basename "$IN") into $R"
sudo rm -rf "$R"
sudo mkdir -p "$R"
sudo tar --xattrs --xattrs-include="*" -xJpf "$IN" -C "$R" --numeric-owner

echo "==> base configuration"
sudo tee "$R/etc/hostname" >/dev/null <<<"galaxy-j4"
sudo tee "$R/etc/hosts" >/dev/null <<'E'
127.0.0.1 localhost
127.0.1.1 galaxy-j4
::1 localhost ip6-localhost ip6-loopback
E
sudo touch "$R/etc/cloud/cloud-init.disabled"

sudo tee "$R/etc/fstab" >/dev/null <<'E'
# Stowaway: / is /.stowaways/ubuntu on Android USERDATA (mmcblk0p25), bind-mounted
# by the initramfs (j4.stowaway=). No root entry here: never fsck/resize p25,
# Android owns that filesystem.
# VENDOR (WiFi/BT firmware) and EFS (MAC addresses, modem NV data) are mounted
# strictly read-only: EFS is per-device and irreplaceable.
/dev/mmcblk0p19  /vendor  ext4  ro,nofail  0  0
/dev/mmcblk0p3   /efs     ext4  ro,nofail  0  0
E
sudo mkdir -p "$R/vendor" "$R/efs"

echo "==> kernel modules: $(ls "$MODULES" | tr '\n' ' ')"
sudo mkdir -p "$R/lib/modules"
sudo cp -a "$MODULES/." "$R/lib/modules/"
sudo rm -f "$R"/lib/modules/*/build "$R"/lib/modules/*/source

sudo install -d -m 700 "$R/root/.ssh"
sudo install -m 600 "$SSH_KEY" "$R/root/.ssh/authorized_keys"

echo "==> chroot: NetworkManager, user nata"
for m in proc sys dev dev/pts; do sudo mount --bind "/$m" "$R/$m"; done
sudo mv "$R/etc/resolv.conf" "$R/etc/resolv.conf.orig"
sudo cp -L /etc/resolv.conf "$R/etc/resolv.conf"
cleanup() {
	sudo rm -f "$R/etc/resolv.conf"
	sudo mv "$R/etc/resolv.conf.orig" "$R/etc/resolv.conf"
	for m in dev/pts dev sys proc; do sudo umount "$R/$m"; done
}
trap cleanup EXIT
sudo chroot "$R" /bin/bash -e <<'E'
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q --no-install-recommends network-manager dnsmasq-base wpasupplicant iw wireless-regdb rfkill
apt-get clean
id nata >/dev/null 2>&1 || useradd -m -u 1000 -s /bin/bash -G sudo,adm,dialout,video,audio,input,netdev nata
echo 'nata:1234' | chpasswd
install -d -m 700 -o nata -g nata /home/nata/.ssh
install -m 600 -o nata -g nata /root/.ssh/authorized_keys /home/nata/.ssh/authorized_keys
ln -sf /usr/share/zoneinfo/Asia/Jakarta /etc/localtime
echo Asia/Jakarta > /etc/timezone
update-alternatives --set regulatory.db /lib/firmware/regulatory.db-upstream || true
systemctl enable ssh.service NetworkManager.service
systemctl mask systemd-networkd-wait-online.service
# no dm-multipath in the J4 kernel, and no SAN disks on a phone
systemctl mask multipathd.service multipathd.socket
E
cleanup
trap - EXIT

# The cloud image ships without SSH host keys (cloud-init normally creates
# them); generate them on the phone at first start, never bake them in.
sudo mkdir -p "$R/etc/systemd/system/ssh.service.d"
sudo tee "$R/etc/systemd/system/ssh.service.d/10-hostkeys.conf" >/dev/null <<'E'
[Service]
ExecStartPre=
ExecStartPre=/usr/bin/ssh-keygen -A
ExecStartPre=/usr/sbin/sshd -t
E

echo "==> NetworkManager / netplan"
sudo rm -f "$R"/etc/netplan/*.yaml
sudo tee "$R/etc/netplan/01-network-manager-all.yaml" >/dev/null <<'E'
network:
  version: 2
  renderer: NetworkManager
E
sudo chmod 600 "$R/etc/netplan/01-network-manager-all.yaml"
sudo mkdir -p "$R/etc/NetworkManager/conf.d" "$R/etc/systemd/system/NetworkManager.service.d"
sudo tee "$R/etc/NetworkManager/conf.d/10-j4.conf" >/dev/null <<'E'
[main]
# NM's iptables NAT needs the xtables MASQUERADE target, which the J4 kernel
# lacks; nftables masquerade (NFT_MASQ) is built in.
firewall-backend=nftables
# no automatic "Wired connection 1" on rndis0 competing with usb-share
no-auto-default=*

[keyfile]
# p2p0: the SCSC driver's Wi-Fi Direct netdev; station and AP run on wlan0.
unmanaged-devices=interface-name:p2p0
E
# USB gadget link to the PC (rndis0 comes from the initramfs's configfs RNDIS
# gadget): the phone routes the PC to the internet. NM runs dnsmasq for DHCP/DNS
# and masquerades 172.16.42.0/24 out of the uplink (wlan0).
sudo install -d -m 700 "$R/etc/NetworkManager/system-connections"
sudo tee "$R/etc/NetworkManager/system-connections/usb-share.nmconnection" >/dev/null <<'E'
[connection]
id=usb-share
type=ethernet
interface-name=rndis0
autoconnect=true
autoconnect-priority=10

[ipv4]
method=shared
address1=172.16.42.1/24

[ipv6]
method=ignore
E
sudo chmod 600 "$R/etc/NetworkManager/system-connections/usb-share.nmconnection"
sudo tee "$R/etc/systemd/system/NetworkManager.service.d/wlbt.conf" >/dev/null <<'E'
# The built-in SCSC WiFi driver reads its firmware from /vendor and the MAC
# address from /efs when wlan0 first comes up: mount both before NM starts.
[Unit]
RequiresMountsFor=/vendor /efs
E

# File capabilities (security.capability xattrs: ping, mtr-packet, snap-confine,
# ...) do not survive the trip: Android's busybox tar cannot restore xattrs.
# Record them here and re-apply them with setcap on the phone's first boot.
echo "==> file capabilities"
sudo mkdir -p "$R/usr/local/lib/j4-stowaway"
sudo getcap -r "$R" 2>/dev/null | sed "s|^$R||" | awk '{print "setcap", $2, $1}' \
	| sudo tee "$R/usr/local/lib/j4-stowaway/restore-file-caps.sh" >/dev/null
sudo sed -i '1i #!/bin/sh\nset -e' "$R/usr/local/lib/j4-stowaway/restore-file-caps.sh"
sudo chmod 755 "$R/usr/local/lib/j4-stowaway/restore-file-caps.sh"
cat "$R/usr/local/lib/j4-stowaway/restore-file-caps.sh"
sudo tee "$R/etc/systemd/system/j4-restore-file-caps.service" >/dev/null <<'E'
[Unit]
Description=Re-apply file capabilities lost when the rootfs was unpacked on Android
ConditionPathExists=!/var/lib/j4-stowaway/file-caps-restored
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/j4-stowaway/restore-file-caps.sh
ExecStart=/bin/sh -c 'mkdir -p /var/lib/j4-stowaway && touch /var/lib/j4-stowaway/file-caps-restored'

[Install]
WantedBy=sysinit.target
E
sudo mkdir -p "$R/etc/systemd/system/sysinit.target.wants"
sudo ln -sf /etc/systemd/system/j4-restore-file-caps.service \
	"$R/etc/systemd/system/sysinit.target.wants/j4-restore-file-caps.service"

echo "==> packing $OUT"
sudo tar --xattrs --xattrs-include="*" -czpf "$OUT" -C "$R" --numeric-owner .
sudo chown "$(id -u):$(id -g)" "$OUT"
ls -l "$OUT"
sha256sum "$OUT"

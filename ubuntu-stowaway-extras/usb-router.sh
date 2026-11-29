# shellcheck shell=bash
#
# Extra for build_ubuntu_stowaway.sh (sourced; uses $R and in_chroot):
# the phone routes the PC to the internet over the USB link.
#
# Replaces unudhcpd (address + netmask only) with a NetworkManager shared
# connection usb-share on rndis0: 172.16.42.1/24, DHCP and DNS via dnsmasq,
# NAT of 172.16.42.0/24 out of the uplink (wlan0). The PC gets a lease with a
# gateway, e.g. 172.16.42.41 (no longer .2); SSH to the phone stays
# root@172.16.42.1. On the PC, a higher route metric on the USB connection keeps
# its own WiFi preferred while present, e.g.
#   nmcli con mod "Wired connection 1" ipv4.route-metric 700
#
# Verified on the phone 2026-11-29 (also across a reboot): PC lease with
# gateway + DNS, ping and HTTPS through the phone.

in_chroot <<'E'
apt-get install -y -q --no-install-recommends dnsmasq-base
apt-get clean
systemctl disable unudhcpd.service
E

# NM's iptables NAT needs the xtables MASQUERADE target, which the J4 kernel
# lacks; nftables masquerade (NFT_MASQ) is built in. Shared with wifi-repeater.
sudo tee "$R/etc/NetworkManager/conf.d/20-nat-nftables.conf" >/dev/null <<'E'
[main]
firewall-backend=nftables
E
sudo tee "$R/etc/NetworkManager/conf.d/30-usb-router.conf" >/dev/null <<'E'
[main]
# no automatic "Wired connection 1" on rndis0 competing with usb-share
no-auto-default=*

[keyfile]
# overrides 10-j4.conf: rndis0 is managed now (usb-share). p2p0: the SCSC
# driver's Wi-Fi Direct netdev; station and AP run on wlan0.
unmanaged-devices=interface-name:p2p0
E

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

# shellcheck shell=bash
#
# Extra for build_ubuntu_stowaway.sh (sourced; uses $R, $ROOT and in_chroot):
# two uplinks, in this order of preference:
#   1. mobile data + v2ray: v2rayA's transparent proxy carries the phone's
#      own traffic and the USB (rndis0) / hotspot (ap0) clients through the
#      v2ray tunnel, and the tunnel itself only ever uses mobile data (rmnet0)
#   2. direct WiFi (repeater): when the tunnel over mobile data stops working
#      (e.g. the package ran out), everything goes out over wlan0 directly,
#      without v2ray; back to 1 as soon as the tunnel works again.
# v2rayA keeps running in both states.
#
# Needs mobile-data earlier in EXTRAS (rmnet0); usb-router and wifi-repeater
# for the clients. Files in ubuntu-stowaway-extras/v2ray-mobile/:
#   v2ray-mobile-route      tunnel over rmnet0 only (cgroup mark 0x2000 ->
#                           table 2000), client DNS fix for tproxy mode
#   20-mobile-route.conf    v2raya.service drop-in: reload those rules
#                           whenever v2rayA (re)starts
#   50-v2ray-mobile-route   NM dispatcher: rmnet0 route when mobile data is up
#   v2ray-failover(.service) probes the tunnel over rmnet0 every 60 s (a
#                           throwaway xray with v2rayA's active outbound bound
#                           to rmnet0) and switches between 1. and 2.
#
# v2rayA itself comes from the Dae Universe apt repository (as the v2rayA
# README says). Its settings live in its own database and need the web UI
# once, after the first boot: http://<phone>:2017, create the admin account,
# add the server, then Settings: transparent proxy on, type tproxy, "share
# in LAN" on. Verified 2026-11-29: tunnel over rmnet0, failover to direct
# WiFi after mobile data went down and back, hotspot client browsing.

F="$ROOT/ubuntu-stowaway-extras/v2ray-mobile"
[ -x "$R/usr/sbin/samsungipcd" ] || {
	echo "error: v2ray-mobile needs mobile-data earlier in EXTRAS" >&2
	exit 1
}

sudo curl -fsSL -o "$R/etc/apt/sources.list.d/daeuniverse.list" \
	https://daeuniverse.pages.dev/daeuniverse.list
sudo curl -fsSL -o "$R/usr/share/keyrings/daeuniverse-archive-goose.gpg" \
	https://daeuniverse.pages.dev/daeuniverse-archive-goose.gpg

sudo install -m 755 "$F/v2ray-mobile-route" "$R/usr/local/sbin/v2ray-mobile-route"
sudo install -m 755 "$F/v2ray-failover" "$R/usr/local/sbin/v2ray-failover"
sudo install -D -m 755 "$F/50-v2ray-mobile-route" "$R/etc/NetworkManager/dispatcher.d/50-v2ray-mobile-route"
sudo install -D -m 644 "$F/20-mobile-route.conf" "$R/etc/systemd/system/v2raya.service.d/20-mobile-route.conf"
sudo install -m 644 "$F/v2ray-failover.service" "$R/etc/systemd/system/v2ray-failover.service"

in_chroot <<'E'
apt-get update -q
# dnsmasq: the failover's DNS stand-in; curl: its probe
apt-get install -y -q v2raya dnsmasq-base curl
apt-get clean
systemctl enable v2raya.service v2ray-failover.service
E

# shellcheck shell=bash
#
# Extra for build_ubuntu_stowaway.sh (sourced; uses $R, $ROOT and in_chroot):
# mobile data over the J4's Shannon modem.
#
#   samsungipcd boots the modem (RADIO partition, NV data from /efs) and
#   emulates an AT modem on the legacy pty /dev/ptyp0; ModemManager sees
#   /dev/ttyp0 plus the modem driver's rmnet0, grouped by the udev rule and
#   handled by the samsungipcd plugin (AT+CGACT/CGCONTRDP, static IP on
#   rmnet0). NetworkManager's "Mobile data" profile dials it at boot.
#
# Binaries come from ./build_ubuntu_modem.sh (misc-files/ubuntu/modem/). The
# plugin only loads into the modemmanager it was built against, so the
# rootfs's version must match MM_VERSION, and the package is held
# (apt-mark hold modemmanager) so an upgrade cannot break it silently. After
# Ubuntu updates modemmanager: unhold, rebuild with build_ubuntu_modem.sh
# (needs a patch for the new version), reinstall.
#
# Settings (environment):
#   MOBILE_APN   default internet (Telkomsel)
#
# The profile uses route-metric 900: WiFi/USB stay preferred, mobile data is
# the fallback. Verified on the phone 2026-11-29: LTE attach, bearer up on
# rmnet0, carrier DNS reachable through it.

MOBILE_APN="${MOBILE_APN:-internet}"
M="$ROOT/misc-files/ubuntu/modem"
for f in samsungipcd libsamsung-ipc.so.0.0.0 libmm-plugin-samsungipcd.so MM_VERSION; do
	[ -f "$M/$f" ] || { echo "error: missing $M/$f - run ./build_ubuntu_modem.sh" >&2; exit 1; }
done

mm_rootfs=$(in_chroot <<<"dpkg-query -W -f='\${Version}' modemmanager")
mm_plugin=$(cat "$M/MM_VERSION")
if [ "$mm_rootfs" != "$mm_plugin" ]; then
	echo "error: rootfs has modemmanager $mm_rootfs, the plugin was built for $mm_plugin" \
		"- rerun ./build_ubuntu_modem.sh" >&2
	exit 1
fi

L="$R/usr/lib/aarch64-linux-gnu"
sudo install -m 755 "$M/samsungipcd" "$R/usr/sbin/samsungipcd"
sudo install -m 755 "$M/libsamsung-ipc.so.0.0.0" "$L/libsamsung-ipc.so.0.0.0"
sudo ln -sf libsamsung-ipc.so.0.0.0 "$L/libsamsung-ipc.so.0"
sudo install -m 755 "$M/libmm-plugin-samsungipcd.so" "$L/ModemManager/libmm-plugin-samsungipcd.so"

sudo install -m 755 "$ROOT/samsungipcd-service/samsungipcd-start" "$R/usr/libexec/samsungipcd-start"
sudo install -m 755 "$ROOT/samsungipcd-service/samsungipcd-wait" "$R/usr/libexec/samsungipcd-wait"
sudo install -m 644 "$ROOT/samsungipcd-service/samsungipcd.service" "$R/etc/systemd/system/samsungipcd.service"
sudo install -D -m 644 "$ROOT/mm-plugin-samsungipcd/77-mm-samsungipcd.rules" \
	"$R/etc/udev/rules.d/77-mm-samsungipcd.rules"
echo "SAMSUNGIPCD_APN=$MOBILE_APN" | sudo tee "$R/etc/default/samsungipcd" >/dev/null

sudo install -d -m 700 "$R/etc/NetworkManager/system-connections"
nmcli --offline connection add type gsm con-name "Mobile data" autoconnect yes \
	gsm.apn "$MOBILE_APN" ipv4.route-metric 900 ipv6.method ignore \
	| sudo tee "$R/etc/NetworkManager/system-connections/mobile-data.nmconnection" >/dev/null
sudo chmod 600 "$R/etc/NetworkManager/system-connections/mobile-data.nmconnection"

in_chroot <<'E'
ldconfig
systemctl enable samsungipcd.service ModemManager.service
apt-mark hold modemmanager
E

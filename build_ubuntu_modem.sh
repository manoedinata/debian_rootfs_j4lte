#!/bin/bash
#
# Builds the J4 mobile data userspace for the Ubuntu 24.04 stowaway, natively
# for arm64 in a build chroot (qemu-aarch64 binfmt):
#   - libsamsung-ipc (libsamsung-ipc/, herolte/Shannon profile)
#   - samsungipcd (samsungipcd/), the AT modem emulation on top of Samsung IPC
#   - the samsungipcd ModemManager plugin, built inside the exact Ubuntu
#     modemmanager source it will be loaded by
#     (mm-plugin-samsungipcd/0100-plugins-add-samsungipcd-mm-<version>.patch)
# into misc-files/ubuntu/modem/, which ubuntu-stowaway-extras/mobile-data.sh
# installs. Rerun only when the sources or Ubuntu's modemmanager change.
#
# The plugin only loads into the modemmanager it was built against: the
# version is recorded in misc-files/ubuntu/modem/MM_VERSION and the extra
# checks it against the rootfs and holds the package.
#
# The build chroot (ubuntu-build-rootfs/, the same cloud image with deb-src
# and modemmanager's build dependencies, ~180 packages) is created on the
# first run and reused; delete it to start over.
#
# Compiling runs at native speed, like pmbootstrap's crossdirect: the host's
# LLVM and its x86_64 libraries are bind-mounted read-only into the arm64
# chroot (Ubuntu's multiarch dirs /usr/lib/x86_64-linux-gnu, /usr/lib64 and
# /usr/lib/llvm-N do not exist in an arm64 rootfs, so nothing collides), and
# /usr/local/bin/xcc runs that clang with --target=aarch64-linux-gnu against
# the chroot's own headers and libraries (gcc's crt files, sysroot /). Only
# make, the shell, configure and meson stay emulated by qemu.
#
# usage: ./build_ubuntu_modem.sh
# Needs: sudo, qemu-aarch64 binfmt (flag F), network, host clang + lld
# (LLVM_DIR, default: the directory of the host's clang).
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${IMAGE:-$ROOT/misc-files/ubuntu/ubuntu-24.04-server-cloudimg-arm64-root.tar.xz}"
B="${BUILD_ROOT:-$ROOT/ubuntu-build-rootfs}"
OUT="$ROOT/misc-files/ubuntu/modem"
LLVM_DIR="${LLVM_DIR:-$(dirname "$(dirname "$(readlink -f "$(command -v clang)")")")}"
HOST_DIRS="/usr/lib/x86_64-linux-gnu /usr/lib64 $LLVM_DIR"

[ -f "$IMAGE" ] || { echo "error: missing $IMAGE" >&2; exit 1; }
[ -x "$LLVM_DIR/bin/clang" ] && [ -x "$LLVM_DIR/bin/ld.lld" ] \
	|| { echo "error: host clang/ld.lld not found in LLVM_DIR=$LLVM_DIR" >&2; exit 1; }
if grep -q " $B/" /proc/mounts; then
	echo "error: something is still mounted under $B" >&2
	exit 1
fi

# run the bash script on stdin inside the build chroot, with network for apt
# and the host's LLVM (native x86_64, read-only) for xcc
in_build_chroot() {
	local m d rc=0
	for m in proc sys dev dev/pts; do sudo mount --bind "/$m" "$B/$m"; done
	for d in $HOST_DIRS; do
		sudo mkdir -p "$B$d"
		sudo mount --bind -o ro "$d" "$B$d"
	done
	[ -e "$B/lib64" ] || sudo ln -s usr/lib64 "$B/lib64"
	sudo mv "$B/etc/resolv.conf" "$B/etc/resolv.conf.orig"
	sudo cp -L /etc/resolv.conf "$B/etc/resolv.conf"
	sudo chroot "$B" /usr/bin/env DEBIAN_FRONTEND=noninteractive /bin/bash -e || rc=$?
	sudo rm -f "$B/etc/resolv.conf"
	sudo mv "$B/etc/resolv.conf.orig" "$B/etc/resolv.conf"
	for d in $HOST_DIRS; do sudo umount "$B$d"; done
	for m in dev/pts dev sys proc; do sudo umount "$B/$m"; done
	return $rc
}

if [ ! -f "$B/.j4-build-root" ]; then
	echo "==> creating the build chroot $B"
	sudo rm -rf "$B"
	sudo mkdir -p "$B"
	sudo tar -xJpf "$IMAGE" -C "$B" --numeric-owner
	sudo sed -i 's/^Types: deb$/Types: deb deb-src/' "$B/etc/apt/sources.list.d/ubuntu.sources"
	in_build_chroot <<'E'
apt-get update -q
apt-get build-dep -y -q modemmanager
apt-get install -y -q --no-install-recommends build-essential autoconf automake libtool \
	pkg-config libssl-dev dpkg-dev
apt-get clean
E
	sudo touch "$B/.j4-build-root"
fi

sudo tee "$B/usr/local/bin/xcc" >/dev/null <<E
#!/bin/sh
# crossdirect-style compiler (build_ubuntu_modem.sh): the host's x86_64 clang,
# bind-mounted, compiling for aarch64 against this chroot's headers/libraries
exec $LLVM_DIR/bin/clang --target=aarch64-linux-gnu -fuse-ld=lld "\$@"
E
sudo chmod 755 "$B/usr/local/bin/xcc"

echo "==> copying sources"
sudo rm -rf "$B/build"
sudo mkdir -p "$B/build/out"
sudo rsync -a --exclude .git "$ROOT/libsamsung-ipc/" "$B/build/libsamsung-ipc/"
sudo rsync -a --exclude .git "$ROOT/samsungipcd/" "$B/build/samsungipcd/"
sudo cp "$ROOT"/mm-plugin-samsungipcd/0100-plugins-add-samsungipcd-mm-*.patch "$B/build/"

echo "==> building libsamsung-ipc, samsungipcd and the ModemManager plugin"
in_build_chroot <<'E'
export CC=xcc
cd /build/libsamsung-ipc
./autogen.sh >/dev/null
./configure -q --prefix=/usr --sysconfdir=/etc --libdir=/usr/lib/aarch64-linux-gnu \
	CFLAGS='-O2 -DIPC_DEVICE_NAME="\"herolte\""'
make -s -j"$(nproc)"
make -s install DESTDIR=/build/out
make -s install   # samsungipcd builds against it below
cd /build/samsungipcd
make -s clean
make -s CC="$CC"
make -s install PREFIX=/usr DESTDIR=/build/out

cd /build
apt-get update -q
apt-get source -q modemmanager >/dev/null
mm_dir=$(ls -d /build/modemmanager-*/ | head -1)
mm_ver=$(dpkg-parsechangelog -l "$mm_dir/debian/changelog" -S Version)
upstream=${mm_ver%%-*}
patch_file=/build/0100-plugins-add-samsungipcd-mm-$upstream.patch
if [ ! -f "$patch_file" ]; then
	echo "error: no plugin patch for modemmanager $upstream (have: $(ls /build/*.patch))" >&2
	exit 1
fi
cd "$mm_dir"
patch -p1 -s < "$patch_file"
meson setup b --prefix=/usr --libdir=lib/aarch64-linux-gnu -Dbuiltin_plugins=false \
	-Dsystemdsystemunitdir=no -Dintrospection=false -Dvapi=false -Dgtk_doc=false \
	-Dbash_completion=false -Dtests=false >/dev/null
ninja -C b src/plugins/libmm-plugin-samsungipcd.so
install -m 755 b/src/plugins/libmm-plugin-samsungipcd.so /build/out/
echo "$mm_ver" > /build/out/MM_VERSION
E

echo "==> collecting into $OUT"
rm -rf "$OUT"
mkdir -p "$OUT"
sudo install -m 755 "$B/build/out/usr/sbin/samsungipcd" "$OUT/samsungipcd"
sudo install -m 755 "$B/build/out/usr/lib/aarch64-linux-gnu/libsamsung-ipc.so.0.0.0" "$OUT/"
sudo install -m 755 "$B/build/out/libmm-plugin-samsungipcd.so" "$OUT/"
sudo install -m 644 "$B/build/out/MM_VERSION" "$OUT/"
sudo chown -R "$(id -u):$(id -g)" "$OUT"
echo "libsamsung-ipc $(git -C "$ROOT/libsamsung-ipc" rev-parse --short HEAD)," \
	"samsungipcd $(git -C "$ROOT/samsungipcd" rev-parse --short HEAD)," \
	"modemmanager $(cat "$OUT/MM_VERSION")" > "$OUT/SOURCES"
ls -l "$OUT"
cat "$OUT/SOURCES"

#!/usr/bin/env bash
# ============================================================================
# build-os.sh - build a flashable piOS image (Raspberry Pi OS Lite + piOS)
#
#   sudo ./build-os.sh                  # downloads Raspberry Pi OS Lite (arm64) itself
#   sudo ./build-os.sh URL_OR_FILE      # or use a specific image
#   ./build-os.sh --inject ROOT BOOT    # just copy piOS into mounted folders (testing)
#
# Output: piOS.img.xz  (flash it with Raspberry Pi Imager -> "Use custom")
# Needs: Linux x86_64 or arm64 with root, loop devices, ~12 GB free.
# On GitHub Actions this all happens for you - see .github/workflows/build.yml
# ============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CUSTOM="$HERE/custom.sh"
DEFAULT_URL="https://downloads.raspberrypi.com/raspios_lite_arm64_latest"
GROW_MB=1500

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- inject ----
inject_piOS() {
  local root="$1" boot="$2" block cfg
  [ -f "$CUSTOM" ] || die "custom.sh must sit next to build-os.sh"

  install -d "$root/opt/piOS" "$root/var/lib/piOS" "$root/etc/systemd/system/multi-user.target.wants"

  # the app itself = the Python payload inside custom.sh
  sed '1,/^__PIOS_PAYLOAD__$/d' "$CUSTOM" | tr -d '\r' > "$root/opt/piOS/piOS.py"
  [ -s "$root/opt/piOS/piOS.py" ] || die "could not extract piOS.py from custom.sh"

  cat > "$root/etc/piOS.conf" <<'EOF'
# piOS settings. Taps in the wrong place? Change the swap/invert values.
TOUCH_ARGS="--swap-xy 1 --invert-x 0 --invert-y 1"
EOF

  cat > "$root/opt/piOS/run.sh" <<'EOF'
#!/bin/sh
# wait for the SPI display, then run piOS
. /etc/piOS.conf
i=0
while [ ! -e /dev/fb1 ] && [ "$i" -lt 40 ]; do sleep 1; i=$((i + 1)); done
if [ ! -e /dev/fb1 ]; then
  echo "piOS: /dev/fb1 never appeared - the SPI display driver did not load" >&2
  sleep 30
  exit 1
fi
export PIOS_HOME=/var/lib/piOS
exec /usr/bin/python3 /opt/piOS/piOS.py $TOUCH_ARGS
EOF
  chmod 755 "$root/opt/piOS/run.sh"

  cat > "$root/etc/systemd/system/piOS.service" <<'EOF'
[Unit]
Description=piOS touch home screen
After=local-fs.target bluetooth.service
Wants=bluetooth.service

[Service]
ExecStart=/opt/piOS/run.sh
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  ln -sf /etc/systemd/system/piOS.service "$root/etc/systemd/system/multi-user.target.wants/piOS.service"

  # keep ModemManager from grabbing the phone modem's serial ports
  ln -sf /dev/null "$root/etc/systemd/system/ModemManager.service"

  # display + touch overlay, using whichever one this kernel ships
  cfg="$boot/config.txt"
  [ -f "$cfg" ] || { warn "no config.txt on the boot partition; creating one"; : > "$cfg"; }
  if [ -d "$boot/overlays" ] && [ ! -f "$boot/overlays/waveshare35a.dtbo" ]; then
    if [ -f "$boot/overlays/piscreen.dtbo" ] && [ -f "$boot/overlays/ads7846.dtbo" ]; then
      warn "no waveshare35a overlay in this OS; using piscreen + ads7846 instead"
      block=$'dtparam=spi=on\ndtoverlay=piscreen,speed=24000000,rotate=90\ndtoverlay=ads7846,cs=1,penirq=17,speed=1000000,pmax=255,xohms=60'
    else
      warn "NO SPI display overlay in this OS image - the 3.5in screen may stay blank."
      block=$'dtparam=spi=on\ndtoverlay=waveshare35a,rotate=90,speed=24000000,fps=30'
    fi
  else
    block=$'dtparam=spi=on\ndtoverlay=waveshare35a,rotate=90,speed=24000000,fps=30'
  fi
  sed -i '/# piOS BEGIN/,/# piOS END/d' "$cfg"
  printf '\n# piOS BEGIN\n%s\n# piOS END\n' "$block" >> "$cfg"
  say "piOS installed into the image"
}

if [ "${1:-}" = "--inject" ]; then
  [ $# -eq 3 ] || die "usage: $0 --inject ROOT_DIR BOOT_DIR"
  inject_piOS "$2" "$3"
  exit 0
fi

# ----------------------------------------------------------------- build ----
[ "$(id -u)" -eq 0 ] || die "run with sudo (it loop-mounts and chroots into the image)"
for t in losetup mount umount parted e2fsck resize2fs xz curl chroot; do
  command -v "$t" >/dev/null || die "missing tool: $t"
done

SRC="${1:-$DEFAULT_URL}"
WORK="$(mktemp -d)"; IMG="$WORK/piOS.img"; MNT="$WORK/mnt"; LOOP=""
mkdir -p "$MNT"
cleanup() {
  set +e
  for m in dev/pts dev proc sys boot/firmware; do mountpoint -q "$MNT/$m" && umount -l "$MNT/$m"; done
  mountpoint -q "$MNT" && umount "$MNT"
  [ -n "$LOOP" ] && losetup -d "$LOOP"
}
trap cleanup EXIT

case "$SRC" in
  http://*|https://*)
    say "downloading Raspberry Pi OS Lite (arm64)"
    curl -L --fail --retry 3 -o "$WORK/base" "$SRC" ;;
  *) [ -f "$SRC" ] || die "no such file: $SRC"; cp "$SRC" "$WORK/base" ;;
esac

say "unpacking"
if xz -t "$WORK/base" 2>/dev/null; then xz -dc "$WORK/base" > "$IMG"
elif unzip -tq "$WORK/base" >/dev/null 2>&1; then unzip -p "$WORK/base" > "$IMG"
else mv "$WORK/base" "$IMG"; fi
rm -f "$WORK/base"

say "making room for the extra software (+${GROW_MB} MB)"
truncate -s "+${GROW_MB}M" "$IMG"
parted -s "$IMG" resizepart 2 100%
LOOP="$(losetup -Pf --show "$IMG")"; sleep 1
ROOTDEV="${LOOP}p2"; BOOTDEV="${LOOP}p1"
[ -b "$ROOTDEV" ] || die "partition devices did not appear (loop devices unavailable?)"
e2fsck -fy "$ROOTDEV" || [ $? -le 1 ]
resize2fs "$ROOTDEV"

mount "$ROOTDEV" "$MNT"
mkdir -p "$MNT/boot/firmware"
mount "$BOOTDEV" "$MNT/boot/firmware"

say "installing Python, pygame and Bluetooth tools inside the image"
if [ "$(uname -m)" != "aarch64" ]; then
  command -v qemu-aarch64-static >/dev/null || die "need qemu-user-static to run the arm64 image on this machine"
  cp "$(command -v qemu-aarch64-static)" "$MNT/usr/bin/"
fi
mount --bind /dev "$MNT/dev"; mount --bind /dev/pts "$MNT/dev/pts"
mount -t proc proc "$MNT/proc"; mount -t sysfs sys "$MNT/sys"
[ -e "$MNT/etc/resolv.conf" ] && mv "$MNT/etc/resolv.conf" "$MNT/etc/resolv.conf.piOSbak"
cp /etc/resolv.conf "$MNT/etc/resolv.conf"
chroot "$MNT" /usr/bin/env DEBIAN_FRONTEND=noninteractive sh -c \
  'apt-get update && apt-get install -y --no-install-recommends python3-pygame fonts-dejavu-core fontconfig bluez && apt-get clean && rm -rf /var/lib/apt/lists/*'
rm -f "$MNT/etc/resolv.conf"
[ -e "$MNT/etc/resolv.conf.piOSbak" ] && mv "$MNT/etc/resolv.conf.piOSbak" "$MNT/etc/resolv.conf"
rm -f "$MNT/usr/bin/qemu-aarch64-static"

inject_piOS "$MNT" "$MNT/boot/firmware"
sync
cleanup; LOOP=""; trap - EXIT

say "compressing (takes a few minutes)"
xz -T0 -6 -f "$IMG"
mv "$IMG.xz" "$HERE/piOS.img.xz" 2>/dev/null || mv "$IMG.xz" ./piOS.img.xz
rm -rf "$WORK"
say "done: piOS.img.xz  -> flash with Raspberry Pi Imager (Choose OS -> Use custom)"

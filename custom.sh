#!/bin/sh
# ============================================================================
# piOS for Recalbox - touch home screen + App Store for the Waveshare 3.5" SPI
# display (480x320, XPT2046 touch) on a Raspberry Pi.
#
# ONE FILE, NO COMMANDS:
#   1. Copy this file to the Recalbox share:   \\RECALBOX\share\system\custom.sh
#      (or  /recalbox/share/system/custom.sh  on the SD card's SHARE partition)
#   2. Reboot the Pi.
#
# First boot: it enables SPI + the display overlay in /boot/recalbox-user-config.txt
# and reboots once by itself. Every boot after that it starts piOS on the SPI screen.
#
# Logs:   /recalbox/share/system/piOS/piOS.log
# Touch:  edit /recalbox/share/system/piOS/touch.conf if taps are mirrored/rotated.
# Phone:  plug in a USB 4G modem (SIM7600, Quectel EC25, ...) - it is found by itself.
#         A UART modem: put its port (e.g. /dev/ttyAMA0) in piOS/modem.conf.
#         No hardware yet? Add  --fake-modem  to TOUCH_ARGS in touch.conf to try the UI.
# Boot:   starts by itself on every boot - nothing to turn on. To stop it:
#         sh /recalbox/share/system/custom.sh stop     (delete custom.sh to remove it)
# Names:  piOS/contacts.json  like  {"Mom": "+15551234567"}
# Note:   edit this file with a Unix-aware editor (not Windows Notepad) so the
#         line endings stay LF.
# ============================================================================

HOME_DIR=/recalbox/share/system/piOS
SELF="$0"
[ -r "$SELF" ] || SELF=/recalbox/share/system/custom.sh
LOG="$HOME_DIR/piOS.log"
CFG=/boot/recalbox-user-config.txt

start() {
  mkdir -p "$HOME_DIR"
  rm -f "$HOME_DIR/.stop"
  # keep the log from growing forever
  if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 200000 ]; then : > "$LOG"; fi
  # make sure the Bluetooth radio is not blocked (piOS powers it on itself)
  rfkill unblock bluetooth > /dev/null 2>&1

  # unpack the Python app that is appended to the end of this file
  sed '1,/^__PIOS_PAYLOAD__$/d' "$SELF" | tr -d '\r' > "$HOME_DIR/piOS.py"

  [ -f "$HOME_DIR/touch.conf" ] || \
    echo 'TOUCH_ARGS="--swap-xy 1 --invert-x 0 --invert-y 1"' > "$HOME_DIR/touch.conf"
  . "$HOME_DIR/touch.conf"

  # one-time: enable SPI + Waveshare 3.5" overlay, then reboot once
  if ! grep -q "piOS BEGIN" "$CFG" 2>/dev/null && [ ! -f "$HOME_DIR/.overlay_tried" ]; then
    touch "$HOME_DIR/.overlay_tried"
    mount -o remount,rw /boot >> "$LOG" 2>&1
    {
      echo "# piOS BEGIN"
      echo "dtparam=spi=on"
      echo "dtoverlay=waveshare35a,rotate=90,speed=24000000,fps=30"
      echo "# piOS END"
    } >> "$CFG" 2>> "$LOG"
    sync
    mount -o remount,ro /boot >> "$LOG" 2>&1
    if grep -q "piOS BEGIN" "$CFG" 2>/dev/null; then
      echo "$(date) overlay added, rebooting once" >> "$LOG"
      reboot
      exit 0
    fi
    echo "$(date) could not write $CFG" >> "$LOG"
  fi

  # run in the background so boot is never blocked
  (
    i=0
    while [ $i -lt 40 ] && [ ! -e /dev/fb1 ]; do sleep 1; i=$((i + 1)); done
    if [ ! -e /dev/fb1 ]; then
      echo "$(date) /dev/fb1 missing: display driver not loaded (see README notes)" >> "$LOG"
      exit 1
    fi
    tries=0
    while [ ! -f "$HOME_DIR/.stop" ]; do
      t0=$(date +%s)
      python3 "$HOME_DIR/piOS.py" $TOUCH_ARGS >> "$LOG" 2>&1
      t1=$(date +%s)
      if [ $((t1 - t0)) -lt 10 ]; then tries=$((tries + 1)); else tries=0; fi
      if [ $tries -ge 5 ]; then sleep 30; else sleep 2; fi
    done
  ) &
}

stop() {
  touch "$HOME_DIR/.stop" 2>/dev/null
  pkill -f "$HOME_DIR/piOS.py" 2>/dev/null
}

case "$1" in
  stop) stop ;;
  *)    start ;;
esac
exit 0
__PIOS_PAYLOAD__
#!/usr/bin/env python3
"""piOS - iOS-style touch UI + App Store for a 480x320 SPI display."""
import datetime
import json
import math
import mmap
import os
import random
import re
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
import fcntl
import glob
import queue
import select
import termios
import tty

if "--window" not in sys.argv:
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
os.environ.setdefault("SDL_AUDIODRIVER", "dummy")

import pygame

W, H = 480, 320
STATUS_H = 22
HOME_BAR_H = 16
HOME = os.environ.get("PIOS_HOME", "/recalbox/share/system/piOS")
STATE_FILE = os.path.join(HOME, "state.json")
BROWSERS = ["chromium", "chromium-browser", "firefox", "netsurf-fb", "netsurf", "midori", "epiphany"]

# ------------------------------------------------------------- state ------


def load_state():
    try:
        with open(STATE_FILE) as f:
            st = json.load(f)
        st.setdefault("installed", [])
        return st
    except Exception:
        return {"installed": []}


def save_state(st):
    try:
        os.makedirs(HOME, exist_ok=True)
        with open(STATE_FILE, "w") as f:
            json.dump(st, f)
    except Exception as e:
        print("could not save state:", e, file=sys.stderr)


# ------------------------------------------------------------- touch ------


class Touch:
    """Reads the XPT2046/ADS7846 touchscreen straight from /dev/input (no deps)."""
    EVFMT = "llHHi"

    def __init__(self, swap_xy, inv_x, inv_y, device=None):
        self.events, self.lock = [], threading.Lock()
        self.swap, self.inv_x, self.inv_y = swap_xy, inv_x, inv_y
        self.ax = (0, 4095)
        self.ay = (0, 4095)
        self.raw, self.ok, self.cal = (0, 0), False, load_cal()
        path = device or self.find()
        if not path:
            print("no touchscreen device found", file=sys.stderr)
            return
        try:
            self.fd = os.open(path, os.O_RDONLY)
        except OSError as e:
            print("cannot open", path, e, file=sys.stderr)
            return
        self.ax = self.absinfo(0)
        self.ay = self.absinfo(1)
        print("touch:", path, self.ax, self.ay, file=sys.stderr)
        threading.Thread(target=self.loop, daemon=True).start()
        self.ok = True

    @staticmethod
    def find():
        try:
            txt = open("/proc/bus/input/devices").read()
        except Exception:
            return None
        for block in txt.split("\n\n"):
            m = re.search(r'Name="([^"]*)"', block)
            h = re.search(r"event(\d+)", block)
            if m and h and any(k in m.group(1).lower() for k in
                               ("ads7846", "xpt2046", "tsc2046", "touchscreen", "touch screen")):
                return "/dev/input/event" + h.group(1)
        return None

    def absinfo(self, axis):
        try:
            req = (2 << 30) | (24 << 16) | (ord("E") << 8) | (0x40 + axis)
            buf = bytearray(24)
            fcntl.ioctl(self.fd, req, buf, True)
            _, lo, hi = struct.unpack_from("3i", buf, 0)
            if hi > lo:
                return (lo, hi)
        except Exception:
            pass
        return (0, 4095)

    def scale(self, rx, ry):
        if self.cal:
            return apply_cal(self.cal, rx, ry)
        fx = (rx - self.ax[0]) / float(max(1, self.ax[1] - self.ax[0]))
        fy = (ry - self.ay[0]) / float(max(1, self.ay[1] - self.ay[0]))
        if self.swap:
            fx, fy = fy, fx
        if self.inv_x:
            fx = 1 - fx
        if self.inv_y:
            fy = 1 - fy
        return int(min(max(fx, 0), 1) * (W - 1)), int(min(max(fy, 0), 1) * (H - 1))

    def loop(self):
        size = struct.calcsize(self.EVFMT)
        rx = ry = 0
        down = False
        try:
            while True:
                data = os.read(self.fd, size * 32)
                for off in range(0, len(data) - size + 1, size):
                    _, _, t, c, v = struct.unpack_from(self.EVFMT, data, off)
                    if t == 3:
                        if c == 0:
                            rx = v
                            self.raw = (rx, ry)
                        elif c == 1:
                            ry = v
                            self.raw = (rx, ry)
                    elif t == 1 and c == 0x14A:
                        down = bool(v)
                        x, y = self.scale(rx, ry)
                        self.push("down" if down else "up", x, y)
                    elif t == 0 and down:
                        x, y = self.scale(rx, ry)
                        self.push("move", x, y)
        except Exception as e:
            print("touch loop ended:", e, file=sys.stderr)

    def push(self, kind, x, y):
        with self.lock:
            self.events.append((kind, x, y))

    def poll(self):
        with self.lock:
            out, self.events = self.events, []
        return out


# --------------------------------------------------------- calibration ----
# Four taps (left, right, top, bottom) work out the touch axes for any panel
# orientation, so nothing has to be guessed or configured by hand.

CAL_M = 40
CAL_FILE = "calibration.json"


def cal_points():
    return [(CAL_M, H // 2), (W - CAL_M, H // 2), (W // 2, CAL_M), (W // 2, H - CAL_M)]


def fit_cal(left, right, top, bottom):
    """Four raw samples -> {"swap","x","y"} or None if the taps do not make sense."""
    dx = (right[0] - left[0], right[1] - left[1])
    swap = abs(dx[1]) > abs(dx[0])
    ui, vi = (1, 0) if swap else (0, 1)
    x1, x2 = left[ui], right[ui]
    y1, y2 = top[vi], bottom[vi]
    if abs(x2 - x1) < 600 or abs(y2 - y1) < 600:
        return None
    # the x taps must barely move the other axis, and the y taps likewise
    if abs(right[vi] - left[vi]) > 0.4 * abs(x2 - x1) or abs(bottom[ui] - top[ui]) > 0.4 * abs(y2 - y1):
        return None
    return {"swap": swap, "x": [x1, x2], "y": [y1, y2]}


def apply_cal(cal, rx, ry):
    u, v = (ry, rx) if cal["swap"] else (rx, ry)
    x1, x2 = cal["x"]
    y1, y2 = cal["y"]
    sx = CAL_M + (u - x1) * (W - 2 * CAL_M) / float(x2 - x1)
    sy = CAL_M + (v - y1) * (H - 2 * CAL_M) / float(y2 - y1)
    return int(min(max(sx, 0), W - 1)), int(min(max(sy, 0), H - 1))


def load_cal():
    try:
        with open(os.path.join(HOME, CAL_FILE)) as f:
            c = json.load(f)
        if len(c["x"]) == 2 and len(c["y"]) == 2 and c["x"][0] != c["x"][1] and c["y"][0] != c["y"][1]:
            return {"swap": bool(c["swap"]), "x": [float(v) for v in c["x"]], "y": [float(v) for v in c["y"]]}
    except Exception:
        pass
    return None


def save_cal(cal):
    try:
        os.makedirs(HOME, exist_ok=True)
        with open(os.path.join(HOME, CAL_FILE), "w") as f:
            json.dump(cal, f)
    except Exception as e:
        print("could not save calibration:", e, file=sys.stderr)


def run_calibration(screen, fb, touch):
    """Full-screen tap-the-cross routine. Returns the calibration, or None if nobody tapped."""
    pts = cal_points()
    msg = ""
    for attempt in range(6):
        raws = []
        for i, (cx, cy) in enumerate(pts):
            screen.fill((12, 14, 20))
            text(screen, "Touch the cross  (%d/4)" % (i + 1), F["med"], WHITE, (W // 2, 120), "center")
            if msg:
                text(screen, msg, F["label"], (255, 200, 90), (W // 2, 150), "center")
            pygame.draw.line(screen, WHITE, (cx - 16, cy), (cx + 16, cy), 2)
            pygame.draw.line(screen, WHITE, (cx, cy - 16), (cx, cy + 16), 2)
            pygame.draw.circle(screen, (255, 59, 48), (cx, cy), 4)
            fb.show(screen)
            touch.poll()
            got, t0 = None, time.time()
            while got is None:
                for kind, x, y in touch.poll():
                    if kind == "up":
                        got = touch.raw
                if got is None:
                    if time.time() - t0 > 120:
                        return None
                    time.sleep(0.03)
            raws.append(got)
            time.sleep(0.5)
        cal = fit_cal(*raws)
        if cal:
            save_cal(cal)
            screen.fill((12, 14, 20))
            text(screen, "Touch calibrated", F["med"], (52, 199, 89), (W // 2, H // 2), "center")
            fb.show(screen)
            time.sleep(1.0)
            return cal
        msg = "That did not look right - try again"
    return None


# ----------------------------------------------------------- framebuffer --


class FB:
    """Writes to the SPI framebuffer, only touching bands that changed.
    Works with 16-bit (RGB565) and 32-bit (XRGB8888) framebuffers and any row stride."""
    BAND = 16

    def __init__(self, path):
        self.f = open(path, "r+b", buffering=0)
        sysd = "/sys/class/graphics/%s/" % os.path.basename(path)

        def rd(name, default):
            try:
                with open(sysd + name) as fh:
                    return fh.read().strip()
            except Exception:
                return default

        self.bpp = int(os.environ.get("PIOS_FB_BPP") or rd("bits_per_pixel", "16"))
        vw, vh = [int(v) for v in rd("virtual_size", "%d,%d" % (W, H)).split(",")]
        self.bytes = self.bpp // 8
        self.stride = int(rd("stride", str(vw * self.bytes)))
        self.rows = min(H, vh)
        self.rowlen = min(W, vw) * self.bytes
        self.mm = mmap.mmap(self.f.fileno(), self.stride * vh)
        self.prev = None
        print("framebuffer %s: %dx%d %dbpp stride %d" % (path, vw, vh, self.bpp, self.stride), file=sys.stderr)

    def show(self, surf):
        raw = bytes(surf.get_buffer().raw)
        pitch, full = surf.get_pitch(), W * self.bytes
        if pitch != full:
            raw = b"".join(raw[y * pitch:y * pitch + full] for y in range(H))
        for y0 in range(0, self.rows, self.BAND):
            y1 = min(y0 + self.BAND, self.rows)
            if self.prev is None or raw[y0 * full:y1 * full] != self.prev[y0 * full:y1 * full]:
                for y in range(y0, y1):
                    o = y * self.stride
                    self.mm[o:o + self.rowlen] = raw[y * full:y * full + self.rowlen]
        self.prev = raw


def new_surface(bpp=16):
    if bpp == 32:
        return pygame.Surface((W, H), 0, 32, (0xFF0000, 0x00FF00, 0x0000FF, 0))
    return pygame.Surface((W, H), 0, 16, (0xF800, 0x07E0, 0x001F, 0))


# ----------------------------------------------------------- drawing ------

F = {}


def mkfont(size, bold=False):
    try:
        return pygame.font.SysFont("dejavusans,liberationsans,freesans,arial", size, bold=bold)
    except Exception:
        return pygame.font.Font(None, size + 6)


def init_fonts():
    F["status"] = mkfont(14, True)
    F["label"] = mkfont(12)
    F["small"] = mkfont(11)
    F["med"] = mkfont(20, True)
    F["title"] = mkfont(22, True)
    F["big"] = mkfont(64, True)
    F["calc"] = mkfont(34, True)
    F["key"] = mkfont(20, True)


def rrect(s, col, rect, rad, width=0):
    try:
        pygame.draw.rect(s, col, rect, width, border_radius=rad)
    except TypeError:
        pygame.draw.rect(s, col, rect, width)


def gradient(size, top, bottom):
    s = pygame.Surface(size)
    w, h = size
    for y in range(h):
        t = y / float(max(1, h - 1))
        c = tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3))
        pygame.draw.line(s, c, (0, y), (w, y))
    return s


def rounded_gradient(size, top, bottom, radius):
    g = gradient(size, top, bottom).convert_alpha()
    mask = pygame.Surface(size, pygame.SRCALPHA)
    rrect(mask, (255, 255, 255, 255), (0, 0, size[0], size[1]), radius)
    g.blit(mask, (0, 0), special_flags=pygame.BLEND_RGBA_MULT)
    return g


def text(s, t, f, color, pos, anchor="topleft"):
    img = f.render(t, True, color)
    r = img.get_rect(**{anchor: pos})
    s.blit(img, r)
    return r


def wrap(t, f, maxw):
    lines, cur = [], ""
    for w in t.split():
        cand = (cur + " " + w).strip()
        if f.size(cand)[0] <= maxw:
            cur = cand
        else:
            lines.append(cur)
            cur = w
    if cur:
        lines.append(cur)
    return lines


# ------------------------------------------------------------- icons ------

WHITE = (255, 255, 255)


def ic_clock(s, z):
    c = (z // 2, z // 2)
    r = int(z * 0.34)
    pygame.draw.circle(s, WHITE, c, r, max(2, z // 16))
    pygame.draw.line(s, WHITE, c, (c[0], c[1] - int(r * 0.7)), max(2, z // 18))
    pygame.draw.line(s, WHITE, c, (c[0] + int(r * 0.5), c[1]), max(2, z // 18))


def ic_calc(s, z):
    w = max(3, z // 14)
    q = z // 4
    pygame.draw.line(s, WHITE, (q, q + z // 8), (q + z // 4, q + z // 8), w)
    pygame.draw.line(s, WHITE, (q + z // 8, q), (q + z // 8, q + z // 4), w)
    pygame.draw.line(s, WHITE, (z // 2 + q // 2, q + z // 8), (z - q, q + z // 8), w)
    pygame.draw.line(s, WHITE, (q, z - q - z // 6), (q + z // 4, z - q - z // 6), w)
    pygame.draw.line(s, WHITE, (q, z - q), (q + z // 4, z - q), w)
    pygame.draw.line(s, WHITE, (z // 2 + q // 2, z - q - z // 12), (z - q, z - q - z // 12), w)


def ic_doodle(s, z):
    pts = [(0.2, 0.7), (0.35, 0.35), (0.5, 0.65), (0.65, 0.3), (0.8, 0.6)]
    pygame.draw.lines(s, WHITE, False, [(int(x * z), int(y * z)) for x, y in pts], max(3, z // 12))


def ic_settings(s, z):
    c = (z // 2, z // 2)
    r1, r2 = z * 0.26, z * 0.38
    for k in range(8):
        a = k * math.pi / 4
        pygame.draw.line(s, WHITE, (c[0] + r1 * math.cos(a), c[1] + r1 * math.sin(a)),
                         (c[0] + r2 * math.cos(a), c[1] + r2 * math.sin(a)), max(4, z // 9))
    pygame.draw.circle(s, WHITE, c, int(z * 0.28), max(3, z // 10))


def ic_store(s, z):
    body = pygame.Rect(int(z * 0.24), int(z * 0.4), int(z * 0.52), int(z * 0.38))
    rrect(s, WHITE, body, 4)
    pygame.draw.arc(s, WHITE, (int(z * 0.34), int(z * 0.2), int(z * 0.32), int(z * 0.36)),
                    0, math.pi, max(3, z // 14))


def ic_snake(s, z):
    pts = [(0.2, 0.75), (0.4, 0.75), (0.4, 0.5), (0.65, 0.5), (0.65, 0.28)]
    pygame.draw.lines(s, WHITE, False, [(int(x * z), int(y * z)) for x, y in pts], max(4, z // 7))
    pygame.draw.circle(s, (255, 70, 70), (int(0.65 * z), int(0.24 * z)), max(3, z // 12))


def ic_pong(s, z):
    pygame.draw.rect(s, WHITE, (int(z * 0.15), int(z * 0.3), max(3, z // 12), int(z * 0.35)))
    pygame.draw.rect(s, WHITE, (int(z * 0.85) - max(3, z // 12), int(z * 0.4), max(3, z // 12), int(z * 0.35)))
    pygame.draw.circle(s, WHITE, (int(z * 0.5), int(z * 0.5)), max(3, z // 12))


def ic_blocks(s, z):
    b = z // 4
    x0, y0 = z // 2 - b, z // 2 - b
    cols = [(90, 170, 60), (90, 170, 60), (134, 96, 67), (125, 125, 125)]
    for i, c in enumerate(cols):
        r = pygame.Rect(x0 + (i % 2) * b, y0 + (i // 2) * b, b, b)
        pygame.draw.rect(s, c, r)
        pygame.draw.rect(s, (0, 0, 0), r, 1)


def ic_play(s, z):
    pygame.draw.polygon(s, WHITE, [(int(z * 0.36), int(z * 0.26)), (int(z * 0.36), int(z * 0.74)),
                                   (int(z * 0.74), int(z * 0.5))])


def ic_search(s, z):
    pygame.draw.circle(s, WHITE, (int(z * 0.44), int(z * 0.44)), int(z * 0.22), max(3, z // 12))
    pygame.draw.line(s, WHITE, (int(z * 0.6), int(z * 0.6)), (int(z * 0.78), int(z * 0.78)), max(4, z // 9))


def ic_phone(s, z):
    c = (int(z * 0.55), int(z * 0.45))
    r = int(z * 0.3)
    pygame.draw.arc(s, WHITE, (c[0] - r, c[1] - r, 2 * r, 2 * r), math.pi, 1.5 * math.pi, max(4, z // 7))
    pygame.draw.circle(s, WHITE, (c[0] - r, c[1]), max(4, z // 9))
    pygame.draw.circle(s, WHITE, (c[0], c[1] + r), max(4, z // 9))


def ic_msg(s, z):
    rrect(s, WHITE, (int(z * 0.2), int(z * 0.25), int(z * 0.6), int(z * 0.42)), z // 8)
    pygame.draw.polygon(s, WHITE, [(int(z * 0.3), int(z * 0.6)), (int(z * 0.3), int(z * 0.8)),
                                   (int(z * 0.5), int(z * 0.62))])


def ic_bt(s, z):
    pts = [(0.3, 0.35), (0.7, 0.65), (0.5, 0.82), (0.5, 0.18), (0.7, 0.35), (0.3, 0.65)]
    pygame.draw.lines(s, WHITE, False, [(int(x * z), int(y * z)) for x, y in pts], max(3, z // 11))


ICONS = {
    "store": ((10, 132, 255), (0, 90, 220), ic_store),
    "phone": ((80, 215, 100), (30, 160, 60), ic_phone),
    "bluetooth": ((40, 120, 235), (10, 70, 190), ic_bt),
    "messages": ((90, 220, 120), (20, 170, 70), ic_msg),
    "clock": ((60, 60, 70), (15, 15, 20), ic_clock),
    "calc": ((255, 159, 10), (230, 110, 0), ic_calc),
    "doodle": ((255, 214, 10), (240, 170, 0), ic_doodle),
    "settings": ((150, 150, 158), (90, 90, 98), ic_settings),
    "snake": ((80, 200, 90), (20, 130, 50), ic_snake),
    "pong": ((50, 50, 60), (10, 10, 15), ic_pong),
    "blocks": ((120, 200, 255), (70, 150, 220), ic_blocks),
    "youtube": ((240, 80, 70), (180, 25, 25), ic_play),
    "google": ((70, 135, 245), (30, 90, 200), ic_search),
}
NAMES = {"bluetooth": "Bluetooth", "phone": "Phone", "messages": "Messages", "store": "App Store", "clock": "Clock", "calc": "Calculator", "doodle": "Doodle",
         "settings": "Settings", "snake": "Snake", "pong": "Pong", "blocks": "Blockcraft",
         "youtube": "YouTube", "google": "Google"}

# -------------------------------------------------------------- apps ------


class App:
    id = "app"
    needs_tick = False
    live = False
    light = False   # light background -> dark status bar text
    shell = None

    def draw(self, s):
        pass

    def tap(self, x, y):
        pass

    def touch(self, kind, x, y):
        if kind == "up":
            self.tap(x, y)

    def update(self, dt):
        pass


class ClockApp(App):
    id = "clock"
    needs_tick = True

    def draw(self, s):
        s.fill((0, 0, 0))
        now = datetime.datetime.now()
        text(s, now.strftime("%H:%M"), F["big"], WHITE, (W // 2, 120), "center")
        text(s, now.strftime(":%S"), F["med"], (255, 149, 0), (W // 2, 175), "center")
        text(s, now.strftime("%A, %B %d"), F["med"], (170, 170, 175), (W // 2, 225), "center")


class CalcApp(App):
    id = "calc"
    KEYS = ["C", "+/-", "%", "/", "7", "8", "9", "x", "4", "5", "6", "-",
            "1", "2", "3", "+", "0", ".", "<", "="]
    OPS = set("/x-+=")
    GREY = set(["C", "+/-", "%", "<"])

    def __init__(self):
        self.reset()

    def reset(self):
        self.cur, self.acc, self.op, self.fresh = "0", None, None, True

    def val(self):
        try:
            return float(self.cur)
        except ValueError:
            return 0.0

    @staticmethod
    def fmt(v):
        return str(int(v)) if v == int(v) and abs(v) < 1e12 else ("%.8g" % v)

    def apply(self):
        if self.op is None or self.acc is None:
            return
        a, b = self.acc, self.val()
        try:
            r = {"+": a + b, "-": a - b, "x": a * b, "/": a / b}[self.op]
            self.cur = self.fmt(r)
        except ZeroDivisionError:
            self.cur = "Error"

    def rect(self, i):
        top, gap = STATUS_H + 52, 8
        bw = (W - 20 - 3 * gap) // 4
        bh = (H - top - HOME_BAR_H - 6) // 5
        r, c = divmod(i, 4)
        return pygame.Rect(10 + c * (bw + gap), top + r * bh, bw, bh - 4)

    def draw(self, s):
        s.fill((0, 0, 0))
        text(s, self.cur[-14:], F["calc"], WHITE, (W - 14, STATUS_H + 26), "midright")
        for i, k in enumerate(self.KEYS):
            r = self.rect(i)
            col = (255, 159, 10) if k in self.OPS else ((165, 165, 165) if k in self.GREY else (51, 51, 51))
            rrect(s, col, r, r.height // 2)
            text(s, k, F["key"], (0, 0, 0) if k in self.GREY else WHITE, r.center, "center")

    def tap(self, x, y):
        for i, k in enumerate(self.KEYS):
            if not self.rect(i).collidepoint(x, y):
                continue
            if self.cur == "Error" and k != "C":
                return
            if k.isdigit():
                self.cur = k if (self.fresh or self.cur == "0") else self.cur + k
                self.fresh = False
            elif k == ".":
                if self.fresh:
                    self.cur, self.fresh = "0.", False
                elif "." not in self.cur:
                    self.cur += "."
            elif k == "C":
                self.reset()
            elif k == "<":
                self.cur = self.cur[:-1] or "0"
            elif k == "+/-":
                self.cur = self.fmt(-self.val())
            elif k == "%":
                self.cur = self.fmt(self.val() / 100)
            elif k == "=":
                self.apply()
                self.acc, self.op, self.fresh = None, None, True
            else:
                if self.op and not self.fresh:
                    self.apply()
                self.acc, self.op, self.fresh = self.val(), k, True
            return


def sysinfo():
    try:
        sk = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sk.connect(("10.255.255.255", 1))
        ip = sk.getsockname()[0]
        sk.close()
    except Exception:
        ip = "not connected"
    try:
        temp = "%.1f C" % (int(open("/sys/class/thermal/thermal_zone0/temp").read()) / 1000.0)
    except Exception:
        temp = "n/a"
    try:
        mem = {}
        for line in open("/proc/meminfo"):
            k, v = line.split(":")
            mem[k] = int(v.split()[0])
        mem_s = "%d / %d MB" % ((mem["MemTotal"] - mem["MemAvailable"]) // 1024, mem["MemTotal"] // 1024)
    except Exception:
        mem_s = "n/a"
    try:
        sec = int(float(open("/proc/uptime").read().split()[0]))
        up = "%dh %dm" % (sec // 3600, (sec % 3600) // 60)
    except Exception:
        up = "n/a"
    return [("Name", socket.gethostname()), ("IP address", ip), ("CPU temp", temp),
            ("Memory", mem_s), ("Uptime", up)]


def power(action):
    cmds = {"Restart": [["reboot"], ["shutdown", "-r", "now"]],
            "Shut Down": [["poweroff"], ["shutdown", "-h", "now"]]}[action]
    for c in cmds:
        try:
            subprocess.Popen(c)
            return
        except Exception:
            continue


class SettingsApp(App):
    id = "settings"
    needs_tick = True
    light = True

    def __init__(self):
        self.confirm = None
        self.btns = {}
        self.yes = self.no = pygame.Rect(0, 0, 0, 0)

    def draw(self, s):
        s.fill((242, 242, 247))
        text(s, "Settings", F["title"], (0, 0, 0), (16, STATUS_H + 6))
        y = STATUS_H + 44
        for k, v in sysinfo():
            rrect(s, WHITE, (12, y, W - 24, 32), 8)
            text(s, k, F["label"], (0, 0, 0), (24, y + 8))
            text(s, v, F["label"], (120, 120, 128), (W - 24, y + 8), "topright")
            y += 36
        for i, (label, col) in enumerate((("Restart", (255, 149, 0)), ("Shut Down", (255, 59, 48)), ("Calibrate", (10, 132, 255)))):
            r = pygame.Rect(12 + i * 152, H - HOME_BAR_H - 40, 144, 34)
            rrect(s, col, r, 10)
            text(s, label, F["label"], WHITE, r.center, "center")
            self.btns[label] = r
        if self.confirm:
            ov = pygame.Surface((W, H), pygame.SRCALPHA)
            ov.fill((0, 0, 0, 150))
            s.blit(ov, (0, 0))
            box = pygame.Rect(W // 2 - 130, H // 2 - 50, 260, 100)
            rrect(s, WHITE, box, 14)
            text(s, "%s now?" % self.confirm, F["med"], (0, 0, 0), (box.centerx, box.y + 22), "center")
            self.yes = pygame.Rect(box.x + 14, box.bottom - 40, 112, 30)
            self.no = pygame.Rect(box.right - 126, box.bottom - 40, 112, 30)
            rrect(s, (255, 59, 48), self.yes, 8)
            rrect(s, (200, 200, 205), self.no, 8)
            text(s, "Yes", F["label"], WHITE, self.yes.center, "center")
            text(s, "Cancel", F["label"], (0, 0, 0), self.no.center, "center")

    def tap(self, x, y):
        if self.confirm:
            if self.yes.collidepoint(x, y):
                power(self.confirm)
            if self.yes.collidepoint(x, y) or self.no.collidepoint(x, y):
                self.confirm = None
            return
        for label, r in self.btns.items():
            if r.collidepoint(x, y):
                if label == "Calibrate":
                    self.shell.want_cal = True
                else:
                    self.confirm = label


class DoodleApp(App):
    id = "doodle"
    light = True
    PAL = [(0, 0, 0), (255, 59, 48), (0, 122, 255), (52, 199, 89), (255, 149, 0)]
    BG = (255, 252, 235)

    def __init__(self):
        self.canvas = pygame.Surface((W, H))
        self.canvas.fill(self.BG)
        self.last = None
        self.color = self.PAL[0]

    def sw(self, i):
        return pygame.Rect(W - 28, STATUS_H + 8 + i * 28, 22, 22)

    def draw(self, s):
        s.blit(self.canvas, (0, 0))
        for i, c in enumerate(self.PAL):
            pygame.draw.ellipse(s, c, self.sw(i))
            if c == self.color:
                pygame.draw.ellipse(s, (120, 120, 120), self.sw(i), 2)
        r = self.sw(len(self.PAL))
        rrect(s, (220, 220, 220), r, 6)
        text(s, "C", F["label"], (0, 0, 0), r.center, "center")

    def touch(self, kind, x, y):
        if kind == "down" and x > W - 34:
            for i, c in enumerate(self.PAL):
                if self.sw(i).collidepoint(x, y):
                    self.color = c
            if self.sw(len(self.PAL)).collidepoint(x, y):
                self.canvas.fill(self.BG)
            return
        if y < STATUS_H or y > H - HOME_BAR_H or x > W - 34:
            self.last = None
            return
        if kind == "down":
            self.last = (x, y)
            pygame.draw.circle(self.canvas, self.color, (x, y), 2)
        elif kind == "move" and self.last:
            pygame.draw.line(self.canvas, self.color, self.last, (x, y), 4)
            self.last = (x, y)
        elif kind == "up":
            self.last = None


# ------------------------------------------------------------- games ------


class Snake(App):
    id = "snake"
    live = True
    CELL, COLS, ROWS, OY = 20, 24, 14, STATUS_H

    def __init__(self):
        self.org = None
        self.reset()

    def reset(self):
        self.body = [(6, 7), (5, 7), (4, 7)]
        self.dir = self.next = (1, 0)
        self.score, self.dead, self.acc = 0, False, 0.0
        self.place_food()

    def place_food(self):
        free = [(x, y) for x in range(self.COLS) for y in range(self.ROWS) if (x, y) not in self.body]
        self.food = random.choice(free) if free else (0, 0)

    def steer(self, d):
        if d != (-self.dir[0], -self.dir[1]):
            self.next = d

    def update(self, dt):
        if self.dead:
            return
        self.acc += min(dt, 0.2)
        iv = max(0.07, 0.15 - 0.003 * self.score)
        while self.acc >= iv and not self.dead:
            self.acc -= iv
            self.dir = self.next
            hx, hy = self.body[0]
            n = (hx + self.dir[0], hy + self.dir[1])
            if not (0 <= n[0] < self.COLS and 0 <= n[1] < self.ROWS) or n in self.body[:-1]:
                self.dead = True
                return
            self.body.insert(0, n)
            if n == self.food:
                self.score += 1
                self.place_food()
            else:
                self.body.pop()

    def touch(self, kind, x, y):
        if kind == "down":
            self.org = self.cur = (x, y)
            self.moved = False
        elif kind == "move" and self.org:
            dx, dy = x - self.cur[0], y - self.cur[1]
            if max(abs(dx), abs(dy)) >= 14:
                self.moved = True
                self.steer(((1 if dx > 0 else -1), 0) if abs(dx) > abs(dy) else (0, (1 if dy > 0 else -1)))
                self.cur = (x, y)
        elif kind == "up" and self.org:
            if self.dead:
                self.reset()
            elif not self.moved:
                hx, hy = self.body[0]
                dx = x - (hx * self.CELL + self.CELL // 2)
                dy = y - (self.OY + hy * self.CELL + self.CELL // 2)
                self.steer(((1 if dx > 0 else -1), 0) if abs(dx) > abs(dy) else (0, (1 if dy > 0 else -1)))
            self.org = None

    def draw(self, s):
        s.fill((18, 24, 18))
        c = self.CELL
        for i, (x, y) in enumerate(self.body):
            col = (120, 230, 120) if i == 0 else (60, 190, 80)
            rrect(s, col, (x * c + 1, self.OY + y * c + 1, c - 2, c - 2), 5)
        fx, fy = self.food
        pygame.draw.circle(s, (255, 70, 70), (fx * c + c // 2, self.OY + fy * c + c // 2), c // 2 - 2)
        text(s, "Score %d" % self.score, F["label"], (200, 200, 200), (W - 8, H - HOME_BAR_H - 2), "bottomright")
        if self.dead:
            text(s, "Game over", F["title"], WHITE, (W // 2, H // 2 - 12), "center")
            text(s, "tap to play again", F["label"], (200, 200, 200), (W // 2, H // 2 + 14), "center")


class Pong(App):
    id = "pong"
    live = True
    PH, PW, R = 56, 8, 5
    TOP, BOT = STATUS_H + 2, H - HOME_BAR_H - 2

    def __init__(self):
        mid = (self.TOP + self.BOT) / 2.0
        self.py = self.ay = self.target = mid
        self.ps = self.as_ = 0
        self.serve(1)

    def serve(self, d):
        ang = random.uniform(-0.5, 0.5)
        self.bx, self.by = W / 2.0, (self.TOP + self.BOT) / 2.0
        self.vx, self.vy = d * 210 * math.cos(ang), 210 * math.sin(ang)
        self.pause = 0.8

    def clampy(self, v):
        return max(self.TOP + self.PH / 2.0, min(self.BOT - self.PH / 2.0, v))

    def update(self, dt):
        dt = min(dt, 0.05)
        self.py = self.clampy(self.py + max(-420 * dt, min(420 * dt, self.target - self.py)))
        self.ay = self.clampy(self.ay + max(-150 * dt, min(150 * dt, self.by - self.ay)))
        if self.pause > 0:
            self.pause -= dt
            return
        self.bx += self.vx * dt
        self.by += self.vy * dt
        if self.by < self.TOP + self.R:
            self.by, self.vy = self.TOP + self.R, abs(self.vy)
        if self.by > self.BOT - self.R:
            self.by, self.vy = self.BOT - self.R, -abs(self.vy)
        lx, rx = 14 + self.PW, W - 14 - self.PW
        if self.vx < 0 and self.bx - self.R <= lx and self.bx > 14 and abs(self.by - self.py) <= self.PH / 2.0 + self.R:
            self.vx = min(440, abs(self.vx) * 1.06)
            self.vy += (self.by - self.py) * 5
        if self.vx > 0 and self.bx + self.R >= rx and self.bx < W - 14 and abs(self.by - self.ay) <= self.PH / 2.0 + self.R:
            self.vx = -min(440, abs(self.vx) * 1.06)
            self.vy += (self.by - self.ay) * 5
        self.vy = max(-300, min(300, self.vy))
        if self.bx < 0:
            self.as_ += 1
            self.serve(-1)
        elif self.bx > W:
            self.ps += 1
            self.serve(1)

    def touch(self, kind, x, y):
        if kind in ("down", "move"):
            self.target = y

    def draw(self, s):
        s.fill((10, 10, 14))
        for y in range(self.TOP, self.BOT, 16):
            pygame.draw.rect(s, (70, 70, 80), (W // 2 - 1, y, 3, 8))
        pygame.draw.rect(s, WHITE, (14, int(self.py - self.PH / 2), self.PW, self.PH))
        pygame.draw.rect(s, WHITE, (W - 14 - self.PW, int(self.ay - self.PH / 2), self.PW, self.PH))
        pygame.draw.rect(s, WHITE, (int(self.bx - self.R), int(self.by - self.R), self.R * 2, self.R * 2))
        text(s, str(self.ps), F["big"], (60, 60, 70), (W // 2 - 60, 110), "center")
        text(s, str(self.as_), F["big"], (60, 60, 70), (W // 2 + 60, 110), "center")


class Blocks(App):
    """Blockcraft: a small Minecraft-style block sandbox (original game)."""
    id = "blocks"
    BS, COLS, ROWS, OY = 16, 30, 15, 64
    TYPES = [("Grass", (90, 170, 60)), ("Dirt", (134, 96, 67)), ("Stone", (125, 125, 125)),
             ("Wood", (160, 110, 60)), ("Leaves", (50, 130, 50)), ("Sand", (220, 205, 140)),
             ("Water", (60, 110, 200))]

    def __init__(self):
        self.sel = 0
        self.gen()

    def gen(self):
        self.world = [[-1] * self.COLS for _ in range(self.ROWS)]
        h = 7
        for x in range(self.COLS):
            h = max(5, min(10, h + random.choice([-1, 0, 0, 1])))
            for y in range(h, self.ROWS):
                self.world[y][x] = 0 if y == h else (1 if y <= h + 3 else 2)
            if 2 < x < self.COLS - 3 and random.random() < 0.1:
                for t in range(1, 4):
                    self.world[h - t][x] = 3
                for dx in (-1, 0, 1):
                    for dy in (4, 5):
                        if self.world[h - dy][x + dx] == -1:
                            self.world[h - dy][x + dx] = 4

    def swatch(self, i):
        return pygame.Rect(8 + i * 44, STATUS_H + 4, 40, 30)

    def reset_rect(self):
        return pygame.Rect(W - 70, STATUS_H + 4, 62, 30)

    def draw(self, s):
        s.fill((40, 44, 56))
        pygame.draw.rect(s, (135, 195, 255), (0, self.OY, W, self.ROWS * self.BS))
        for y in range(self.ROWS):
            for x in range(self.COLS):
                t = self.world[y][x]
                if t >= 0:
                    r = pygame.Rect(x * self.BS, self.OY + y * self.BS, self.BS, self.BS)
                    pygame.draw.rect(s, self.TYPES[t][1], r)
                    pygame.draw.rect(s, (0, 0, 0), r, 1)
        for i, (n, c) in enumerate(self.TYPES):
            r = self.swatch(i)
            pygame.draw.rect(s, c, r)
            pygame.draw.rect(s, WHITE if i == self.sel else (0, 0, 0), r, 3 if i == self.sel else 1)
        r = self.reset_rect()
        rrect(s, (200, 70, 70), r, 6)
        text(s, "New", F["label"], WHITE, r.center, "center")
        text(s, "tap = place / break", F["small"], (180, 180, 190), (8, STATUS_H + 36))

    def tap(self, x, y):
        if y < self.OY:
            for i in range(len(self.TYPES)):
                if self.swatch(i).collidepoint(x, y):
                    self.sel = i
            if self.reset_rect().collidepoint(x, y):
                self.gen()
            return
        cx, cy = x // self.BS, (y - self.OY) // self.BS
        if 0 <= cx < self.COLS and 0 <= cy < self.ROWS:
            self.world[cy][cx] = -1 if self.world[cy][cx] >= 0 else self.sel


class WebApp(App):
    url, title, blurb = "", "", ""

    def __init__(self):
        self.msg = ""
        self.btn = pygame.Rect(W // 2 - 70, 210, 140, 40)

    @staticmethod
    def browser():
        for b in BROWSERS:
            p = shutil.which(b)
            if p:
                return p
        return None

    def draw(self, s):
        s.fill((24, 24, 30))
        text(s, self.title, F["title"], WHITE, (W // 2, STATUS_H + 36), "center")
        text(s, self.url, F["label"], (140, 160, 220), (W // 2, STATUS_H + 62), "center")
        y = STATUS_H + 92
        b = self.browser()
        note = ("Browser found: " + os.path.basename(b) + ". Opens on the main (HDMI) screen." if b else
                "No web browser is installed on this system, so this shortcut cannot open pages. "
                "Recalbox does not ship one.")
        for line in wrap(note, F["label"], W - 60):
            text(s, line, F["label"], (200, 200, 205), (W // 2, y), "center")
            y += 16
        rrect(s, (10, 132, 255) if b else (70, 70, 78), self.btn, 12)
        text(s, "Open", F["med"], WHITE, self.btn.center, "center")
        if self.msg:
            text(s, self.msg, F["label"], (255, 200, 90), (W // 2, 266), "center")

    def tap(self, x, y):
        if self.btn.collidepoint(x, y):
            b = self.browser()
            if not b:
                self.msg = "Nothing to launch."
                return
            try:
                subprocess.Popen([b, self.url])
                self.msg = "Launching..."
            except Exception as e:
                self.msg = "Failed: %s" % e


class YouTubeApp(WebApp):
    id, title, url = "youtube", "YouTube", "https://www.youtube.com"


class GoogleApp(WebApp):
    id, title, url = "google", "Google", "https://www.google.com"


# ===================================================== phone / modem ======
# Calling + texting through a cellular modem that speaks standard AT commands
# (SIM7600, Quectel EC25, SIM800, ...). Needs only the Python standard library.


def clean_num(n):
    return re.sub(r"[^0-9+*#]", "", n or "")[:32]


def numkey(n):
    d = re.sub(r"\D", "", n or "")
    return d[-10:] if d else (n or "")


def tfmt(ts):
    t = time.localtime(ts)
    if t[:3] == time.localtime()[:3]:
        return time.strftime("%H:%M", t)
    return time.strftime("%b %d", t)


def ellipsize(t, f, w):
    if f.size(t)[0] <= w:
        return t
    while len(t) > 1 and f.size(t + "..")[0] > w:
        t = t[:-1]
    return t + ".."


def wrap_text(t, f, maxw):
    out = []
    for para in t.split("\n"):
        cur = ""
        for word in para.split(" "):
            cand = word if not cur else cur + " " + word
            if f.size(cand)[0] <= maxw:
                cur = cand
                continue
            if cur:
                out.append(cur)
                cur = ""
            while len(word) > 1 and f.size(word)[0] > maxw:
                k = len(word)
                while k > 1 and f.size(word[:k])[0] > maxw:
                    k -= 1
                out.append(word[:k])
                word = word[k:]
            cur = word
        out.append(cur)
    return out


def badge(s, rect, n):
    if n <= 0:
        return
    c = (rect.right - 4, rect.y + 4)
    pygame.draw.circle(s, (255, 59, 48), c, 9)
    text(s, str(min(n, 99)), F["small"], WHITE, c, "center")


class PhoneStore:
    """Messages + call log, saved to phone.json. Names come from contacts.json."""

    def __init__(self, path):
        self.path = path
        self.lock = threading.RLock()
        self.msgs, self.calls, self.names = [], [], {}
        try:
            with open(path) as f:
                d = json.load(f)
            self.msgs = d.get("msgs", [])
            self.calls = d.get("calls", [])
        except Exception:
            pass
        self.nid = 1 + max([m.get("id", 0) for m in self.msgs] or [0])
        try:
            with open(os.path.join(os.path.dirname(path), "contacts.json")) as f:
                for name, num in json.load(f).items():
                    self.names[numkey(num)] = name
        except Exception:
            pass
        for m in self.msgs:  # was mid-send when power was lost
            if m.get("status") == "sending":
                m["status"] = "failed"

    def save(self):
        try:
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            tmp = self.path + ".tmp"
            with open(tmp, "w") as f:
                json.dump({"msgs": self.msgs, "calls": self.calls}, f)
            os.replace(tmp, self.path)
        except Exception as e:
            print("could not save phone data:", e, file=sys.stderr)

    def name(self, num):
        return self.names.get(numkey(num)) or num or "Unknown"

    def add_msg(self, num, direction, text, status="sent", read=True):
        with self.lock:
            m = {"id": self.nid, "num": num, "dir": direction, "text": text,
                 "ts": time.time(), "status": status, "read": read}
            self.nid += 1
            self.msgs.append(m)
            self.msgs = self.msgs[-500:]
            self.save()
            return m["id"]

    def set_status(self, mid, status):
        with self.lock:
            for m in self.msgs:
                if m["id"] == mid:
                    m["status"] = status
            self.save()

    def mark_read(self, num):
        k = numkey(num)
        with self.lock:
            changed = False
            for m in self.msgs:
                if not m["read"] and numkey(m["num"]) == k:
                    m["read"] = True
                    changed = True
            if changed:
                self.save()

    def unread(self):
        with self.lock:
            return sum(1 for m in self.msgs if not m["read"])

    def threads(self):
        with self.lock:
            last, un = {}, {}
            for m in self.msgs:
                k = numkey(m["num"])
                last[k] = m
                if not m["read"]:
                    un[k] = un.get(k, 0) + 1
            out = [{"key": k, "num": m["num"], "last": dict(m), "unread": un.get(k, 0)}
                   for k, m in last.items()]
        out.sort(key=lambda t: -t["last"]["ts"])
        return out

    def thread(self, num):
        k = numkey(num)
        with self.lock:
            return [dict(m) for m in self.msgs if numkey(m["num"]) == k]

    def add_call(self, num, kind, dur):
        with self.lock:
            self.calls.append({"num": num, "kind": kind, "ts": time.time(),
                               "dur": int(dur), "seen": kind != "missed"})
            self.calls = self.calls[-100:]
            self.save()

    def missed_unseen(self):
        with self.lock:
            return sum(1 for c in self.calls if not c["seen"])

    def see_calls(self):
        with self.lock:
            if any(not c["seen"] for c in self.calls):
                for c in self.calls:
                    c["seen"] = True
                self.save()

    def recent_calls(self, n=6):
        with self.lock:
            return [dict(c) for c in self.calls[-n:]][::-1]


URC_PREFIX = ("RING", "+CLIP:", "NO CARRIER", "BUSY", "NO ANSWER", "+CMTI:",
              "VOICE CALL:", "MISSED_CALL")


def is_urc(ln):
    return ln.startswith(URC_PREFIX)


class SerialIO:
    """Talks AT commands over a serial port using only termios/select."""

    def __init__(self, path):
        self.path = path
        self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        try:
            tty.setraw(self.fd)
            a = termios.tcgetattr(self.fd)
            a[4] = a[5] = termios.B115200
            a[2] |= termios.CLOCAL | termios.CREAD
            termios.tcsetattr(self.fd, termios.TCSANOW, a)
        except Exception:
            pass  # USB-ACM ports may not accept termios settings
        self.buf = b""
        self.urc = []

    def close(self):
        try:
            os.close(self.fd)
        except OSError:
            pass

    def fill(self, timeout):
        if not select.select([self.fd], [], [], max(0.0, timeout))[0]:
            return
        try:
            d = os.read(self.fd, 4096)
        except BlockingIOError:
            return
        if not d:
            raise IOError("modem closed")
        self.buf += d

    def next_line(self):
        while b"\n" in self.buf:
            ln, self.buf = self.buf.split(b"\n", 1)
            ln = ln.decode("latin-1").strip()
            if ln:
                return ln
        return None

    def write(self, data):
        end = time.time() + 5
        while data:
            try:
                n = os.write(self.fd, data)
                data = data[n:]
            except BlockingIOError:
                if time.time() > end:
                    raise IOError("modem write timeout")
                select.select([], [self.fd], [], 0.2)

    def cmd(self, c, timeout=3.0):
        self.write((c + "\r").encode("latin-1", "replace"))
        lines = []
        end = time.time() + timeout
        while time.time() < end:
            ln = self.next_line()
            if ln is None:
                self.fill(min(0.2, max(0.0, end - time.time())))
                continue
            if ln == c:
                continue
            if ln == "OK":
                return True, lines
            if ln == "ERROR" or ln.startswith("+CME ERROR") or ln.startswith("+CMS ERROR"):
                lines.append(ln)
                return False, lines
            if is_urc(ln):
                self.urc.append(ln)
            else:
                lines.append(ln)
        return False, lines

    def send_sms(self, num, text, timeout=40.0):
        self.write(('AT+CMGS="%s"\r' % num).encode("latin-1"))
        end = time.time() + 8
        while b">" not in self.buf:
            if b"ERROR" in self.buf or time.time() > end:
                self.buf = b""
                self.write(b"\x1b")
                return False
            self.fill(0.2)
        self.buf = self.buf.split(b">", 1)[1]
        self.write(text.encode("latin-1", "replace") + b"\x1a")
        end = time.time() + timeout
        while time.time() < end:
            ln = self.next_line()
            if ln is None:
                self.fill(min(0.5, max(0.0, end - time.time())))
                continue
            if ln == "OK":
                return True
            if ln == "ERROR" or ln.startswith("+CME ERROR") or ln.startswith("+CMS ERROR"):
                return False
            if is_urc(ln):
                self.urc.append(ln)
        return False

    def take_urc(self):
        out, self.urc = self.urc, []
        return out

    def poll_urc(self, timeout=0.05):
        self.fill(timeout)
        while True:
            ln = self.next_line()
            if ln is None:
                break
            if is_urc(ln):
                self.urc.append(ln)
        return self.take_urc()


class FakeIO:
    """Pretends to be a modem so the phone UI can be tried (and tested) with no hardware."""

    def __init__(self):
        self.urc, self.inbox, self.sent = [], [], []
        self.call = None
        self.nidx = 1

    def close(self):
        pass

    def take_urc(self):
        out, self.urc = self.urc, []
        return out

    def poll_urc(self, timeout=0.05):
        time.sleep(timeout)
        return self.take_urc()

    def ring(self, num):
        self.call = {"stat": 4, "dir": 1, "num": num, "t": time.time()}
        self.urc += ["RING", '+CLIP: "%s",145' % num]

    def remote_hangup(self):
        self.call = None
        self.urc.append("NO CARRIER")

    def receive_sms(self, num, text):
        idx = self.nidx
        self.nidx += 1
        self.inbox.append((idx, num, text))
        self.urc.append('+CMTI: "SM",%d' % idx)

    def cmd(self, c, timeout=3.0):
        u = c.upper()
        if u == "AT+CPIN?":
            return True, ["+CPIN: READY"]
        if u == "AT+CSQ":
            return True, ["+CSQ: 20,99"]
        if u == "AT+CREG?":
            return True, ["+CREG: 0,1"]
        if u == "AT+CEREG?":
            return True, ["+CEREG: 0,1"]
        if u == "AT+CLCC":
            k = self.call
            if not k:
                return True, []
            if k["dir"] == 0:
                age = time.time() - k["t"]
                k["stat"] = 2 if age < 0.3 else (3 if age < 0.8 else 0)
            return True, ['+CLCC: 1,%d,%d,0,0,"%s",129' % (k["dir"], k["stat"], k["num"])]
        if u.startswith("ATD"):
            self.call = {"stat": 2, "dir": 0, "num": c[3:].rstrip(";"), "t": time.time()}
            return True, []
        if u in ("ATH", "AT+CHUP"):
            self.call = None
            return True, []
        if u == "ATA":
            if self.call:
                self.call["stat"] = 0
            return True, []
        if u == 'AT+CMGL="ALL"':
            out = []
            for idx, num, body in self.inbox:
                out.append('+CMGL: %d,"REC UNREAD","%s",,"26/12/06,17:00:00-20"' % (idx, num))
                out.append(body)
            return True, out
        if u.startswith("AT+CMGD="):
            i = int(u.split("=")[1].split(",")[0])
            self.inbox = [m for m in self.inbox if m[0] != i]
            return True, []
        return True, []

    def send_sms(self, num, body, timeout=40.0):
        self.sent.append((num, body))
        time.sleep(0.2)
        return True


class Modem:
    """Background worker that owns the modem: calls, SMS, signal, SIM state."""

    def __init__(self, store, io=None, port=None, fast=False):
        self.store, self.io, self.port, self.fast = store, io, port, fast
        self.fixed_io = io is not None
        self.q = queue.Queue()
        self.rev = 0
        self.present, self.sim, self.reg, self.bars = False, "", False, 0
        self.call, self.cid = None, 0
        self.sms_flag, self.stop = False, False
        self.seen = set()
        self.t_idle = 0.5 if fast else 5.0
        self.t_call = 0.3 if fast else 1.0
        self.t_sms = 1.0 if fast else 20.0
        threading.Thread(target=self.run, daemon=True).start()

    def bump(self):
        self.rev += 1

    # ---- status for the UI
    def status_text(self):
        if not self.present:
            return "No modem"
        if self.sim != "READY":
            return "SIM locked" if "PIN" in self.sim or "PUK" in self.sim else "No SIM"
        if not self.reg:
            return "No service"
        return "Signal %d/5" % self.bars

    def short_status(self):
        s = self.status_text()
        return "" if s.startswith("Signal") else s

    # ---- API used by the apps (all non-blocking)
    def new_call(self, num, direction, status):
        self.cid += 1
        self.call = {"id": self.cid, "num": num, "dir": direction, "status": status,
                     "t0": time.time(), "t_active": None, "end_ts": 0, "seen": False, "note": ""}
        self.bump()

    def dial(self, num):
        num = clean_num(num)
        if not num:
            return "Enter a number"
        if self.call is not None:
            return "Already in a call"
        if not self.present:
            return "No modem connected"
        if self.sim != "READY":
            return "SIM not ready"
        self.new_call(num, "out", "dialing")
        self.q.put(("dial", num))
        return None

    def answer(self):
        c = self.call
        if c and c["status"] == "incoming":
            self.q.put(("answer",))

    def hangup(self):
        c = self.call
        if c and c["status"] != "ended":
            self.q.put(("hangup",))
            self.end_call("hangup")

    def end_call(self, reason=""):
        c = self.call
        if not c or c["status"] == "ended":
            return
        now = time.time()
        if c["t_active"]:
            dur, kind = now - c["t_active"], c["dir"]
        else:
            dur, kind = 0, ("missed" if c["dir"] == "in" else "out")
        self.store.add_call(c["num"], kind, dur)
        c["status"], c["end_ts"], c["note"] = "ended", now, reason
        self.bump()

    def clear_call(self):
        self.call = None
        self.bump()

    def send_sms(self, num, body):
        """Returns an error string if nothing was stored, else None (check message status)."""
        num = clean_num(num)
        body = "".join(ch for ch in body if ch == "\n" or ord(ch) >= 32)
        if not num:
            return "Enter a number"
        if not body.strip():
            return "Type a message first"
        ok = self.present and self.sim == "READY"
        mid = self.store.add_msg(num, "out", body, "sending" if ok else "failed")
        if ok:
            self.q.put(("sms", mid, num, body))
        self.bump()
        return None

    # ---- worker thread
    def run(self):
        while not self.stop:
            try:
                if self.io is None:
                    self.io = self.detect()
                    if self.io is None:
                        time.sleep(1.0 if self.fast else 8.0)
                        continue
                self.work()
            except Exception as e:
                print("modem:", e, file=sys.stderr)
                self.drop()
                time.sleep(1.0 if self.fast else 3.0)

    def detect(self):
        cands = [self.port] if self.port else (
            sorted(glob.glob("/dev/ttyUSB*")) + sorted(glob.glob("/dev/ttyACM*")))
        for p in cands:
            try:
                io = SerialIO(p)
            except Exception:
                continue
            try:
                for _ in range(2):
                    if io.cmd("AT", 1.0)[0]:
                        print("modem on", p, file=sys.stderr)
                        return io
            except Exception:
                pass
            io.close()
        return None

    def drop(self):
        if self.io is not None and not self.fixed_io:
            try:
                self.io.close()
            except Exception:
                pass
            self.io = None
        self.present, self.sim, self.reg, self.bars = False, "", False, 0
        if self.call:
            self.end_call("lost")
        self.bump()

    def work(self):
        io = self.io
        for c in ("ATE0", "AT+CMGF=1", 'AT+CSCS="GSM"', "AT+CLIP=1", "AT+CNMI=2,1,0,0,0"):
            io.cmd(c, 2.0)
        self.present = True
        self.bump()
        last_status = last_call = last_sms = 0.0
        self.sms_flag = True
        while not self.stop:
            try:
                job = self.q.get(timeout=0.1)
            except queue.Empty:
                job = None
            if job:
                self.do_job(job)
            self.urcs(io.poll_urc(0.05))
            now = time.time()
            if now - last_status >= self.t_idle:
                last_status = now
                self.poll_status()
            busy = self.call is not None and self.call["status"] != "ended"
            if now - last_call >= (self.t_call if busy else self.t_idle):
                last_call = now
                self.poll_call()
            if self.sms_flag or now - last_sms >= self.t_sms:
                self.sms_flag = False
                last_sms = now
                self.fetch_sms()
            self.urcs(io.take_urc())

    def do_job(self, job):
        io = self.io
        kind = job[0]
        if kind == "dial":
            if not io.cmd("ATD%s;" % job[1], 10.0)[0]:
                self.end_call("failed")
        elif kind == "answer":
            ok = io.cmd("ATA", 5.0)[0]
            c = self.call
            if ok and c and c["status"] == "incoming":
                c["status"], c["t_active"] = "active", time.time()
                self.bump()
        elif kind == "hangup":
            if not io.cmd("AT+CHUP", 3.0)[0]:
                io.cmd("ATH", 3.0)
        elif kind == "sms":
            mid, num, body = job[1], job[2], job[3]
            ok = True
            for i in range(0, len(body), 160):
                if not io.send_sms(num, body[i:i + 160]):
                    ok = False
                    break
            self.store.set_status(mid, "sent" if ok else "failed")
            self.bump()
        self.urcs(io.take_urc())

    def urcs(self, lines):
        for ln in lines:
            if ln.startswith("RING"):
                if self.call is None:
                    self.new_call("Unknown", "in", "incoming")
            elif ln.startswith("+CLIP:"):
                m = re.match(r'\+CLIP:\s*"([^"]*)"', ln)
                num = (m.group(1) if m else "") or "Unknown"
                c = self.call
                if c is None:
                    self.new_call(num, "in", "incoming")
                elif c["status"] != "ended" and c["num"] in ("", "Unknown") and num != "Unknown":
                    c["num"] = num
                    self.bump()
            elif ln.startswith(("NO CARRIER", "BUSY", "NO ANSWER", "VOICE CALL: END")):
                self.end_call("busy" if ln.startswith("BUSY") else "remote")
            elif ln.startswith("+CMTI:"):
                self.sms_flag = True

    def poll_status(self):
        io = self.io
        ok, lines = io.cmd("AT+CPIN?", 3.0)
        sim = ""
        if ok:
            for ln in lines:
                if ln.startswith("+CPIN:"):
                    sim = ln.split(":", 1)[1].strip()
        else:
            sim = "SIM PIN" if any("PIN" in ln for ln in lines) else "NO SIM"
        bars = 0
        for ln in io.cmd("AT+CSQ", 2.0)[1]:
            m = re.match(r"\+CSQ:\s*(\d+)", ln)
            if m:
                r = int(m.group(1))
                bars = 0 if (r >= 99 or r < 2) else 1 + min(4, (r - 2) // 6)
        reg = False
        for q in ("AT+CREG?", "AT+CEREG?"):
            for ln in io.cmd(q, 2.0)[1]:
                m = re.match(r"\+CE?REG:\s*\d+,(\d)", ln)
                if m and m.group(1) in "15":
                    reg = True
        if (sim, bars, reg) != (self.sim, self.bars, self.reg):
            self.sim, self.bars, self.reg = sim, bars, reg
            self.bump()

    def poll_call(self):
        ok, lines = self.io.cmd("AT+CLCC", 3.0)
        if not ok:
            return
        found = []
        for ln in lines:
            m = re.match(r'\+CLCC:\s*(\d+),(\d),(\d),(\d),(\d)(?:,"([^"]*)")?', ln)
            if m:
                found.append((int(m.group(2)), int(m.group(3)), m.group(6) or ""))
        c = self.call
        now = time.time()
        if found:
            d, stat, num = found[0]
            status = {0: "active", 1: "active", 2: "dialing", 3: "ringing",
                      4: "incoming", 5: "incoming"}.get(stat, "active")
            if c is None:
                self.new_call(num or "Unknown", "in" if d == 1 else "out", status)
                c = self.call
            if c["status"] != "ended":
                c["seen"] = True
                if num and c["num"] in ("", "Unknown"):
                    c["num"] = num
                if c["status"] != "active" and status != c["status"]:
                    c["status"] = status
                    if status == "active":
                        c["t_active"] = now
                    self.bump()
        elif c and c["status"] != "ended" and (c["seen"] or now - c["t0"] > 5):
            self.end_call("remote")

    def fetch_sms(self):
        io = self.io
        ok, lines = io.cmd('AT+CMGL="ALL"', 8.0)
        if not ok:
            return
        msgs, cur = [], None
        for ln in lines:
            m = re.match(r'\+CMGL:\s*(\d+),"([^"]*)","([^"]*)"', ln)
            if m:
                cur = [int(m.group(1)), m.group(2), m.group(3), []]
                msgs.append(cur)
            elif cur is not None:
                cur[3].append(ln)
        got = False
        for idx, stat, num, body in msgs:
            if not stat.startswith("REC"):
                continue
            text_ = "\n".join(body)
            key = (idx, num, text_)
            if key in self.seen:
                continue
            self.store.add_msg(num or "Unknown", "in", text_, "received", read=False)
            got = True
            if not io.cmd("AT+CMGD=%d" % idx, 3.0)[0]:
                self.seen.add(key)  # couldn't delete: don't store it twice
        if got:
            self.bump()


# ------------------------------------------------------------ keyboard ----


class Keyboard:
    ROWS = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
    NUM = ["1234567890", "-/:;()&@#*", "+.,?!'"]

    def __init__(self, top, height=124):
        self.top, self.h = top, height
        self.mode, self.shift = "abc", False
        self.enter = "return"

    def build(self):
        rh = self.h // 4
        keys = []
        rows = self.ROWS if self.mode == "abc" else self.NUM

        def add(x, y, w, label, act):
            keys.append((pygame.Rect(x + 2, y + 2, w - 4, rh - 4), label, act))

        for r in (0, 1):
            chars = rows[r]
            kw = W // 10
            x0 = (W - kw * len(chars)) // 2
            for i, ch in enumerate(chars):
                lab = ch.upper() if (self.mode == "abc" and self.shift) else ch
                add(x0 + i * kw, self.top + r * rh, kw, lab, ("c", lab))
        chars, kw, sw = rows[2], 50, 62
        left = sw if self.mode == "abc" else 0
        x = (W - (left + kw * len(chars) + sw)) // 2
        y = self.top + 2 * rh
        if left:
            add(x, y, sw, "SHIFT" if self.shift else "shift", ("shift",))
            x += sw
        for ch in chars:
            lab = ch.upper() if (self.mode == "abc" and self.shift) else ch
            add(x, y, kw, lab, ("c", lab))
            x += kw
        add(x, y, sw, "del", ("back",))
        y = self.top + 3 * rh
        add(0, y, 72, "123" if self.mode == "abc" else "abc", ("mode",))
        add(72, y, 312, "space", ("c", " "))
        add(384, y, 96, self.enter, ("enter",))
        return keys

    def tap(self, x, y):
        for r, lab, act in self.build():
            if not r.collidepoint(x, y):
                continue
            if act[0] == "shift":
                self.shift = not self.shift
                return None
            if act[0] == "mode":
                self.mode = "num" if self.mode == "abc" else "abc"
                self.shift = False
                return None
            if act[0] == "c":
                self.shift = False
            return act
        return None

    def draw(self, s):
        pygame.draw.rect(s, (209, 212, 219), (0, self.top, W, self.h))
        for r, lab, act in self.build():
            special = act[0] in ("shift", "mode", "back", "enter")
            rrect(s, (172, 177, 187) if special else WHITE, r, 6)
            f = F["label"] if len(lab) > 1 else F["key"]
            text(s, lab, f, (0, 0, 0), r.center, "center")


def draw_field(s, rect, txt, focus, ph, f, multi=False):
    rrect(s, WHITE, rect, 8)
    rrect(s, (10, 132, 255) if focus else (200, 200, 206), rect, 8, 2)
    caret = "|" if (focus and int(time.time()) % 2 == 0) else ""
    if not txt and not focus:
        text(s, ph, f, (160, 160, 168), (rect.x + 8, rect.y + 6))
        return
    if multi:
        lh = f.get_linesize()
        lines = wrap_text(txt + caret, f, rect.w - 16)
        n = max(1, (rect.h - 8) // lh)
        for i, ln in enumerate(lines[-n:]):
            text(s, ln, f, (0, 0, 0), (rect.x + 8, rect.y + 4 + i * lh))
    else:
        t = txt + caret
        while len(t) > 1 and f.size(t)[0] > rect.w - 16:
            t = t[1:]
        text(s, t, f, (0, 0, 0), (rect.x + 8, rect.y + 5))


# --------------------------------------------------------- phone apps -----


class PhoneApp(App):
    id = "phone"
    light = True
    needs_tick = True
    KEYS = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]
    TAB_K = pygame.Rect(8, 26, 90, 24)
    TAB_R = pygame.Rect(102, 26, 90, 24)
    CALL_R = pygame.Rect(340, 92, 132, 60)
    BACK_R = pygame.Rect(340, 160, 132, 44)
    PLUS_R = pygame.Rect(340, 212, 132, 44)

    def __init__(self):
        self.num, self.tab, self.msg, self.msg_t = "", "keypad", "", 0

    def key_rect(self, i):
        r, c = divmod(i, 3)
        return pygame.Rect(20 + c * 100, 92 + r * 48, 92, 44)

    def row_rect(self, i):
        return pygame.Rect(8, 56 + i * 38, W - 16, 34)

    def draw(self, s):
        s.fill((242, 242, 247))
        for name, r, label in (("keypad", self.TAB_K, "Keypad"), ("recents", self.TAB_R, "Recents")):
            on = self.tab == name
            rrect(s, (10, 132, 255) if on else (220, 220, 226), r, 12)
            text(s, label, F["label"], WHITE if on else (60, 60, 67), r.center, "center")
        st = self.shell.modem.status_text()
        text(s, st, F["small"], (120, 120, 128) if st.startswith("Signal") else (215, 50, 40),
             (W - 10, 32), "midright")
        if self.tab == "keypad":
            text(s, self.num[-16:], F["calc"], (0, 0, 0), (W // 2, 72), "center")
            for i, k in enumerate(self.KEYS):
                r = self.key_rect(i)
                rrect(s, WHITE, r, 12)
                text(s, k, F["med"], (0, 0, 0), r.center, "center")
            rrect(s, (52, 199, 89), self.CALL_R, 14)
            text(s, "Call", F["med"], WHITE, self.CALL_R.center, "center")
            rrect(s, (220, 220, 226), self.BACK_R, 12)
            text(s, "<", F["med"], (60, 60, 67), self.BACK_R.center, "center")
            rrect(s, (220, 220, 226), self.PLUS_R, 12)
            text(s, "+", F["med"], (60, 60, 67), self.PLUS_R.center, "center")
            if self.msg and time.time() - self.msg_t < 3:
                text(s, self.msg, F["small"], (215, 50, 40), (406, 272), "center")
        else:
            self.shell.store.see_calls()
            calls = self.shell.store.recent_calls(6)
            if not calls:
                text(s, "No recent calls", F["label"], (120, 120, 128), (W // 2, 140), "center")
            for i, c in enumerate(calls):
                r = self.row_rect(i)
                rrect(s, WHITE, r, 10)
                miss = c["kind"] == "missed"
                text(s, ellipsize(self.shell.store.name(c["num"]), F["status"], 270), F["status"],
                     (215, 50, 40) if miss else (0, 0, 0), (r.x + 10, r.y + 3))
                sub = {"in": "Incoming", "out": "Outgoing", "missed": "Missed"}[c["kind"]]
                if c["dur"]:
                    sub += "  %d:%02d" % (c["dur"] // 60, c["dur"] % 60)
                text(s, sub, F["small"], (120, 120, 128), (r.x + 10, r.y + 19))
                text(s, tfmt(c["ts"]), F["small"], (120, 120, 128), (r.right - 10, r.y + 10), "topright")

    def tap(self, x, y):
        if self.TAB_K.collidepoint(x, y):
            self.tab = "keypad"
        elif self.TAB_R.collidepoint(x, y):
            self.tab = "recents"
        elif self.tab == "keypad":
            for i, k in enumerate(self.KEYS):
                if self.key_rect(i).collidepoint(x, y) and len(self.num) < 20:
                    self.num += k
                    return
            if self.CALL_R.collidepoint(x, y):
                err = self.shell.modem.dial(self.num)
                if err:
                    self.msg, self.msg_t = err, time.time()
                else:
                    self.num = ""
            elif self.BACK_R.collidepoint(x, y):
                self.num = self.num[:-1]
            elif self.PLUS_R.collidepoint(x, y) and len(self.num) < 20:
                self.num += "+"
        else:
            for i, c in enumerate(self.shell.store.recent_calls(6)):
                if self.row_rect(i).collidepoint(x, y):
                    self.num, self.tab = c["num"], "keypad"


class CallScreen(App):
    id = "call"
    needs_tick = True
    ANS = pygame.Rect(70, 214, 150, 52)
    DEC = pygame.Rect(260, 214, 150, 52)
    HANG = pygame.Rect(165, 214, 150, 52)
    ENDED = {"hangup": "Call ended", "remote": "Call ended", "busy": "Busy",
             "failed": "Call failed", "lost": "Connection lost"}

    def draw(self, s):
        s.fill((20, 22, 28))
        m, c = self.shell.modem, self.shell.modem.call
        if not c:
            text(s, "No call", F["med"], (170, 170, 175), (W // 2, 150), "center")
            return
        name = self.shell.store.name(c["num"])
        text(s, ellipsize(name, F["calc"], W - 30), F["calc"], WHITE, (W // 2, 80), "center")
        if name != c["num"]:
            text(s, c["num"], F["label"], (150, 150, 158), (W // 2, 108), "center")
        st = c["status"]
        if st == "incoming":
            line = "Incoming call"
        elif st == "dialing":
            line = "Calling..."
        elif st == "ringing":
            line = "Ringing..."
        elif st == "active":
            d = int(time.time() - (c["t_active"] or time.time()))
            line = "%d:%02d" % (d // 60, d % 60)
        else:
            line = self.ENDED.get(c["note"], "Call ended")
        text(s, line, F["med"], (52, 199, 89) if st == "active" else (200, 200, 205),
             (W // 2, 150), "center")
        if st == "incoming":
            rrect(s, (52, 199, 89), self.ANS, 26)
            text(s, "Answer", F["med"], WHITE, self.ANS.center, "center")
            rrect(s, (255, 59, 48), self.DEC, 26)
            text(s, "Decline", F["med"], WHITE, self.DEC.center, "center")
        elif st != "ended":
            rrect(s, (255, 59, 48), self.HANG, 26)
            text(s, "Hang up", F["med"], WHITE, self.HANG.center, "center")
        if st == "active":
            text(s, "Audio plays through the modem's own headset/speaker.", F["small"],
                 (120, 120, 128), (W // 2, 276), "center")

    def tap(self, x, y):
        c = self.shell.modem.call
        if not c:
            return
        if c["status"] == "incoming":
            if self.ANS.collidepoint(x, y):
                self.shell.modem.answer()
            elif self.DEC.collidepoint(x, y):
                self.shell.modem.hangup()
        elif c["status"] != "ended" and self.HANG.collidepoint(x, y):
            self.shell.modem.hangup()


class MessagesApp(App):
    id = "messages"
    light = True
    TOP, BOT = 54, 288
    ROW = 46
    NEW_R = pygame.Rect(W - 88, 26, 80, 24)
    BACK_R = pygame.Rect(8, 26, 44, 26)
    CALL_R = pygame.Rect(W - 76, 26, 68, 26)
    REPLY_R = pygame.Rect(8, 256, W - 16, 28)
    CANCEL_R = pygame.Rect(8, 26, 70, 24)
    SEND_R = pygame.Rect(W - 78, 26, 70, 24)
    TO_R = pygame.Rect(8, 54, W - 16, 26)
    BODY_R = pygame.Rect(8, 84, W - 16, 64)

    def __init__(self):
        self.state, self.num = "list", ""
        self.scroll, self.maxs, self.stick = 0, 0, True
        self.dn, self.moved = None, False
        self.to, self.body, self.focus, self.err = "", "", "body", ""
        self.kb = Keyboard(160, 124)

    @property
    def needs_tick(self):
        return self.state == "compose"

    # ---- input
    def touch(self, kind, x, y):
        if self.state == "compose":
            if kind == "up":
                self.tap(x, y)
            return
        if kind == "down":
            self.dn, self.sy, self.moved = (x, y), self.scroll, False
        elif kind == "move" and self.dn:
            dy = y - self.dn[1]
            if abs(dy) > 8:
                self.moved = True
            if self.moved:
                self.scroll = max(0, min(self.maxs, self.sy - dy))
                self.stick = self.scroll >= self.maxs - 2
        elif kind == "up" and self.dn:
            if not self.moved:
                self.tap(x, y)
            self.dn = None

    def tap(self, x, y):
        st = self.shell.store
        if self.state == "list":
            if self.NEW_R.collidepoint(x, y):
                self.state, self.num, self.to, self.body = "compose", "", "", ""
                self.focus, self.err = "to", ""
                self.kb.mode, self.kb.shift = "num", False
            elif self.TOP <= y < self.BOT:
                off = y - self.TOP + self.scroll
                i = off // self.ROW
                th = st.threads()
                if off % self.ROW < 42 and 0 <= i < len(th):
                    self.state, self.num = "thread", th[i]["num"]
                    self.scroll, self.stick = 0, True
        elif self.state == "thread":
            if self.BACK_R.collidepoint(x, y):
                self.state = "list"
                self.scroll = 0
            elif self.CALL_R.collidepoint(x, y):
                self.shell.modem.dial(self.num)
            elif self.REPLY_R.collidepoint(x, y):
                self.state, self.body, self.focus, self.err = "compose", "", "body", ""
                self.kb.mode, self.kb.shift = "abc", False
        else:
            self.tap_compose(x, y)

    def tap_compose(self, x, y):
        if y >= self.kb.top:
            act = self.kb.tap(x, y)
            if act:
                self.key(act)
        elif self.CANCEL_R.collidepoint(x, y):
            self.state = "thread" if self.num else "list"
            self.stick, self.scroll = True, 0
        elif self.SEND_R.collidepoint(x, y):
            self.send()
        elif not self.num and self.TO_R.collidepoint(x, y):
            self.focus, self.kb.mode = "to", "num"
        elif self.BODY_R.collidepoint(x, y):
            self.focus, self.kb.mode = "body", "abc"

    def key(self, act):
        self.err = ""
        if self.focus == "to" and not self.num:
            if act[0] == "c" and act[1] in "0123456789+*#" and len(self.to) < 20:
                self.to += act[1]
            elif act[0] == "back":
                self.to = self.to[:-1]
            elif act[0] == "enter":
                self.focus, self.kb.mode = "body", "abc"
        else:
            if act[0] == "c" and len(self.body) < 480:
                self.body += act[1]
            elif act[0] == "back":
                self.body = self.body[:-1]
            elif act[0] == "enter" and len(self.body) < 480:
                self.body += "\n"

    def send(self):
        num = self.num or self.to
        err = self.shell.modem.send_sms(num, self.body)
        if err:
            self.err = err
            return
        self.num = clean_num(num)
        self.state, self.body, self.scroll, self.stick = "thread", "", 0, True

    # ---- drawing
    def draw(self, s):
        s.fill((242, 242, 247))
        {"list": self.draw_list, "thread": self.draw_thread}.get(self.state, self.draw_compose)(s)

    def draw_list(self, s):
        st = self.shell.store
        text(s, "Messages", F["title"], (0, 0, 0), (16, 26))
        rrect(s, (10, 132, 255), self.NEW_R, 12)
        text(s, "New", F["label"], WHITE, self.NEW_R.center, "center")
        th = st.threads()
        area = self.BOT - self.TOP
        self.maxs = max(0, len(th) * self.ROW - area)
        self.scroll = max(0, min(self.maxs, self.scroll))
        if not th:
            text(s, "No messages yet", F["med"], (120, 120, 128), (W // 2, 130), "center")
            text(s, "Tap New to write one", F["label"], (150, 150, 158), (W // 2, 158), "center")
        s.set_clip(pygame.Rect(0, self.TOP, W, area))
        for i, t in enumerate(th):
            y = self.TOP + i * self.ROW - self.scroll
            if y + 42 < self.TOP or y > self.BOT:
                continue
            rrect(s, WHITE, (8, y, W - 16, 42), 10)
            if t["unread"]:
                pygame.draw.circle(s, (10, 132, 255), (22, y + 21), 5)
            text(s, ellipsize(st.name(t["num"]), F["status"], 280), F["status"], (0, 0, 0), (34, y + 4))
            prev = t["last"]["text"].replace("\n", " ")
            text(s, ellipsize(prev, F["small"], W - 120), F["small"], (120, 120, 128), (34, y + 23))
            text(s, tfmt(t["last"]["ts"]), F["small"], (120, 120, 128), (W - 18, y + 6), "topright")
        s.set_clip(None)

    def draw_thread(self, s):
        st, f = self.shell.store, F["label"]
        rrect(s, (220, 220, 226), self.BACK_R, 10)
        text(s, "<", F["med"], (60, 60, 67), self.BACK_R.center, "center")
        text(s, ellipsize(st.name(self.num), F["status"], 280), F["status"], (0, 0, 0),
             (W // 2, 39), "center")
        rrect(s, (52, 199, 89), self.CALL_R, 12)
        text(s, "Call", F["label"], WHITE, self.CALL_R.center, "center")
        st.mark_read(self.num)
        lh = f.get_linesize()
        items, y = [], 0
        for m in st.thread(self.num):
            lines = wrap_text(m["text"], f, 284)
            w = max(f.size(l)[0] for l in lines) + 16
            extra = 12 if (m["dir"] == "out" and m["status"] in ("sending", "failed")) else 0
            items.append((y, w, len(lines) * lh + 8, lines, m, extra))
            y += len(lines) * lh + 8 + extra + 6
        area = 196
        self.maxs = max(0, y + 8 - area)
        if self.stick:
            self.scroll = self.maxs
        self.scroll = max(0, min(self.maxs, self.scroll))
        if not items:
            text(s, "No messages", F["label"], (150, 150, 158), (W // 2, 150), "center")
        s.set_clip(pygame.Rect(0, 54, W, area))
        for iy, w, h, lines, m, extra in items:
            ys = 58 + iy - self.scroll
            if ys + h + extra < 54 or ys > 250:
                continue
            out = m["dir"] == "out"
            x = W - 8 - w if out else 8
            col = (255, 59, 48) if m["status"] == "failed" else (10, 132, 255)
            rrect(s, col if out else (229, 229, 234), (x, ys, w, h), 12)
            for k, ln in enumerate(lines):
                text(s, ln, f, WHITE if out else (0, 0, 0), (x + 8, ys + 4 + k * lh))
            if extra:
                text(s, "Sending..." if m["status"] == "sending" else "Not sent", F["small"],
                     (215, 50, 40) if m["status"] == "failed" else (120, 120, 128),
                     (W - 10, ys + h + 1), "topright")
        s.set_clip(None)
        rrect(s, WHITE, self.REPLY_R, 14)
        text(s, "Reply...", f, (160, 160, 168), (self.REPLY_R.x + 14, self.REPLY_R.y + 7))

    def draw_compose(self, s):
        st = self.shell.store
        rrect(s, (220, 220, 226), self.CANCEL_R, 10)
        text(s, "Cancel", F["label"], (60, 60, 67), self.CANCEL_R.center, "center")
        text(s, "New message" if not self.num else ellipsize(st.name(self.num), F["status"], 250),
             F["status"], (0, 0, 0), (W // 2, 38), "center")
        rrect(s, (10, 132, 255), self.SEND_R, 10)
        text(s, "Send", F["label"], WHITE, self.SEND_R.center, "center")
        if self.num:
            text(s, "To: " + self.num, F["label"], (120, 120, 128), (14, 60))
        else:
            draw_field(s, self.TO_R, self.to, self.focus == "to", "To: number", F["label"])
        draw_field(s, self.BODY_R, self.body, self.focus == "body", "Message", F["label"], True)
        if self.err:
            text(s, self.err, F["small"], (215, 50, 40), (W // 2, 154), "center")
        self.kb.draw(s)


# ============================================================ bluetooth ====
# Pair / connect / disconnect Bluetooth devices by driving `bluetoothctl`
# (BlueZ ships with Recalbox). Everything runs in a worker thread.

BTCTL = os.environ.get("PIOS_BTCTL") or "bluetoothctl"
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|[\x01\x02]")


class Bluetooth:
    def __init__(self, fast=False):
        self.fast = fast
        self.rev, self.powered, self.busy = 0, False, False
        self.devs, self.msg, self.msg_t = {}, "", 0.0
        self.stop = False
        self.q = queue.Queue()
        self.available = shutil.which(BTCTL) is not None
        if self.available:
            self.q.put(("init",))
            threading.Thread(target=self.run, daemon=True).start()
        else:
            self.say("bluetoothctl not found on this system", True)

    def bump(self):
        self.rev += 1

    def say(self, m, forever=False):
        self.msg = m
        self.msg_t = 1e18 if forever else time.time()
        self.bump()

    # ---- API used by the app (non-blocking)
    def toggle_power(self):
        if self.available and not self.busy:
            self.q.put(("power", not self.powered))

    def scan(self):
        if self.available and self.powered and not self.busy:
            self.q.put(("scan",))

    def action(self, mac):
        if self.available and not self.busy:
            self.q.put(("action", mac))

    def connected_count(self):
        return sum(1 for d in self.devs.values() if d["connected"])

    # ---- worker
    def run(self):
        while not self.stop:
            try:
                job = self.q.get(timeout=0.3 if self.fast else 8.0)
            except queue.Empty:
                job = ("refresh",)
            try:
                self.do(job)
            except Exception as e:
                print("bluetooth:", e, file=sys.stderr)
                self.busy = False
                self.bump()

    def sh(self, args, timeout=8):
        try:
            r = subprocess.run([BTCTL] + args, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, timeout=timeout)
            return ANSI.sub("", r.stdout.decode("utf-8", "replace"))
        except Exception:
            return ""

    def session(self, cmds, until, timeout, post=()):
        """Feed commands to an interactive bluetoothctl and collect its output."""
        try:
            p = subprocess.Popen([BTCTL], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT)
        except Exception:
            return ""

        def say(c):
            try:
                p.stdin.write((c + "\n").encode())
                p.stdin.flush()
            except Exception:
                pass

        for c in cmds:
            say(c)
            time.sleep(0.3)
        out, fd = "", p.stdout.fileno()
        end = time.time() + timeout
        while time.time() < end:
            if select.select([fd], [], [], 0.3)[0]:
                d = os.read(fd, 4096)
                if not d:
                    break
                out += d.decode("utf-8", "replace")
                if any(u in out for u in until):
                    break
        for c in post:
            say(c)
            time.sleep(0.2)
        say("quit")
        try:
            p.wait(3)
        except Exception:
            p.kill()
        return ANSI.sub("", out)

    def refresh(self):
        out = self.sh(["show"])
        powered = "Powered: yes" in out
        devs = {}
        if powered:
            names = {}
            for ln in self.sh(["devices"]).splitlines():
                m = re.match(r"\s*Device\s+([0-9A-Fa-f:]{17})\s*(.*)$", ln)
                if m:
                    names[m.group(1).upper()] = m.group(2).strip()
            for mac, nm in list(names.items())[:30]:
                info = self.sh(["info", mac])
                m = re.search(r"Name:\s*(.+)", info)
                devs[mac] = {"name": (m.group(1).strip() if m else nm) or mac,
                             "paired": "Paired: yes" in info,
                             "connected": "Connected: yes" in info}
        if out and "Controller" not in out and not self.busy:
            self.say("No Bluetooth adapter found", True)
        if powered != self.powered or devs != self.devs:
            self.powered, self.devs = powered, devs
            self.bump()

    def do(self, job):
        k = job[0]
        if k == "init":
            self.sh(["power", "on"])
            self.refresh()
        elif k == "refresh":
            self.refresh()
        elif k == "power":
            self.busy = True
            self.say("Turning %s..." % ("on" if job[1] else "off"))
            self.sh(["power", "on" if job[1] else "off"])
            self.busy = False
            self.refresh()
            self.say("")
        elif k == "scan":
            self.busy = True
            self.say("Scanning...")
            self.session(["scan on"], [], 8.0, post=["scan off"])
            self.busy = False
            self.refresh()
            self.say("Scan finished")
        elif k == "action":
            mac = job[1]
            d = self.devs.get(mac)
            if not d:
                return
            self.busy = True
            if d["connected"]:
                self.say("Disconnecting...")
                self.sh(["disconnect", mac], 10)
                self.busy = False
                self.refresh()
                self.say("Disconnected")
                return
            if not d["paired"]:
                self.say("Pairing %s..." % d["name"])
                out = self.session(["agent NoInputNoOutput", "default-agent", "pair " + mac],
                                   ["Pairing successful", "Failed to pair", "AlreadyExists",
                                    "not available"], 30.0)
                if "Pairing successful" not in out and "AlreadyExists" not in out:
                    self.busy = False
                    self.refresh()
                    self.say("Pairing failed")
                    return
                self.sh(["trust", mac])
            self.say("Connecting to %s..." % d["name"])
            out = self.session(["connect " + mac], ["Connection successful", "Failed to connect"], 20.0)
            self.busy = False
            self.refresh()
            self.say("Connected" if "Connection successful" in out else "Could not connect")


class BluetoothApp(App):
    id = "bluetooth"
    light = True
    TOP, BOT, ROW = 76, 288, 40
    SCAN_R = pygame.Rect(W - 168, 26, 76, 24)
    PWR_R = pygame.Rect(W - 84, 26, 76, 24)

    def __init__(self):
        self.scroll, self.maxs, self.dn, self.moved, self.sy = 0, 0, None, False, 0

    @property
    def needs_tick(self):
        bt = self.shell.bt
        return bt.busy or time.time() < bt.msg_t + 7

    def devs(self):
        out = []
        for mac, d in self.shell.bt.devs.items():
            if d["name"].replace("-", ":").upper() == mac and not d["paired"] and not d["connected"]:
                continue  # anonymous neighbour, nothing useful to show
            out.append((mac, d))
        out.sort(key=lambda kv: (not kv[1]["connected"], not kv[1]["paired"], kv[1]["name"].lower()))
        return out

    def row_y(self, i):
        return self.TOP + i * self.ROW - self.scroll

    def btn_rect(self, i):
        return pygame.Rect(W - 100, self.row_y(i) + 5, 88, 26)

    def draw(self, s):
        bt = self.shell.bt
        s.fill((242, 242, 247))
        text(s, "Bluetooth", F["title"], (0, 0, 0), (16, 26))
        can_scan = bt.powered and not bt.busy
        rrect(s, (10, 132, 255) if can_scan else (200, 200, 206), self.SCAN_R, 12)
        text(s, "Scan", F["label"], WHITE, self.SCAN_R.center, "center")
        rrect(s, (52, 199, 89) if bt.powered else (160, 160, 168), self.PWR_R, 12)
        text(s, "On" if bt.powered else "Off", F["label"], WHITE, self.PWR_R.center, "center")
        if bt.busy or time.time() < bt.msg_t + 6:
            if bt.msg:
                text(s, bt.msg, F["label"], (120, 120, 128), (16, 58))
        devs = self.devs()
        area = self.BOT - self.TOP
        self.maxs = max(0, len(devs) * self.ROW - area)
        self.scroll = max(0, min(self.maxs, self.scroll))
        if not bt.available:
            return
        if not bt.powered:
            text(s, "Bluetooth is off", F["med"], (120, 120, 128), (W // 2, 160), "center")
            return
        if not devs:
            text(s, "No devices yet - tap Scan", F["label"], (120, 120, 128), (W // 2, 160), "center")
        s.set_clip(pygame.Rect(0, self.TOP, W, area))
        for i, (mac, d) in enumerate(devs):
            y = self.row_y(i)
            if y + 36 < self.TOP or y > self.BOT:
                continue
            rrect(s, WHITE, (8, y, W - 16, 36), 10)
            text(s, ellipsize(d["name"], F["status"], 250), F["status"], (0, 0, 0), (18, y + 3))
            sub = "Connected" if d["connected"] else ("Paired" if d["paired"] else "Not paired")
            text(s, sub + "  " + mac, F["small"],
                 (52, 160, 80) if d["connected"] else (120, 120, 128), (18, y + 20))
            r = self.btn_rect(i)
            label, col = (("Disconnect", (255, 59, 48)) if d["connected"] else
                          (("Connect", (10, 132, 255)) if d["paired"] else ("Pair", (10, 132, 255))))
            rrect(s, (200, 200, 206) if bt.busy else col, r, 13)
            text(s, label, F["label"], WHITE, r.center, "center")
        s.set_clip(None)

    def touch(self, kind, x, y):
        if kind == "down":
            self.dn, self.sy, self.moved = (x, y), self.scroll, False
        elif kind == "move" and self.dn:
            dy = y - self.dn[1]
            if abs(dy) > 8:
                self.moved = True
            if self.moved:
                self.scroll = max(0, min(self.maxs, self.sy - dy))
        elif kind == "up" and self.dn:
            if not self.moved:
                self.tap(x, y)
            self.dn = None

    def tap(self, x, y):
        bt = self.shell.bt
        if self.PWR_R.collidepoint(x, y):
            bt.toggle_power()
        elif self.SCAN_R.collidepoint(x, y):
            bt.scan()
        elif self.TOP <= y < self.BOT:
            for i, (mac, d) in enumerate(self.devs()):
                if self.btn_rect(i).collidepoint(x, y):
                    bt.action(mac)
                    return


REG = {"clock": ClockApp, "calc": CalcApp, "settings": SettingsApp, "doodle": DoodleApp,
       "snake": Snake, "pong": Pong, "blocks": Blocks, "youtube": YouTubeApp, "google": GoogleApp}
PERSISTENT = ("store", "clock", "calc", "settings", "doodle", "phone", "messages", "call", "bluetooth")

CATALOG = [
    {"id": "snake", "desc": "Classic. Swipe or tap to steer."},
    {"id": "pong", "desc": "Drag your finger to move the paddle."},
    {"id": "blocks", "desc": "Minecraft-style block sandbox."},
    {"id": "youtube", "desc": "Web shortcut. Needs a browser installed."},
    {"id": "google", "desc": "Web shortcut. Needs a browser installed."},
]


class Store(App):
    id = "store"
    light = True
    ROW_H, TOP = 46, STATUS_H + 34

    def row(self, i):
        return pygame.Rect(8, self.TOP + i * self.ROW_H, W - 16, self.ROW_H - 4)

    def btn(self, i):
        r = self.row(i)
        return pygame.Rect(r.right - 84, r.y + 8, 76, 26)

    def rm(self, i):
        r = self.row(i)
        return pygame.Rect(r.right - 116, r.y + 10, 22, 22)

    def draw(self, s):
        s.fill((242, 242, 247))
        text(s, "App Store", F["title"], (0, 0, 0), (16, STATUS_H + 6))
        inst = self.shell.state["installed"]
        for i, e in enumerate(CATALOG):
            r = self.row(i)
            rrect(s, WHITE, r, 10)
            s.blit(self.shell.icon(e["id"], 38), (r.x + 6, r.y + 2))
            text(s, NAMES[e["id"]], F["status"], (0, 0, 0), (r.x + 54, r.y + 4))
            text(s, e["desc"], F["small"], (120, 120, 128), (r.x + 54, r.y + 22))
            have = e["id"] in inst
            b = self.btn(i)
            rrect(s, (52, 199, 89) if have else (10, 132, 255), b, 13)
            text(s, "OPEN" if have else "GET", F["label"], WHITE, b.center, "center")
            if have:
                m = self.rm(i)
                pygame.draw.circle(s, (215, 215, 220), m.center, 11)
                text(s, "x", F["label"], (90, 90, 95), m.center, "center")

    def tap(self, x, y):
        inst = self.shell.state["installed"]
        for i, e in enumerate(CATALOG):
            have = e["id"] in inst
            if self.btn(i).collidepoint(x, y):
                if have:
                    self.shell.open(e["id"])
                else:
                    self.shell.install(e["id"])
                return
            if have and self.rm(i).collidepoint(x, y):
                self.shell.uninstall(e["id"])
                return


REG["store"] = Store
REG["phone"] = PhoneApp
REG["messages"] = MessagesApp
REG["call"] = CallScreen
REG["bluetooth"] = BluetoothApp

# ------------------------------------------------------------- shell ------


class Shell:
    DOCK = ["phone", "messages", "bluetooth", "store", "settings"]

    def __init__(self, modem=None, store=None, bt=None):
        self.bt = bt if bt is not None else Bluetooth()
        self.store = store if store is not None else PhoneStore(os.path.join(HOME, "phone.json"))
        self.modem = modem if modem is not None else Modem(self.store)
        self.shown_call = None
        self.banner_tap = False
        self.want_cal = False
        self.state = load_state()
        self.persist = {}
        self.current = None
        self.wall = gradient((W, H), (30, 60, 140), (150, 70, 170))
        self.cache = {}
        self.start = None
        self.pressed = None
        self.home_gesture = False

    # --- app management
    def make(self, aid):
        if aid in self.persist:
            return self.persist[aid]
        inst = REG[aid]()
        inst.shell = self
        if aid in PERSISTENT:
            self.persist[aid] = inst
        return inst

    def open(self, aid):
        self.current = self.make(aid)

    def go_home(self):
        self.current = None

    def install(self, aid):
        if aid not in self.state["installed"]:
            self.state["installed"].append(aid)
            save_state(self.state)

    def uninstall(self, aid):
        if aid in self.state["installed"]:
            self.state["installed"].remove(aid)
            save_state(self.state)

    # --- layout
    def grid_ids(self):
        ids = ["clock", "calc", "doodle"] + [e["id"] for e in CATALOG if e["id"] in self.state["installed"]]
        return ids[:8]

    def grid_rect(self, i):
        r, c = divmod(i, 4)
        return pygame.Rect(c * 120 + 32, 34 + r * 94, 56, 56)

    def dock_rect(self, i):
        return pygame.Rect(20 + i * 88 + 19, H - 72, 50, 50)

    def hit(self, x, y):
        for i, aid in enumerate(self.grid_ids()):
            if self.grid_rect(i).collidepoint(x, y):
                return aid
        for i, aid in enumerate(self.DOCK):
            if self.dock_rect(i).collidepoint(x, y):
                return aid
        return None

    def icon(self, aid, size):
        key = (aid, size)
        if key not in self.cache:
            top, bot, fn = ICONS[aid]
            surf = rounded_gradient((size, size), top, bot, size // 4)
            glyph = pygame.Surface((size, size), pygame.SRCALPHA)
            fn(glyph, size)
            surf.blit(glyph, (0, 0))
            self.cache[key] = surf
        return self.cache[key]

    # --- drawing
    def status_bar(self, s, dark):
        c = self.modem.call
        if self.banner_visible():
            pygame.draw.rect(s, (52, 199, 89), (0, 0, W, STATUS_H))
            text(s, "Touch to return to call  " + self.store.name(c["num"]), F["status"], WHITE,
                 (W // 2, 3), "midtop")
            return
        col = (0, 0, 0) if dark else WHITE
        text(s, datetime.datetime.now().strftime("%H:%M"), F["status"], col, (W // 2, 3), "midtop")
        text(s, "piOS", F["status"], col, (10, 3))
        m = self.modem
        for i in range(5):
            h = 3 + 2 * i
            if m.present and m.reg and i < m.bars:
                pygame.draw.rect(s, col, (W - 66 + i * 5, 16 - h, 3, h))
            else:
                pygame.draw.rect(s, col, (W - 66 + i * 5, 14, 3, 2))
        st = m.short_status()
        if st:
            text(s, st, F["small"], col, (W - 72, 5), "topright")
        pygame.draw.rect(s, col, (W - 34, 6, 22, 10), 1)
        pygame.draw.rect(s, col, (W - 32, 8, 18, 6))

    def home_bar(self, s, dark):
        pygame.draw.rect(s, (0, 0, 0) if dark else WHITE, (W // 2 - 50, H - 9, 100, 4))

    def draw(self, s):
        if self.current is None:
            s.blit(self.wall, (0, 0))
            for i, aid in enumerate(self.grid_ids()):
                r = self.grid_rect(i)
                ic = self.icon(aid, 56)
                if self.pressed == aid:
                    ic = ic.copy()
                    ic.fill((190, 190, 190, 255), special_flags=pygame.BLEND_RGBA_MULT)
                s.blit(ic, r)
                text(s, NAMES[aid], F["label"], WHITE, (r.centerx, r.bottom + 4), "midtop")
            dock = pygame.Surface((W - 40, 66), pygame.SRCALPHA)
            rrect(dock, (255, 255, 255, 60), dock.get_rect(), 20)
            s.blit(dock, (20, H - 80))
            for i, aid in enumerate(self.DOCK):
                ic = self.icon(aid, 50)
                if self.pressed == aid:
                    ic = ic.copy()
                    ic.fill((190, 190, 190, 255), special_flags=pygame.BLEND_RGBA_MULT)
                s.blit(ic, self.dock_rect(i))
                if aid == "messages":
                    badge(s, self.dock_rect(i), self.store.unread())
                elif aid == "phone":
                    badge(s, self.dock_rect(i), self.store.missed_unseen())
            self.status_bar(s, False)
            self.home_bar(s, False)
        else:
            self.current.draw(s)
            self.status_bar(s, self.current.light)
            self.home_bar(s, self.current.light)

    # --- input
    def rev(self):
        return self.modem.rev + self.bt.rev

    def banner_visible(self):
        c = self.modem.call
        return bool(c and c["status"] != "ended" and not isinstance(self.current, CallScreen))

    def tick(self):
        c = self.modem.call
        if c is None:
            return
        if c["status"] != "ended" and c["id"] != self.shown_call:
            self.shown_call = c["id"]
            self.open("call")
        if c["status"] == "ended" and time.time() - c["end_ts"] > 2.0:
            self.modem.clear_call()
            if isinstance(self.current, CallScreen):
                self.go_home()

    def handle(self, kind, x, y):
        if kind == "down" and y < STATUS_H and self.banner_visible():
            self.banner_tap = True
            return
        if self.banner_tap:
            if kind == "up":
                self.banner_tap = False
                self.open("call")
            return
        if kind == "down":
            self.start = (x, y)
            self.home_gesture = self.current is not None and y > H - 30
            if self.current is None:
                self.pressed = self.hit(x, y)
            elif not self.home_gesture:
                self.current.touch("down", x, y)
        elif kind == "move":
            if self.current is not None and not self.home_gesture:
                self.current.touch("move", x, y)
        elif kind == "up":
            sx, sy = self.start or (x, y)
            self.pressed = None
            if self.current is None:
                a = self.hit(sx, sy)
                if a and a == self.hit(x, y):
                    self.open(a)
            elif self.home_gesture:
                if sy - y > 20 or abs(y - sy) < 10:
                    self.go_home()
            else:
                self.current.touch("up", x, y)
            self.start = None

    def live(self):
        return self.current is not None and self.current.live

    def animated(self):
        return self.current is None or self.current.needs_tick


# -------------------------------------------------------------- main ------


def selftest():
    import tempfile
    global HOME, STATE_FILE
    HOME = tempfile.mkdtemp()
    STATE_FILE = os.path.join(HOME, "state.json")
    pygame.init()
    pygame.display.set_mode((W, H))
    init_fonts()
    fio = FakeIO()
    store = PhoneStore(os.path.join(HOME, "phone.json"))
    modem = Modem(store, io=fio, fast=True)
    bt = Bluetooth(fast=True)
    shell = Shell(modem, store, bt)
    shell.state["installed"] = [e["id"] for e in CATALOG]
    scr = new_surface()

    def wait(cond, secs=6.0):
        t = time.time()
        while time.time() - t < secs:
            shell.tick()
            if cond():
                return True
            time.sleep(0.05)
        return False

    def click(r):
        shell.handle("down", r.centerx, r.centery)
        shell.handle("up", r.centerx, r.centery)
        shell.draw(scr)

    assert wait(lambda: modem.present and modem.reg and modem.bars > 0), "modem init"
    shell.draw(scr)

    # every app draws, takes touches and swipes home
    for aid in ["store", "clock", "calc", "settings", "doodle", "snake", "pong", "blocks",
                "youtube", "google", "phone", "messages", "call", "bluetooth"]:
        shell.open(aid)
        for _ in range(40):
            shell.current.update(0.05)
            shell.draw(scr)
        for (k, x, y) in [("down", 240, 160), ("move", 260, 170), ("up", 260, 170),
                          ("down", 30, 100), ("up", 30, 100)]:
            shell.handle(k, x, y)
            shell.draw(scr)
        shell.handle("down", 240, 315)
        shell.handle("up", 240, 250)
        assert shell.current is None, aid + ": swipe-up home failed"
        shell.draw(scr)

    # --- outgoing call
    shell.open("phone")
    ph = shell.current
    ph.num = ""
    for ch in "5551234":
        click(ph.key_rect(ph.KEYS.index(ch)))
    assert ph.num == "5551234"
    click(ph.CALL_R)
    assert wait(lambda: modem.call and modem.call["status"] == "active"), "call never connected"
    assert isinstance(shell.current, CallScreen), "call screen did not open"
    shell.draw(scr)
    click(shell.current.HANG)
    assert modem.call["status"] == "ended"
    assert store.calls[-1]["kind"] == "out" and store.calls[-1]["num"] == "5551234"
    assert wait(lambda: modem.call is None), "call not cleared"
    assert shell.current is None

    # --- incoming call, answered, remote hangs up
    fio.ring("+15559998888")
    assert wait(lambda: modem.call and modem.call["status"] == "incoming")
    assert isinstance(shell.current, CallScreen)
    shell.draw(scr)
    click(shell.current.ANS)
    assert wait(lambda: modem.call and modem.call["status"] == "active"), "answer failed"
    shell.go_home()
    shell.draw(scr)
    assert shell.banner_visible()
    shell.handle("down", 200, 5)
    shell.handle("up", 200, 5)
    assert isinstance(shell.current, CallScreen), "banner tap failed"
    fio.remote_hangup()
    assert wait(lambda: modem.call and modem.call["status"] == "ended")
    assert store.calls[-1]["kind"] == "in"
    assert wait(lambda: modem.call is None)

    # --- missed call
    fio.ring("+15550001111")
    assert wait(lambda: modem.call and modem.call["status"] == "incoming")
    click(shell.current.DEC)
    assert store.calls[-1]["kind"] == "missed" and store.missed_unseen() == 1
    assert wait(lambda: modem.call is None)
    shell.draw(scr)

    # --- send a text with the on-screen keyboard
    shell.open("messages")
    ms = shell.current
    click(ms.NEW_R)
    assert ms.state == "compose" and ms.focus == "to"

    def typekey(ch):
        for r, lab, act in ms.kb.build():
            if act == ("c", ch):
                click(r)
                return
        raise AssertionError("no key " + ch)

    for ch in "5550100":
        typekey(ch)
    click(ms.BODY_R)
    for ch in "hi":
        typekey(ch)
    click(ms.SEND_R)
    assert ms.state == "thread", ms.state
    assert wait(lambda: store.msgs and store.msgs[-1]["status"] == "sent"), "sms not sent"
    assert fio.sent[-1] == ("5550100", "hi"), fio.sent
    shell.draw(scr)

    # --- receive a text
    fio.receive_sms("+15557776666", "yo")
    assert wait(lambda: any(m["dir"] == "in" for m in store.msgs)), "sms not received"
    assert store.unread() == 1 and fio.inbox == []
    shell.go_home()
    shell.draw(scr)
    shell.open("messages")
    ms.state = "list"
    shell.draw(scr)
    click(pygame.Rect(100, ms.TOP + 5, 20, 20))
    assert ms.state == "thread"
    shell.draw(scr)
    assert store.unread() == 0

    # --- bluetooth (only when a bluetoothctl, real or fake, is reachable)
    if bt.available:
        shell.open("bluetooth")
        bp = shell.current
        assert wait(lambda: bt.powered, 8), "bluetooth not powered"
        shell.draw(scr)
        click(bp.SCAN_R)
        assert wait(lambda: any(d["name"] == "Test Speaker" for d in bt.devs.values()), 15), "scan found nothing"
        shell.draw(scr)
        names = [d["name"] for m, d in bp.devs()]
        assert "Test Speaker" in names and "AA-BB-CC-DD-EE-02" not in names, names
        i = names.index("Test Speaker")
        click(bp.btn_rect(i))
        assert wait(lambda: any(d["name"] == "Test Speaker" and d["connected"] for d in bt.devs.values()), 20), "pair/connect failed"
        assert wait(lambda: not bt.busy)
        shell.draw(scr)
        i = [d["name"] for m, d in bp.devs()].index("Test Speaker")
        click(bp.btn_rect(i))
        assert wait(lambda: not any(d["connected"] for d in bt.devs.values()), 15), "disconnect failed"
        assert wait(lambda: not bt.busy)
        click(bp.PWR_R)
        assert wait(lambda: not bt.powered, 10), "power off failed"
        shell.draw(scr)
        bt.stop = True

    # --- touch calibration works for every panel orientation
    import itertools
    for swap, ix, iy in itertools.product((False, True), repeat=3):
        def raw_for(sx, sy):
            fx, fy = sx / float(W - 1), sy / float(H - 1)
            fx = 1 - fx if ix else fx
            fy = 1 - fy if iy else fy
            a, b = 200 + fx * 3700, 200 + fy * 3700
            return (b, a) if swap else (a, b)
        L, R, T, B = [raw_for(x, y) for x, y in cal_points()]
        cal = fit_cal(L, R, T, B)
        assert cal and cal["swap"] == swap, (swap, ix, iy, cal)
        for sx, sy in [(10, 10), (240, 160), (470, 310), (100, 250)]:
            gx, gy = apply_cal(cal, *raw_for(sx, sy))
            assert abs(gx - sx) <= 4 and abs(gy - sy) <= 4, (swap, ix, iy, (sx, sy), (gx, gy))
    assert fit_cal((100, 100), (110, 105), (100, 100), (105, 110)) is None, "tiny taps accepted"
    assert fit_cal((200, 200), (3900, 3900), (200, 200), (3900, 3900)) is None, "diagonal taps accepted"
    save_cal(cal)
    assert load_cal() == {"swap": cal["swap"], "x": [float(v) for v in cal["x"]], "y": [float(v) for v in cal["y"]]}
    shell.open("settings")
    shell.draw(scr)
    click(shell.current.btns["Calibrate"])
    assert shell.want_cal, "Calibrate button did nothing"
    shell.want_cal = False
    shell.go_home()

    # --- 32-bit framebuffer is handled too
    os.environ["PIOS_FB_BPP"] = "32"
    p32 = "/tmp/piOS_fbtest32.bin"
    with open(p32, "wb") as f:
        f.write(b"\0" * (W * H * 4))
    fb32 = FB(p32)
    assert fb32.bpp == 32 and fb32.stride == W * 4
    fb32.show(new_surface(32))
    del os.environ["PIOS_FB_BPP"]

    # persistence
    again = PhoneStore(os.path.join(HOME, "phone.json"))
    assert len(again.msgs) == len(store.msgs) and len(again.calls) == len(store.calls)

    # no-modem behaviour
    modem.present = False
    assert modem.dial("123") == "No modem connected"
    modem.send_sms("123", "x")
    assert store.msgs[-1]["status"] == "failed"
    modem.present = True
    modem.stop = True

    path = "/tmp/piOS_fbtest.bin"
    with open(path, "wb") as f:
        f.write(b"\0" * (W * H * 2))
    fb = FB(path)
    fb.show(scr)
    fb.show(scr)
    print("selftest OK")


def main():
    args = sys.argv[1:]

    def opt(name, default):
        return type(default)(args[args.index(name) + 1]) if name in args else default

    if "--selftest" in args:
        selftest()
        return
    window = "--window" in args
    pygame.init()
    pygame.font.init()
    pygame.display.set_mode((W, H))
    init_fonts()
    if window:
        screen, fb, touch = pygame.display.get_surface(), None, None
    else:
        fb = FB(opt("--fb", "/dev/fb1"))
        screen = new_surface(fb.bpp)
        touch = Touch(bool(opt("--swap-xy", 1)), bool(opt("--invert-x", 0)),
                      bool(opt("--invert-y", 1)), opt("--touch-dev", "") or None)
        if touch.ok and (touch.cal is None or "--recalibrate" in args):
            touch.cal = run_calibration(screen, fb, touch) or touch.cal
    store = PhoneStore(os.path.join(HOME, "phone.json"))
    port = opt("--modem-port", "")
    if not port:
        try:
            port = open(os.path.join(HOME, "modem.conf")).read().strip()
        except Exception:
            port = ""
    modem = Modem(store, io=FakeIO() if "--fake-modem" in args else None, port=port or None)
    bt = Bluetooth()
    shell = Shell(modem, store, bt)
    clock = pygame.time.Clock()
    last_sec, dirty, last_rev = -1, True, -1

    while True:
        dt = clock.tick(20 if shell.live() else 30) / 1000.0
        events = []
        if window:
            for e in pygame.event.get():
                if e.type == pygame.QUIT:
                    return
                if e.type == pygame.MOUSEBUTTONDOWN:
                    events.append(("down", e.pos[0], e.pos[1]))
                elif e.type == pygame.MOUSEMOTION and e.buttons[0]:
                    events.append(("move", e.pos[0], e.pos[1]))
                elif e.type == pygame.MOUSEBUTTONUP:
                    events.append(("up", e.pos[0], e.pos[1]))
        elif touch:
            events = touch.poll()
        if touch and shell.want_cal:
            shell.want_cal = False
            touch.cal = run_calibration(screen, fb, touch) or touch.cal
            events, dirty = [], True
        for ev in events:
            shell.handle(*ev)
            dirty = True
        shell.tick()
        if shell.rev() != last_rev:
            last_rev, dirty = shell.rev(), True
        if shell.live():
            shell.current.update(dt)
            dirty = True
        sec = int(time.time())
        if sec != last_sec and shell.animated():
            last_sec, dirty = sec, True
        if dirty:
            shell.draw(screen)
            if fb:
                fb.show(screen)
            else:
                pygame.display.flip()
            dirty = False


if __name__ == "__main__":
    main()

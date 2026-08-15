#!/bin/bash
#
# Armbian customize-image.sh — MINIMAL variant. Runs inside the rootfs
# chroot during build. Copied into framework/userpatches/customize-image.sh
# by 02-build-resolute.sh when invoked WITHOUT --desktop.
#
# Bakes the bare-minimum first-run UX into a CLI/headless image:
#   1. OrangePi5Plus repo + `orangepi-setup` symlink (the TTY wizard)
#   2. Orange Pi 5 Plus branded motd header (replaces Armbian default)
#   3. motd reminder telling the user to run `orangepi-setup`
#   4. consoleblank=0 baked into armbianEnv.txt so prompt text stays visible
#
# Does NOT install Plasma, HW video decode, kdialog wizard, or the boot-
# time auto-flip to graphical.target — those belong only to the desktop
# image. The minimal image stays at multi-user.target forever (correct
# for headless / server use).

set -e
export DEBIAN_FRONTEND=noninteractive

# --- 1. Bake in OrangePi5Plus repo + TTY orangepi-setup symlink ---
apt-get update
apt-get install -y --no-install-recommends git ca-certificates
git clone --depth=1 https://github.com/ULTIMATE215/OrangePi5Plus.git /usr/local/share/OrangePi5Plus
ln -sf /usr/local/share/OrangePi5Plus/03-setup.sh /usr/local/bin/orangepi-setup

# --- 1a0. PWM fan DT overlay ---
# Install a device-tree overlay that wires the pwm-fan node to PWM1
# and defines a 4-stage thermal policy (30/45/55/65 °C). Kernel-managed.
# Compiled at build time and placed in /boot/overlay-user/.
overlay_dir=/boot/overlay-user
mkdir -p "$overlay_dir"
header_dir="$(ls -d /usr/src/linux-headers-* 2>/dev/null | head -1)"
if [ -n "$header_dir" ] && [ -d "$header_dir/include" ]; then
    if cpp -nostdinc -undef -x assembler-with-cpp \
            -I "$header_dir/include" \
            -o /tmp/orangepi-5plus-pwm-fan.dts.preprocessed \
            /usr/local/share/OrangePi5Plus/fan-pwm-dts/orangepi-5plus-pwm-fan.dts \
        && dtc -@ -I dts -O dtb \
            -o "$overlay_dir/orangepi-5plus-pwm-fan.dtbo" \
            /tmp/orangepi-5plus-pwm-fan.dts.preprocessed; then
        echo "Fan DT overlay compiled: $overlay_dir/orangepi-5plus-pwm-fan.dtbo"
    else
        echo "WARN: Fan DT overlay compile failed — fan will use kernel defaults."
    fi
    rm -f /tmp/orangepi-5plus-pwm-fan.dts.preprocessed
else
    echo "WARN: no kernel headers tree — fan DT overlay not compiled."
fi
if [ -f /boot/armbianEnv.txt ]; then
    if grep -q '^user_overlays=' /boot/armbianEnv.txt; then
        if ! grep -q 'orangepi-5plus-pwm-fan' /boot/armbianEnv.txt; then
            sed -i 's|^user_overlays=\(.*\)$|user_overlays=\1 orangepi-5plus-pwm-fan|' /boot/armbianEnv.txt
        fi
    else
        echo 'user_overlays=orangepi-5plus-pwm-fan' >> /boot/armbianEnv.txt
    fi
fi

# --- 1a. RK3588 NPU stack (DKMS rknpu + librknnrt + DT overlay) ---
# Shared with the desktop image. See customize-image-npu.sh for the why.
# Tolerate failure (NPU is "nice to have" — see customize-image.sh).
bash /usr/local/share/OrangePi5Plus/customize-image-npu.sh || \
    echo "WARN: NPU stack install failed — image will boot without NPU support."

# --- 2. Disable kernel console blanking globally ---
# 03-setup.sh disables blanking via setterm at runtime, but TTY logins
# *before* the script runs can still go dark on slow boots. Belt-and-
# suspenders.
if [ -f /boot/armbianEnv.txt ]; then
    if ! grep -q "consoleblank=0" /boot/armbianEnv.txt; then
        sed -i 's|^extraargs=\(.*\)$|extraargs=\1 consoleblank=0|' /boot/armbianEnv.txt
    fi
fi

# --- 3. motd: replace Armbian banner with Orange Pi 5 Plus branding ---
# Same header the desktop image uses, kept consistent across flavors.
mkdir -p /etc/update-motd.d
cat > /etc/update-motd.d/10-armbian-header <<'HEADER'
#!/bin/sh
# Orange Pi 5 Plus branded motd header (overrides Armbian default).
distro="Ubuntu 26.04 (Resolute Raccoon)"
[ -r /etc/os-release ] && . /etc/os-release && distro="${PRETTY_NAME:-$distro}"
kernel="$(uname -r)"
host="$(hostname)"
upt="$(uptime -p 2>/dev/null | sed 's/^up //')"
ip4="$(hostname -I 2>/dev/null | awk '{print $1}')"

cat <<EOF

  ____                              ____  _   ____    ____
 / __ \\ _ __ __ _ _ __   __ _  ___ |  _ \\(_) | ___|  |  _ \\ _ __ ___
| |  | | '__/ _\` | '_ \\ / _\` |/ _ \\| |_) | | |___ \\  | |_) | '__/ _ \\
| |__| | | | (_| | | | | (_| |  __/|  __/| |  ___) | |  __/| | | (_) |
 \\____/|_|  \\__,_|_| |_|\\__, |\\___||_|   |_| |____/  |_|   |_|  \\___/
                        |___/

  Welcome to Orange Pi 5 Plus — Rockchip RK3588  (minimal image)

  System    : ${distro}
  Kernel    : ${kernel}
  Hostname  : ${host}
  IPv4      : ${ip4:-<not assigned>}
  Uptime    : ${upt:-just booted}

EOF
HEADER
chmod +x /etc/update-motd.d/10-armbian-header

# Suppress Armbian's other branded motd fragments.
for f in /etc/update-motd.d/30-armbian-sysinfo /etc/update-motd.d/35-armbian-tips; do
    [ -f "$f" ] && chmod -x "$f"
done

# --- 4. motd: setup reminder until orangepi-setup is run ---
cat > /etc/update-motd.d/99-orangepi-setup <<'MOTD'
#!/bin/sh
# Suppress once any user's home (or root's) has the setup-done flag.
for f in /home/*/.opi5plus-setup-done /root/.opi5plus-setup-done; do
    [ -f "$f" ] && exit 0
done
cat <<EOF
+--------------------------------------------------------------------+
|  First-time setup not yet completed.                               |
|                                                                    |
|  Run:    orangepi-setup                                            |
|                                                                    |
|  Six prompts: Install/auto-start Plasma, migrate root to NVMe,     |
|  put u-boot in SPI flash, install hardware video decode, and       |
|  optionally compensate for HDMI overscan.                          |
+--------------------------------------------------------------------+

EOF
MOTD
chmod +x /etc/update-motd.d/99-orangepi-setup

apt-get clean
exit 0

#!/bin/bash

set -ouex pipefail

# Copy the contents of system_files/ of the git repo to /
cp -avf "/ctx/system_files"/. /

### Install packages

# Packages can be installed from any enabled yum repo on the image.
# RPMfusion repos are available by default in ublue main images
# List of rpmfusion packages can be found here:
# https://mirrors.rpmfusion.org/mirrorlist?path=free/fedora/updates/43/x86_64/repoview/index.html&protocol=https&redirect=1

# this installs packages from fedora repos
dnf5 install -y --allowerasing tuned-gui tuned-ppd earlyoom
dnf5 install -y firefox tmux kitty krita keepassxc libreoffice libreoffice-langpack-en audacious gamemode java-latest-openjdk kdenlive irqbalance cava cheat cowsay opendoas kdotool rust cargo webkitgtk6.0 SDL3 libcurl-devel libxkbcommon-devel vulkan-loader

# installs packages from terra repos
dnf5 install -y --enablerepo=terra discord prismlauncher peazip-qt6 superfile opencode-cli opencode-cli-bash-completion opencode-cli-fish-completion

# this installs fonts from fedora or terra repos
dnf5 install -y --enablerepo=terra rsms-inter-fonts meslo-nerd-fonts adobe-source-code-pro-fonts adobe-source-code-vf-fonts adobe-source-sans-pro-fonts adobe-source-serif-pro-fonts inconsolata-nerd-fonts inconsolatago-nerd-fonts inconsolatalgc-nerd-fonts

### Bluetooth: replace Terra's BlueZ 5.87 snapshot with Fedora 5.88+
# Terra's terra-bluez 5.87 has the A2DP remote-SEP cache regression fixed by
# BlueZ commit b7d71e5 in 5.88. Terra's subpackages conflict with Fedora's,
# so replace the whole family in a single transaction.
mapfile -t terra_bluez_pkgs < <(rpm -qa --qf '%{NAME}\n' 'terra-bluez*' | sort -u)

for pkg in "${terra_bluez_pkgs[@]}" bluez bluez-libs bluez-cups bluez-obexd; do
    dnf5 versionlock delete "${pkg}" || true
done

dnf5 install -y --allowerasing bluez bluez-libs bluez-cups bluez-obexd

# Safety net: remove any Terra leftovers the transaction didn't erase.
mapfile -t leftover < <(rpm -qa --qf '%{NAME}\n' 'terra-bluez*' | sort -u)
if (( ${#leftover[@]} )); then
    dnf5 remove -y "${leftover[@]}"
fi

# Enforce a floor, not an exact pin, so later Fedora updates still apply.
VL=/etc/dnf/versionlock.toml
if [[ ! -s "${VL}" ]]; then
    echo 'version = "1.0"' > "${VL}"
fi
if ! grep -q '^# nitro-bazzite: BlueZ >= 5.88$' "${VL}"; then
    {
        echo '# nitro-bazzite: BlueZ >= 5.88'
        for pkg in bluez bluez-libs bluez-cups bluez-obexd; do
            cat <<EOF

[[packages]]
name = "${pkg}"
comment = "nitro-bazzite: A2DP remote SEP cache fix (b7d71e5)"
[[packages.conditions]]
key = "evr"
comparator = ">="
value = "5.88"
EOF
        done
    } >> "${VL}"
fi

dnf5 upgrade -y bluez bluez-libs bluez-cups bluez-obexd

BLUEZ_VERSION="$(rpm -q --qf '%{VERSION}\n' bluez)"
if [[ "$(printf '%s\n5.88\n' "${BLUEZ_VERSION}" | sort -V | head -n1)" != "5.88" ]]; then
    echo "BlueZ ${BLUEZ_VERSION} is older than 5.88; aborting"
    exit 1
fi
if rpm -qa 'terra-bluez*' | grep -q .; then
    echo "terra-bluez packages are still installed; aborting"
    exit 1
fi

### Bluetooth: rebuild bluetoothd without advertising "tx-timestamping"
# PipeWire only enables SO_TIMESTAMPING on the A2DP socket when BlueZ lists
# "tx-timestamping" in org.bluez.Media1.SupportedFeatures. If BlueZ stops
# advertising it, PipeWire skips the completion-report path that logs
# "Missing completion reports for packet".
# The patch only touches profiles/audio/media.c, which is compiled into the
# bluetoothd daemon alone. So we build Fedora's bluez source with the patch and
# swap ONLY that one binary. No RPM transaction, so nothing gets erased
# (a transaction can pull out multilib bluez-libs.i686 and everything that
# needs it, like pipewire-libs and Steam).
# The .patch is generated from the real source at build time, and the build
# aborts loudly if the code doesn't look like what we expect.

BLUEZ_ORIG_PWD="${PWD}"
BLUEZ_TOPDIR=/tmp/bluez-rpmbuild
BLUEZ_SRCROOT=/tmp/bluez-src
rm -rf "${BLUEZ_TOPDIR}" "${BLUEZ_SRCROOT}"
mkdir -p "${BLUEZ_TOPDIR}"/{SOURCES,SPECS,SRPMS,RPMS,BUILD,BUILDROOT} "${BLUEZ_SRCROOT}"

dnf5 install -y rpm-build rpmdevtools dnf5-plugins gcc make perl diffutils

# 1. Get Fedora's bluez source RPM (source repos are disabled by default)
cd /tmp
rm -f /tmp/bluez-*.src.rpm
dnf5 download -y --srpm bluez --enable-repo=fedora-source --enable-repo=updates-source \
  || dnf5 download -y --source bluez --enable-repo=fedora-source --enable-repo=updates-source
SRPM="$(ls /tmp/bluez-*.src.rpm | head -n1)"
[[ -n "${SRPM}" ]] || { echo "bluez source RPM not found; aborting"; exit 1; }

# The source must match the installed bluez, or we'd swap in a mismatched daemon
SRPM_VERSION="$(rpm -qp --qf '%{VERSION}\n' "${SRPM}")"
INSTALLED_VERSION="$(rpm -q --qf '%{VERSION}\n' bluez)"
if [[ "${SRPM_VERSION}" != "${INSTALLED_VERSION}" ]]; then
    echo "bluez source ${SRPM_VERSION} != installed bluez ${INSTALLED_VERSION}; aborting"
    exit 1
fi
rpm --define "_topdir ${BLUEZ_TOPDIR}" -ivh "${SRPM}"

SPEC="${BLUEZ_TOPDIR}/SPECS/bluez.spec"
dnf5 builddep -y "${SPEC}"

# 2. Generate the patch from the real source
tar -xf "${BLUEZ_TOPDIR}"/SOURCES/bluez-*.tar.* -C "${BLUEZ_SRCROOT}"
SRCDIR="$(find "${BLUEZ_SRCROOT}" -mindepth 1 -maxdepth 1 -type d | head -n1)"
cp -a "${SRCDIR}" "${SRCDIR}.orig"

MEDIA_C="${SRCDIR}/profiles/audio/media.c"
if ! grep -q 'tx-timestamping' "${MEDIA_C}"; then
    echo "tx-timestamping not found in media.c; BlueZ source changed, aborting"
    exit 1
fi

# Make the feature probe always report "unsupported"
perl -0pi -e 's/return adapter->so_timestamping & SOF_TIMESTAMPING_TX_SOFTWARE;/return false;/' "${MEDIA_C}"

PATCH_FILE="${BLUEZ_TOPDIR}/SOURCES/bluez-no-tx-timestamping.patch"
diff -u --label a/profiles/audio/media.c --label b/profiles/audio/media.c \
    "${SRCDIR}.orig/profiles/audio/media.c" "${MEDIA_C}" > "${PATCH_FILE}" || true
if [[ ! -s "${PATCH_FILE}" ]]; then
    echo "Patch is empty: the expected 'return ...SOF_TIMESTAMPING_TX_SOFTWARE;' line wasn't found."
    echo "Inspect probe_tx_timestamping() in profiles/audio/media.c and adjust the perl line."
    exit 1
fi
echo "---- generated patch ----"
cat "${PATCH_FILE}"

# 3. Add the patch to the spec
if ! grep -q '^%autosetup' "${SPEC}"; then
    echo "bluez.spec doesn't use %autosetup, so Patch tags won't auto-apply; aborting"
    exit 1
fi
sed -i '0,/^Source0:/s//Patch9999: bluez-no-tx-timestamping.patch\nSource0:/' "${SPEC}"

# 4. Compile only (prep + build, no packaging)
rpmbuild --define "_topdir ${BLUEZ_TOPDIR}" -bc "${SPEC}"

# 5. Swap ONLY the bluetoothd binary
NEW_BLUETOOTHD=""
while IFS= read -r candidate; do
    if head -c4 "${candidate}" | grep -q 'ELF'; then
        NEW_BLUETOOTHD="${candidate}"
        break
    fi
done < <(find "${BLUEZ_TOPDIR}/BUILD" -name bluetoothd -type f)
[[ -n "${NEW_BLUETOOTHD}" ]] || { echo "compiled bluetoothd binary not found; aborting"; exit 1; }

BLUETOOTHD="$(rpm -ql bluez | grep -E '/bluetoothd$' | head -n1)"
[[ -x "${BLUETOOTHD}" ]] || { echo "installed bluetoothd not found; aborting"; exit 1; }

install -m0755 "${NEW_BLUETOOTHD}" "${BLUETOOTHD}"
"${BLUETOOTHD}" --version

rm -rf "${BLUEZ_TOPDIR}" "${BLUEZ_SRCROOT}" /tmp/bluez-*.src.rpm
cd "${BLUEZ_ORIG_PWD}"

# After booting the new image, verify with:
#   busctl get-property org.bluez /org/bluez/hci0 org.bluez.Media1 SupportedFeatures
# Expected: "as 0"  (before the patch it printed: as 1 "tx-timestamping")

# enable bluetooth bluez service
systemctl enable bluetooth

# removes firefox from flatpak and self-disables the script itself next reboot
LIST=/usr/share/ublue-os/bazzite/flatpak/install
if [ -f "$LIST" ]; then
  sed -i '/org\.mozilla\.firefox/d' "$LIST"
fi

cat > /usr/bin/remove-default-flatpaks <<'EOF'
#!/usr/bin/env bash
for app in org.mozilla.firefox; do
  if flatpak list --system --app --columns=application | grep -qx "$app"; then
    flatpak uninstall --system --noninteractive "$app"
  fi
done
mkdir -p /var/lib/remove-default-flatpaks
touch /var/lib/remove-default-flatpaks/done
EOF
chmod 755 /usr/bin/remove-default-flatpaks

cat > /usr/lib/systemd/system/remove-default-flatpaks.service <<'EOF'
[Unit]
Description=Remove unwanted default flatpaks (one time)
After=bazzite-flatpak-manager.service
ConditionPathExists=!/var/lib/remove-default-flatpaks/done

[Service]
Type=oneshot
ExecStart=/usr/bin/remove-default-flatpaks

[Install]
WantedBy=multi-user.target
EOF

systemctl enable remove-default-flatpaks.service

cat > /usr/bin/remove-default-flatpaks <<'EOF'
#!/usr/bin/env bash
for app in org.mozilla.firefox; do
  if flatpak list --system --app --columns=application | grep -qx "$app"; then
    flatpak uninstall --system --noninteractive "$app"
  fi
done
mkdir -p /var/lib/remove-default-flatpaks
touch /var/lib/remove-default-flatpaks/done
systemctl disable --no-reload remove-default-flatpaks.service || true
EOF
chmod 755 /usr/bin/remove-default-flatpaks

# Use a COPR Example:
#
# dnf5 -y copr enable ublue-os/staging
# dnf5 -y install package
# Disable COPRs so they don't end up enabled on the final image:
# dnf5 -y copr disable ublue-os/staging

#### Example for enabling a System Unit File
systemctl enable podman.socket tuned tuned-ppd earlyoom irqbalance sched-cgroup-mode

### Linuwu-Sense driver built and signed against the kernel inside this image
LINUWU_COMMIT="4483b6c38b9bb963ac9ada9ca476578e0c63cc08"

KVER="$(ls -1 /usr/lib/modules)"
if [[ "$(wc -l <<< "${KVER}")" -ne 1 ]]; then
    echo "Expected exactly one kernel in /usr/lib/modules, found: ${KVER}"
    exit 1
fi
if [[ ! -d "/usr/src/kernels/${KVER}" ]]; then
    echo "kernel-devel for ${KVER} not found"
    exit 1
fi

SIGN_KEY=/run/secrets/linuwu_key
SIGN_CERT=/usr/share/linuwu/linuwu-signing.der
[[ -f "${SIGN_KEY}" ]] || { echo "linuwu_key secret is missing"; exit 1; }
[[ -f "${SIGN_CERT}" ]] || { echo "public cert is missing from the image"; exit 1; }

mkdir -p /tmp/linuwu
curl -fsSL "https://github.com/0x7375646F/Linuwu-Sense/archive/${LINUWU_COMMIT}.tar.gz" \
    | tar -xz -C /tmp/linuwu --strip-components=1

(cd /tmp/linuwu && make KVER="${KVER}" KDIR="/usr/src/kernels/${KVER}")

"/usr/src/kernels/${KVER}/scripts/sign-file" sha256 "${SIGN_KEY}" "${SIGN_CERT}" /tmp/linuwu/src/linuwu_sense.ko
SIGNER="$(modinfo -F signer /tmp/linuwu/src/linuwu_sense.ko)"
echo "Module signer: ${SIGNER}"
[[ -n "${SIGNER}" ]] || { echo "module is not signed"; exit 1; }

install -Dm0644 /tmp/linuwu/src/linuwu_sense.ko "/usr/lib/modules/${KVER}/extra/linuwu_sense.ko"
depmod -a "${KVER}"
modinfo -k "${KVER}" -F vermagic linuwu_sense
rm -rf /tmp/linuwu

### Temperature-based fan control service
chmod 0755 /usr/libexec/linuwu-fan-control
bash -n /usr/libexec/linuwu-fan-control
systemctl enable linuwu-fan-control.service

### nvdriver (QuixiAI/nvdriver) https://github.com/QuixiAI/nvdriver/: EXPERIMENTAL, build + sign only
# Paste this AFTER the Linuwu-Sense section of build.sh. It reuses KVER,
# SIGN_KEY and SIGN_CERT from there, and inherits `set -ouex pipefail`.
#
# The modules go to /usr/lib/nvdriver/, NOT /usr/lib/modules/. That means
# depmod never indexes them, so nothing can autoload nvidia_rs at boot.

NVDRIVER_COMMIT="33ff608a884fad3d16b41701ae23a78fa357ca4d" # COMMIT: Add MIT LICENSE and unify repository SPDX/Cargo/module licensing
[[ "${NVDRIVER_COMMIT}" =~ ^[0-9a-f]{40}$ ]] || { echo "set NVDRIVER_COMMIT to a full 40-char sha"; exit 1; }

# Rust toolchain lives in /tmp so none of it ends up in the final image.
# Fedora's rust/cargo has no x86_64-unknown-none target, so use rustup.
export RUSTUP_HOME=/tmp/nvdriver-rustup
export CARGO_HOME=/tmp/nvdriver-cargo
export RUSTC_BOOTSTRAP=1
export PATH="${CARGO_HOME}/bin:${PATH}"
dnf5 install -y rustup

rm -rf /tmp/nvdriver && mkdir -p /tmp/nvdriver
curl -fsSL "https://github.com/QuixiAI/nvdriver/archive/${NVDRIVER_COMMIT}.tar.gz" \
    | tar -xz -C /tmp/nvdriver --strip-components=1
# newer kernels removed drm_driver.date; the field is cosmetic
sed -i '/^[[:space:]]*\.date[[:space:]]*=/d' /tmp/nvdriver/kernel-open/nvidia-drm/nvidia_rs_drm.c

KDIR="/usr/src/kernels/${KVER}"

(
    cd /tmp/nvdriver
    rustup-init -y --profile minimal --default-toolchain none --no-modify-path
    rustup toolchain install                # installs what rust-toolchain.toml pins (rustup >= 1.28)
    rustup target add x86_64-unknown-none

    # The build container's `uname -r` is NOT the image's kernel, so point
    # everything at the image's kernel-devel. Extra vars are harmless if the
    # Makefile ignores them; the vermagic check below catches a wrong build.
    MAKE_VARS=(KVER="${KVER}" KDIR="${KDIR}" SYSSRC="${KDIR}" KERNEL_UNAME="${KVER}")
    make "${MAKE_VARS[@]}" modules
    make "${MAKE_VARS[@]}" uvm-bridge
    make "${MAKE_VARS[@]}" modeset-bridge
)

NVDRIVER_KOS=(
    /tmp/nvdriver/kernel-open/nvidia_rs.ko
    /tmp/nvdriver/kernel-open/uvm_bridge/nvidia_rs_uvm_bridge.ko
    /tmp/nvdriver/kernel-open/modeset_bridge/nvidia_rs_modeset_bridge.ko
)

for ko in "${NVDRIVER_KOS[@]}"; do
    [[ -f "${ko}" ]] || { echo "missing ${ko}"; exit 1; }

    # Must be built for the image's kernel, not the build container's
    VERMAGIC="$(modinfo -F vermagic "${ko}")"
    [[ "${VERMAGIC}" == "${KVER}"* ]] || { echo "${ko} vermagic '${VERMAGIC}' != ${KVER}"; exit 1; }

    "${KDIR}/scripts/sign-file" sha256 "${SIGN_KEY}" "${SIGN_CERT}" "${ko}"
    [[ -n "$(modinfo -F signer "${ko}")" ]] || { echo "${ko} is not signed"; exit 1; }

    install -Dm0644 "${ko}" "/usr/lib/nvdriver/$(basename "${ko}")"
done

# The bridges are built against the STOCK nvidia modules (CONFIG_MODVERSIONS),
# so print the stock version. Warn only, since I don't know what Bazzite ships.
STOCK_NV="$(find "/usr/lib/modules/${KVER}" -name 'nvidia.ko*' | head -n1 || true)"
if [[ -n "${STOCK_NV}" ]]; then
    echo "Stock nvidia module version: $(modinfo -F version "${STOCK_NV}")"
    echo "nvdriver README benchmarks against 580.178.04; mismatch = bridges may not line up"
fi

# NOTE: deliberately no depmod and no modprobe.d/blacklist changes.
rm -rf /tmp/nvdriver /tmp/nvdriver-rustup /tmp/nvdriver-cargo

# enable terra repo permanently
dnf5 config-manager setopt terra.enabled=1

# Wrapper scripts (moved)
chmod 0755 /usr/bin/prime-run
chmod 0755 /usr/bin/zink-nvidia-run
chmod 0755 /usr/bin/zink-run

# update flatpak packages daily
systemctl enable flatpak-update.timer

# gamemode user things (not uncommenting one of these, its just a hint for the next user `systemctl reboot`)
# if installed for the first time do:
# grep -E '^plugdev:' /usr/lib/group | sudo tee -a /etc/group
# grep -E '^gamemode:' /usr/lib/group | sudo tee -a /etc/group
# sudo usermod -aG plugdev,gamemode $USER


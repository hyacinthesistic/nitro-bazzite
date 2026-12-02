#!/bin/bash
# EXPERIMENTAL: replace the Bazzite kernel with bieszczaders/kernel-cachyos
# and bring NVIDIA back for it (negativo17 userspace + dkms-nvidia, signed with your key).
# Adapted from zebcarnell/bazzite-cachyos (files/scripts/install-cachyos-kernel.sh),
# which itself adapts sihawken/cachyos-kernel-bazzite-dx.
#
# Put this next to build.sh and call it RIGHT AFTER the `cp -avf /ctx/system_files` line
# (it needs /usr/share/linuwu/linuwu-signing.der) and BEFORE the Linuwu-Sense section:
#
#     bash /ctx/cachyos-kernel.sh
#
# Do NOT wrap the call in `|| echo ...`. A half-swapped image must fail the build.
set -ouex pipefail

# Automatically detect the latest version of NVIDIA
NV_VER="$(dnf5 repoquery --enable-repo=fedora-nvidia --latest-limit=1 --qf '%{version}\n' dkms-nvidia | sort -V | tail -n1)"
<<<<<<< HEAD:build_files/cachyos-kernel.sh
=======

# 1 = Clang ThinLTO kernel (kernel-cachyos-lto), 0 = GCC kernel (kernel-cachyos)
CACHYOS_LTO=1
if [[ "${CACHYOS_LTO}" == "1" ]]; then
    KCOPR=bieszczaders/kernel-cachyos-lto
    KPKG=kernel-cachyos-lto
else
    KCOPR=bieszczaders/kernel-cachyos
    KPKG=kernel-cachyos
fi
>>>>>>> cachyos-lto-test:build_files/cachyos-kernel-lto.sh

# Reuses the Linuwu key/cert to sign the kernel AND the NVIDIA modules.
SIGN_KEY=/run/secrets/linuwu_key
SIGN_CERT=/usr/share/linuwu/linuwu-signing.der
[[ -f "${SIGN_KEY}" ]]  || { echo "linuwu_key secret is missing"; exit 1; }
[[ -f "${SIGN_CERT}" ]] || { echo "public cert is missing from the image"; exit 1; }

echo ">>> Kernel-related packages before the swap (read this in the build log)"
rpm -qa 'kernel*' 'kmod*' 'akmod*' | sort || true

echo ">>> Stubbing rpm-ostree + dracut kernel-install hooks"
pushd /usr/lib/kernel/install.d
mv 05-rpmostree.install 05-rpmostree.install.bak
mv 50-dracut.install 50-dracut.install.bak
printf '%s\n' '#!/bin/sh' 'exit 0' > 05-rpmostree.install
printf '%s\n' '#!/bin/sh' 'exit 0' > 50-dracut.install
chmod +x 05-rpmostree.install 50-dracut.install
popd

dnf5 install -y dnf5-plugins sbsigntools
dnf5 -y copr enable "${KCOPR}"

echo ">>> Removing stock kernel packages"
# This also removes everything depending on them (kmod-nvidia, nvidia-driver, ublue akmods...).
dnf5 -y remove \
  kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra \
  kernel-devel kernel-devel-matched

rm -rf /usr/lib/modules/*

echo ">>> Installing kernel-cachyos"
dnf5 -y install --allowerasing "${KPKG}" "${KPKG}-devel-matched"

dnf5 -y copr disable "${KCOPR}"

echo ">>> Restoring kernel-install hooks"
pushd /usr/lib/kernel/install.d
mv -f 05-rpmostree.install.bak 05-rpmostree.install
mv -f 50-dracut.install.bak 50-dracut.install
popd

# Read the version from disk instead of guessing it from `dnf list`
check_one_kernel() {
    KVER="$(ls -1 /usr/lib/modules)"
    if [[ "$(wc -l <<< "${KVER}")" -ne 1 ]]; then
        echo "Expected exactly one kernel in /usr/lib/modules, found: ${KVER}"
        exit 1
    fi
}
check_one_kernel
[[ "${KVER}" == *cachy* ]] || { echo "kernel '${KVER}' is not a CachyOS kernel"; exit 1; }
if [[ "${CACHYOS_LTO}" == "1" && "${KVER}" != *lto* ]]; then echo "expected an LTO kernel, got ${KVER}"; exit 1; fi
if [[ "${CACHYOS_LTO}" != "1" && "${KVER}" == *lto* ]]; then echo "expected a GCC kernel, got ${KVER}"; exit 1; fi
KDIR="/usr/src/kernels/${KVER}"
[[ -d "${KDIR}" ]] || { echo "kernel-devel for ${KVER} is missing"; exit 1; }
VMLINUZ="/usr/lib/modules/${KVER}/vmlinuz"
[[ -f "${VMLINUZ}" ]] || { echo "${VMLINUZ} not found"; exit 1; }
echo "    Kernel version: ${KVER}"

echo ">>> Signing vmlinuz for Secure Boot"
openssl x509 -inform DER -in "${SIGN_CERT}" -out /tmp/kernel-signing.pem
sbsign --key "${SIGN_KEY}" --cert /tmp/kernel-signing.pem --output /tmp/vmlinuz.signed "${VMLINUZ}"
sbverify --cert /tmp/kernel-signing.pem /tmp/vmlinuz.signed
install -m 0755 /tmp/vmlinuz.signed "${VMLINUZ}"
rm -f /tmp/vmlinuz.signed /tmp/kernel-signing.pem

# ---------------------------------------------------------------------------
# PHASE 2: NVIDIA for the CachyOS kernel (negativo17 userspace + dkms-nvidia)
# The repo is already on the image but disabled: /usr/share/dnf5/repos.d/negativo17-fedora-nvidia.repo
# ---------------------------------------------------------------------------
echo ">>> Reinstalling NVIDIA userspace + dkms-nvidia (${NV_VER})"
# dkms-nvidia's %post runs DKMS for the CI runner's kernel (uname -r), which has no headers here
# (exit status 21 fails the whole transaction). Install the DKMS pieces without scriptlets and
# register/build them ourselves below against the CachyOS kernel.
dnf5 -y install --enable-repo=fedora-nvidia --setopt=tsflags=noscripts dkms dkms-nvidia

# everything else with normal scriptlets (nvidia-kmod is satisfied by dkms-nvidia)
dnf5 -y install --enable-repo=fedora-nvidia \
  nvidia-driver nvidia-driver-cuda nvidia-settings nvidia-xconfig xorg-x11-nvidia

INSTALLED_NV="$(rpm -q --qf '%{VERSION}\n' nvidia-driver)"
[[ "${INSTALLED_NV}" == "${NV_VER}" ]] || { echo "nvidia-driver is ${INSTALLED_NV}, expected ${NV_VER}"; exit 1; }
INSTALLED_DKMS_NV="$(rpm -q --qf '%{VERSION}\n' dkms-nvidia)"
[[ "${INSTALLED_DKMS_NV}" == "${NV_VER}" ]] || { echo "dkms-nvidia is ${INSTALLED_DKMS_NV}, expected ${NV_VER}"; exit 1; }

# Installing dkms must not have pulled a stock kernel back in
check_one_kernel
if rpm -q kernel-core; then echo "a stock kernel-core was pulled in; aborting"; exit 1; fi

if [[ "${CACHYOS_LTO}" == "1" ]]; then
    # modules for a Clang-built kernel must be built with Clang too; kbuild reads LLVM=1 from the environment
    dnf5 -y install clang llvm lld
    export LLVM=1
fi

echo ">>> Building NVIDIA modules with DKMS for ${KVER}, signed with the Linuwu key"
mkdir -p /etc/dkms/framework.conf.d
cat > /etc/dkms/framework.conf.d/10-nitro-signing.conf <<EOF
mok_signing_key="${SIGN_KEY}"
mok_certificate="${SIGN_CERT}"
EOF

dkms add -m nvidia -v "${NV_VER}" || true   # may already be added by the package scriptlet
if ! dkms build -m nvidia -v "${NV_VER}" -k "${KVER}" --kernelsourcedir "${KDIR}"; then
    cat "/var/lib/dkms/nvidia/${NV_VER}/${KVER}/x86_64/log/make.log" || true
    exit 1
fi
dkms install -m nvidia -v "${NV_VER}" -k "${KVER}" --kernelsourcedir "${KDIR}"
dkms status

# Every nvidia module must exist and be signed
mapfile -t NV_KOS < <(find "/usr/lib/modules/${KVER}" -name 'nvidia*.ko*' -type f)
(( ${#NV_KOS[@]} )) || { echo "no nvidia modules were built"; exit 1; }
for ko in "${NV_KOS[@]}"; do
    VERMAGIC="$(modinfo -F vermagic "${ko}")"
    [[ "${VERMAGIC}" == "${KVER}"* ]] || { echo "${ko} vermagic '${VERMAGIC}' != ${KVER}"; exit 1; }
    [[ -n "$(modinfo -F signer "${ko}")" ]] || { echo "${ko} is not signed"; exit 1; }
    echo "    ok: ${ko} ($(modinfo -F signer "${ko}"))"
done

# Don't ship the signing config or DKMS build trees in the image
rm -f /etc/dkms/framework.conf.d/10-nitro-signing.conf
rm -rf /var/lib/dkms

# ---------------------------------------------------------------------------
# NOT restored: the ublue akmods (xone, openrazer, v4l2loopback, ...). They were
# prebuilt per kernel, so each one needs its own build if you want it back.
# ---------------------------------------------------------------------------

echo ">>> depmod + initramfs for ${KVER}"
depmod -a "${KVER}"
export DRACUT_NO_XATTR=1

# keep Linuwu's modules-load.d file out of the initramfs (the module isn't built yet)
LCONF=/usr/lib/modules-load.d/linuwu-sense.conf
if [[ -f "${LCONF}" ]]; then mv "${LCONF}" /tmp/linuwu-sense.conf.bak; fi

/usr/bin/dracut \
  --no-hostonly \
  --kver "${KVER}" \
  --reproducible \
  -v \
  --add ostree \
  -f "/usr/lib/modules/${KVER}/initramfs.img"
chmod 0600 "/usr/lib/modules/${KVER}/initramfs.img"

if [[ -f /tmp/linuwu-sense.conf.bak ]]; then mv /tmp/linuwu-sense.conf.bak "${LCONF}"; fi

echo ">>> CachyOS kernel ${KVER} installed and signed, NVIDIA ${NV_VER} built and signed"

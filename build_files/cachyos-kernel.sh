#!/bin/bash
# EXPERIMENTAL: replace the Bazzite kernel with bieszczaders/kernel-cachyos.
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

# Reuses the Linuwu key/cert to sign the kernel. If shim rejects it
# ("bad shim signature" at boot), make a separate kernel-signing key and enroll it.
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
dnf5 -y copr enable bieszczaders/kernel-cachyos

echo ">>> Removing stock kernel packages"
# WARNING: dnf also removes packages that depend on these (kmod-nvidia etc.).
# The transaction summary in the log shows exactly what got dragged out.
dnf5 -y remove \
  kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra \
  kernel-devel kernel-devel-matched

# Stale module trees confuse depmod later
rm -rf /usr/lib/modules/*

echo ">>> Installing kernel-cachyos"
dnf5 -y install --allowerasing kernel-cachyos kernel-cachyos-devel-matched

# Don't leave the COPR enabled on the final image
dnf5 -y copr disable bieszczaders/kernel-cachyos

echo ">>> Restoring kernel-install hooks"
pushd /usr/lib/kernel/install.d
mv -f 05-rpmostree.install.bak 05-rpmostree.install
mv -f 50-dracut.install.bak 50-dracut.install
popd

# Read the version from disk instead of guessing it from `dnf list`
KVER="$(ls -1 /usr/lib/modules)"
if [[ "$(wc -l <<< "${KVER}")" -ne 1 ]]; then
    echo "Expected exactly one kernel in /usr/lib/modules, found: ${KVER}"
    exit 1
fi
[[ "${KVER}" == *cachy* ]] || { echo "kernel '${KVER}' is not a CachyOS kernel"; exit 1; }
[[ -d "/usr/src/kernels/${KVER}" ]] || { echo "kernel-devel for ${KVER} is missing"; exit 1; }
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
# TODO (phase 2, NOT done): NVIDIA kernel modules for ${KVER}, signed, and
# NVIDIA userspace packages reinstalled if the removal above cascaded into them.
# Do this BEFORE the dracut step below if the NVIDIA modules need to be in the
# initramfs (check /usr/lib/dracut/dracut.conf.d/ in the base image).
# ---------------------------------------------------------------------------

echo ">>> depmod + initramfs for ${KVER}"
depmod -a "${KVER}"
export DRACUT_NO_XATTR=1
/usr/bin/dracut \
  --no-hostonly \
  --kver "${KVER}" \
  --reproducible \
  -v \
  --add ostree \
  -f "/usr/lib/modules/${KVER}/initramfs.img"
chmod 0600 "/usr/lib/modules/${KVER}/initramfs.img"

echo ">>> CachyOS kernel ${KVER} installed and signed"

#!/bin/bash
# Citrix Workspace app (ICAClient) baked into the image.
#
# Two problems to solve here:
#
# 1. Citrix's download page requires clicking through a EULA, so the RPM has
#    no stable, scriptable URL. We host the RPM ourselves and download it at
#    build time from CITRIX_RPM_URL (see README section below on how to
#    publish it as a GitHub Release asset).
#
# 2. The RPM installs into /opt/Citrix. On bootc, /opt -> /var/opt, and /var
#    is *machine state*, not image content: it is populated once on first
#    install and never touched by `bootc upgrade`/`switch` again. Anything the
#    image leaves in /var/opt would be missing after the rebase. So we move it
#    to /usr/lib/opt (immutable image content, same trick rpm-ostree uses for
#    layered packages) and let a tmpfiles.d rule
#    (system_files/usr/lib/tmpfiles.d/citrix.conf) recreate the
#    /var/opt/Citrix symlink every boot.
set -ouex pipefail

# Where to fetch the RPM. Download "Citrix Workspace app for Linux, RPM,
# x86_64 (RHEL-based)" from https://www.citrix.com/downloads/workspace-app/linux/
# then publish it as a GitHub Release asset with a version-less filename, so
# this URL stays valid when you upgrade Citrix later:
#   cp ICAClient-rhel-*-0.x86_64.rpm ICAClient-rhel-x86_64.rpm   # e.g. ICAClient-rhel-gcc-8-26.04.10.1-0.x86_64.rpm
#   gh release create citrix ICAClient-rhel-x86_64.rpm --title "Citrix Workspace RPM" --notes "RPM consumed by the image build"
# To upgrade: gh release upload citrix ICAClient-rhel-x86_64.rpm --clobber
CITRIX_RPM_URL="${CITRIX_RPM_URL:-https://github.com/Yamatino/yamazitte/releases/download/citrix/ICAClient-rhel-x86_64.rpm}"

# To build without Citrix, rename this file to 20-citrix.sh.disabled
# (build.sh only runs NN-*.sh).

# /tmp is a tmpfs mount in the Containerfile, so the RPM never ends up in the image.
RPM=/tmp/ICAClient.rpm
if ! curl -fsSL --retry 3 -o "${RPM}" "${CITRIX_RPM_URL}"; then
    cat >&2 <<MSG
ERROR: could not download the Citrix RPM from
  ${CITRIX_RPM_URL}
Download "Citrix Workspace app for Linux (RPM, x86_64, RHEL-based)" from
https://www.citrix.com/downloads/workspace-app/linux/ and publish it as a
GitHub Release asset at that URL (see comments in build_files/20-citrix.sh).
MSG
    exit 1
fi

# --- Dependencies -----------------------------------------------------------
# The RPM is built for RHEL and declares `Requires: webkit2gtk3 >= 2.26`, the
# RHEL *package name* for WebKitGTK's legacy 4.0 API. Fedora never used that
# name and (since F42) does not ship the 4.0 API at all, only 4.1/6.0, so dnf
# cannot resolve it: "nothing provides webkit2gtk3".
#
# What actually needs it (checked with the binaries' DT_NEEDED entries):
#   wfica          the session engine that opens .ica files -> GTK3 only
#   selfservice    Citrix's "store browser" GUI            -> libwebkit2gtk-4.0.so.37
# Everything the day-to-day workflow uses (browser -> launch -> .ica -> wfica)
# works without WebKit. Only the selfservice store GUI is unavailable on
# Fedora, which is the same situation every Fedora 42+ user is in.
#
# So: let dnf install every dependency that really exists, then install the
# RPM itself with rpm --nodeps, which skips only the dependency *check*.
# (The list mirrors the RPM's Requires minus webkit2gtk3; `rpm -qpR` shows it.)
dnf5 install -y --setopt=install_weak_deps=False \
    gtk2 gtk3 \
    libICE libSM libX11 libXext libXinerama libXmu libXpm libXrender libXt \
    libpng libva speexdsp sqlite-libs

# --- Make /opt a real directory for the duration of the install -------------
# On this image /opt is a symlink to var/opt (bootc layout). rpm >= 4.19
# refuses to unpack files through a symlinked directory that no package owns
# (symlink-attack hardening) and fails with "cpio: mkdir failed - No data
# available". So: remember the symlink, replace it with a real directory,
# install, and restore the symlink afterwards once the files have been moved.
OPT_LINK_TARGET=""
if [[ -L /opt ]]; then
    OPT_LINK_TARGET="$(readlink /opt)"   # e.g. "var/opt"
    rm /opt
    mkdir /opt
fi

# --nodeps: skip dependency checking only.
# --nopost: do NOT run the %post scriptlet implicitly; we run it ourselves
#           right below, under our own control (see why).
# --nosignature: Citrix does not sign this RPM at all. Fedora 44's rpm
#           (6.0.2) installed it anyway; Fedora 45's rpm (6.1) enforces
#           signatures and aborts with "does not verify: no signature".
#           This skips only the signature check: the RPM's own digests are
#           still verified, so a corrupted download still fails.
rpm -Uvh --nodeps --nopost --nosignature "${RPM}"

# --- Keep Citrix's bundled Ubuntu WebKit out of the image --------------------
# integrate.sh (below) tries to "help" with the missing WebKit: when it cannot
# find libwebkit2gtk-4.0.so.37 it runs
#   tar -xzvf Webkit2gtk4.0/webkit2gtk-4.0.tar.gz -C /
# i.e. unpacks a 45 MB *Ubuntu* build of WebKit straight into the root
# filesystem (Ubuntu paths like /usr/lib/x86_64-linux-gnu, Ubuntu library
# versions; useless on Fedora). Worse: tar running as root restores the owner
# recorded in the archive, uid 1000 on Citrix's build machine, and that
# includes the archive's entries for directories that already exist. The image
# shipped with /usr, /usr/lib and /usr/share owned by uid 1000 -- on a typical
# machine, the first user account -- and systemd-tmpfiles then refused to
# follow /usr/local ("unsafe path transition") at every boot.
# Deleting the tarball first makes integrate.sh print "Error: ...
# webkit2gtk-4.0.tar.gz not found" and carry on: the function's failure is
# ignored and the script still ends with `exit 0`. That one error line in the
# build log is expected. 90-cleanup.sh fails the build if anything in /usr or
# /etc is ever owned by a non-root user again.
rm -rf /opt/Citrix/ICAClient/Webkit2gtk4.0

# --- Post-install integration, run explicitly -------------------------------
# The RPM's %post is just /opt/Citrix/ICAClient/util/integrate.sh: it creates
# the config/module.ini locale links wfica needs, the .desktop entries, the
# .ica MIME registration, a logging service, udev rules. Two problems when it
# runs inside a container build:
#  * It probes GStreamer by executing Citrix's gst_play1.0, which loads every
#    GStreamer plugin on the system. With no devices/D-Bus/audio server in the
#    build container this hung the CI build indefinitely. Setting
#    GST_TARGET_DIRS to a directory that does not exist makes the script take
#    its "no GStreamer -> disable multimedia redirection" branch instead of
#    probing. (HDX multimedia redirection is optional media offload; the
#    browser -> .ica -> wfica workflow does not use it.)
#  * Its systemctl/useradd calls print errors because there is no running
#    systemd; harmless, the unit file is still written and enabled on boot.
# timeout + stdin from /dev/null: if anything in this 4600-line vendor script
# ever blocks again, fail the build after 5 minutes with a clear message
# rather than hanging the CI job.
if ! GST_TARGET_DIRS=/nonexistent timeout -k 10 300 \
        /opt/Citrix/ICAClient/util/integrate.sh </dev/null; then
    echo "ERROR: Citrix integrate.sh failed or timed out (see output above)" >&2
    exit 1
fi

# Prove the WebKit tarball stayed packed (see above). Fedora has no
# /usr/lib/x86_64-linux-gnu, it is Debian/Ubuntu's library layout; if it
# exists now, a future Citrix release moved the tarball and the rm above
# needs updating.
if [[ -e /usr/lib/x86_64-linux-gnu ]]; then
    echo "ERROR: Citrix unpacked its Ubuntu WebKit into / (see 20-citrix.sh)" >&2
    exit 1
fi

# Don't advertise the GUI that cannot run: remove its app-menu entry.
# (The hidden x-scheme-handler entries and wfica.desktop, which handles .ica
# files, stay.)
rm -f /usr/share/applications/selfservice.desktop

# Make the system CA bundle visible to Citrix. ICAClient only trusts certs in
# its own keystore, which is the #1 cause of "SSL error 61 / You have not
# chosen to trust ..." on Linux. Fedora's ca-certificates ships every CA as an
# individual, OpenSSL-hash-named file here, which is exactly what ICAClient wants.
ICAROOT=/opt/Citrix/ICAClient
CA_DIR=/etc/pki/ca-trust/extracted/pem/directory-hash
if [[ -d "${CA_DIR}" && -d "${ICAROOT}/keystore/cacerts" ]]; then
    shopt -s nullglob   # an empty glob iterates zero times instead of the literal "*.pem"
    for pem in "${CA_DIR}"/*.pem; do
        ln -sf "${pem}" "${ICAROOT}/keystore/cacerts/"
    done
    # Regenerate the hash symlinks Citrix uses for lookup (ships with ICAClient).
    if [[ -x "${ICAROOT}/util/ctx_rehash" ]]; then
        "${ICAROOT}/util/ctx_rehash"
    fi
fi

# --- Relocate to /usr/lib/opt and restore the /opt symlink ------------------
# See the header: /usr/lib/opt is immutable image content, /var/opt is not.
mkdir -p /usr/lib/opt
mv /opt/Citrix /usr/lib/opt/Citrix
if [[ -n "${OPT_LINK_TARGET}" ]]; then
    rmdir /opt                          # fails loudly if anything else landed in /opt
    ln -s "${OPT_LINK_TARGET}" /opt     # back to exactly what the base image had
fi

# Temporarily put a symlink where the directory was, so we can self-check that
# the main binary is reachable the way Citrix expects (/opt -> /var/opt -> /usr/lib/opt)
# and that every shared library it links against is present. Because we
# bypassed rpm's dependency check, this ldd check is what proves wfica can run.
mkdir -p /var/opt
ln -s /usr/lib/opt/Citrix /var/opt/Citrix
test -x "${ICAROOT}/wfica"
if ldd "${ICAROOT}/wfica" | grep -q "not found"; then
    echo "ERROR: wfica has unresolved libraries:" >&2
    ldd "${ICAROOT}/wfica" | grep "not found" >&2
    exit 1
fi

# ...and take it away again: nothing in /var should ship in the image. The
# tmpfiles.d rule creates this exact symlink on every boot of the real system.
rm /var/opt/Citrix

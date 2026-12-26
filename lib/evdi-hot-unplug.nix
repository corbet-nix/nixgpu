# SPDX-License-Identifier: MIT OR Apache-2.0
# The upstream DisplayLink/evdi commits carried on top of the current evdi release, and the two
# scripts that put them into an Arch/CachyOS DKMS source.
#
# The file and `lib.evdiHotUnplug` are named after the first repair. They stay the ONE place for
# every evdi commit we carry: a second list or a second patch script would have to be composed by
# every consumer, and two scripts patching one source tree is how a half-patched tree comes about.
#
# 1. USB hot unplug (DisplayLink/evdi PR #581). v1.15.x compares the USB notifier action with a
#    bus-notifier constant, so the handler runs on USB addition and skips removal: a pre-created
#    evdi device stays linked to a departed dock, the next attachment allocates evdi.1, and a
#    compositor pinned to evdi.0 keeps watching the stale card.
# 2. Linux 7.4. <drm/drm_fb_helper.h> moved and `.reset` left two DRM function tables, so evdi
#    1.15.1 does not build. The commits probe the kernel (conftest.sh) and keep the old code on
#    older kernels.
#
# WHEN THEY FALL AWAY. Delete an entry once the minimum supported evdi RELEASE contains its commit.
# Delete this file when the list is empty.
#
# A package is built for ONE kernel, so `apply` adds a commit with `since` only for a kernel at least
# that new: an older kernel's module stays exactly what it was. A DKMS source is ONE source for every
# installed kernel, and the next kernel is built from it before anything could patch again, so the
# DKMS scripts always apply all commits (they probe the kernel and keep the old code on an older one).
#
# `marker` is text the commit adds to `file` (relative to the flat DKMS source). Each commit has its
# own, so a source that already holds some of them gets exactly the missing ones.
{ pkgs }:
let
  inherit (pkgs) lib;

  repairs =
    map
      (
        r:
        r
        // {
          patch = pkgs.fetchurl {
            inherit (r) name hash;
            url = "https://github.com/DisplayLink/evdi/commit/${r.commit}.patch";
          };
        }
      )
      [
        {
          name = "evdi-usb-remove-notifier.patch";
          commit = "f350c12774d7ad6184234194e838c10cf7fe7c9f";
          hash = "sha256-tn0D4PR1W9M3joKIshob6ds7JwSBrzqPg6xHrTMRdyA=";
          file = "evdi_platform_drv.c";
          marker = "USB_DEVICE_REMOVE";
        }
        {
          name = "evdi-destroy-dynamic-device-on-unplug.patch";
          commit = "7c3c2bfec315861a6019e2b7bf92c8ac3bbaf45f";
          hash = "sha256-TENy0gGI/pxeFpo2xfaFHhSlveb79+PylMlpZna36BA=";
          file = "evdi_platform_dev.h";
          marker = "bool evdi_platform_device_unlink_if_linked_with";
        }
        {
          name = "evdi-build-on-linux-7.4.patch";
          commit = "67dfbede6ff8f0fbe92b49344a13d7c3e7bf8714";
          hash = "sha256-U2/pHN4OB5frOvp+a+7uiGn1GN8i4C/wLklaMP1Fsp8=";
          file = "conftest.sh";
          marker = "EVDI_HAVE_CRTC_PLANE_FUNCS_RESET";
          since = "7.4";
        }
        {
          name = "evdi-fix-fb-helper-probe-on-linux-7.4.patch";
          commit = "51748043f3f884a9eff38f11a7cf90daaa3de755";
          hash = "sha256-/WtZAHBhc9uKyegoysV2WhhBc5pE00F+jTwKcd4/J1M=";
          file = "conftest.sh";
          marker = "EVDI_HAVE_DRM_FB_HELPER_H";
          since = "7.4";
        }
      ];

  patches = map (r: r.patch) repairs;

  # Puts the missing commits into every <srcRoot>/evdi-*. All of them are applied to a copy which is
  # then exchanged with the source in one step: the source is either complete or untouched.
  # Uses no program of the host, so a pacman hook and a test run the same thing.
  patchSource =
    {
      srcRoot ? "/usr/src",
    }:
    pkgs.writeShellScript "evdi-carry-patch-source" ''
      set -u
      PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.gnupatch
          pkgs.gnugrep
        ]
      }
      work=
      trap '[ -z "$work" ] || rm -rf -- "$work"' EXIT
      rc=0
      for src in ${srcRoot}/evdi-*; do
        [ -e "$src/evdi_platform_drv.c" ] || continue
        missing=()
      ${lib.concatMapStrings (r: ''
        grep -qF -- ${lib.escapeShellArg r.marker} "$src/${r.file}" 2>/dev/null || missing+=(${r.patch})
      '') repairs}
        [ "''${#missing[@]}" -eq 0 ] && continue

        work=$(mktemp -d ${srcRoot}/.evdi-carry.XXXXXX) || { rc=1; continue; }
        ok=1
        cp -a --reflink=never "$src/." "$work/" || ok=0
        for p in "''${missing[@]}"; do
          [ "$ok" = 1 ] || break
          patch -d "$work" -p2 -N --no-backup-if-mismatch < "$p" || { echo "evdi carry does not apply to $src: $p" >&2; ok=0; }
        done
        [ "$ok" = 1 ] && { mv -T --exchange "$work" "$src" || ok=0; }
        [ "$ok" = 1 ] || { echo "$src is left as it was" >&2; rc=1; }
        rm -rf -- "$work"
        work=
      done
      exit $rc
    '';

  # Patches the source, builds and installs it for every installed kernel that has headers, and
  # checks that depmod selects that build. The running kernel is checked too while its modules are
  # still on disk; after a kernel update it is gone, and that is not a failure.
  ensure =
    {
      srcRoot ? "/usr/src",
      modulesRoot ? "/usr/lib/modules",
      dkmsRoot ? "/var/lib/dkms",
      hostPath ? "/usr/bin",
    }:
    pkgs.writeShellScript "evdi-carry-dkms-ensure" ''
      set -u
      PATH=${hostPath}:${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.findutils
        ]
      }
      ${patchSource { inherit srcRoot; }} || exit 1
      rc=0
      for src in ${srcRoot}/evdi-*; do
        [ -e "$src/dkms.conf" ] || continue
        ver=''${src##*/evdi-}
        dkms status -m evdi -v "$ver" | grep -q . || dkms add -m evdi -v "$ver" || { rc=1; continue; }
        for dir in ${modulesRoot}/*; do
          kver=''${dir##*/}
          [ -e "$dir/build/Makefile" ] || continue          # no headers installed for it: dkms cannot build there
          # a module older than ANY source file was built before that file was patched: stale
          built=${dkmsRoot}/evdi/$ver/$kver/x86_64/module/evdi.ko.zst
          [ -e "$built" ] && [ -z "$(find "$src/" -type f -newer "$built" -print -quit)" ] \
            && dkms status -m evdi -v "$ver" -k "$kver" | grep -q installed && continue
          if dkms build --force -m evdi -v "$ver" -k "$kver" && dkms install --force -m evdi -v "$ver" -k "$kver"; then :
          else echo "BUILD FAILED for $kver: evdi $ver does not build; other kernels are untouched" >&2; rc=1; fi
        done
      done
      run=$(uname -r)
      for dir in ${modulesRoot}/*; do
        kver=''${dir##*/}
        [ -e "$dir/build/Makefile" ] || { [ "$kver" = "$run" ] && [ -d "$dir/kernel" ]; } || continue
        sel=$(modinfo -k "$kver" -F filename evdi 2>/dev/null || true)
        case "$sel" in */updates/dkms/*) ;; *) echo "CHECK FAILED: depmod selects '$sel' for evdi on $kver" >&2; rc=1 ;; esac
      done
      exit $rc
    '';
in
{
  inherit
    repairs
    patches
    patchSource
    ensure
    ;

  # `kernel` is the one `package` is built for (`boot.kernelPackages.kernel`).
  apply =
    kernel: package:
    package.overrideAttrs (old: {
      patches =
        (old.patches or [ ])
        ++ map (r: r.patch) (
          builtins.filter (r: !(r ? since) || lib.versionAtLeast kernel.version r.since) repairs
        );
    });
}

# SPDX-License-Identifier: MIT OR Apache-2.0
# Apply the exact carried upstream commits to the exact evdi releases that need them, in the package
# layout and in the DKMS layout, and run the two DKMS scripts against fixtures. Stronger than proving
# that the URLs fetch: the commits must still apply in order, and the scripts must add only what is
# missing, leave no half-patched source, and notice a stale module.
{ pkgs }:
let
  inherit (pkgs) lib;
  fix = import ../lib/evdi-hot-unplug.nix { inherit pkgs; };
  release =
    version: hash:
    pkgs.fetchFromGitHub {
      owner = "DisplayLink";
      repo = "evdi";
      rev = "v${version}";
      inherit hash;
    };
  evdi150 = pkgs.fetchurl {
    url = "https://github.com/DisplayLink/evdi/archive/refs/tags/v1.15.0.tar.gz";
    hash = "sha256-wZzREgtDoNiOkc3Yk7WSpWuakE6tJeqCmetLRR9kmJk=";
  };
  evdi151 = release "1.15.1" "sha256-3g6OETXJSf6AScJ2K9F67mPlh3Wpi20Yq+f+xe78p9Y=";

  # What a kernel package gets, by the kernel it is built for. A stand-in package: only the patch
  # list is looked at.
  added =
    version:
    map (p: p.name)
      (fix.apply { inherit version; } { overrideAttrs = f: f { patches = [ ]; }; }).patches;
  hotUnplug = [
    "evdi-usb-remove-notifier.patch"
    "evdi-destroy-dynamic-device-on-unplug.patch"
  ];
  linux74 = [
    "evdi-build-on-linux-7.4.patch"
    "evdi-fix-fb-helper-probe-on-linux-7.4.patch"
  ];

  # Stand-ins for the host's dkms, modinfo and uname: the real ones are never reached.
  hostStubs = pkgs.runCommand "evdi-host-stubs" { } ''
    mkdir -p $out/bin
    cat > $out/bin/dkms <<'STUB'
    #!${pkgs.runtimeShell}
    echo "$*" >> "$STUB_LOG"
    [ "$1" = status ] && echo "evdi: installed"
    exit 0
    STUB
    cat > $out/bin/modinfo <<'STUB'
    #!${pkgs.runtimeShell}
    case " $STUB_WITHOUT_MODULE " in *" $2 "*) exit 1 ;; esac
    echo "/lib/modules/$2/updates/dkms/evdi.ko.zst"
    STUB
    cat > $out/bin/uname <<'STUB'
    #!${pkgs.runtimeShell}
    echo "$STUB_RUNNING"
    STUB
    chmod +x $out/bin/*
  '';

  # The scripts take their directories as arguments; the check gives them relative ones.
  patchSource = fix.patchSource { srcRoot = "usr-src"; };
  ensure = fix.ensure {
    srcRoot = "usr-src";
    modulesRoot = "modules";
    dkmsRoot = "dkms";
    hostPath = "${hostStubs}/bin";
  };
in
assert added "7.3.10" == hotUnplug;
assert added "7.4" == hotUnplug ++ linux74;
assert added "7.4-rc1" == hotUnplug ++ linux74;
assert added "7.4.0" == hotUnplug ++ linux74;
pkgs.runCommand "nixgpu-evdi-hot-unplug-ok"
  {
    nativeBuildInputs = [
      pkgs.gnutar
      pkgs.gnugrep
      pkgs.patch
    ];
  }
  ''
    fail() { echo "FAILED: $*" >&2; exit 1; }
    apply_all() { # <dir> <strip>
      ${lib.concatMapStringsSep "\n" (
        p: ''patch -d "$1" -p"$2" -N --no-backup-if-mismatch < ${p}''
      ) fix.patches}
    }
    repaired() { # <flat source dir>
      grep -qF 'action != USB_DEVICE_REMOVE' "$1/evdi_platform_drv.c"
      grep -qF 'BUS_NOTIFY_DEL_DEVICE' "$1/evdi_platform_drv.c" && fail "the old notifier constant is still there"
      grep -qF 'i >= evdi_initial_device_count' "$1/evdi_platform_drv.c"
      grep -qF 'bool evdi_platform_device_unlink_if_linked_with' "$1/evdi_platform_dev.c"
      grep -qF '#include <drm/clients/drm_fbdev_helper.h>' "$1/evdi_fb.c"
      grep -qF 'drm_atomic_helper_plane_create_state' "$1/evdi_modeset.c"
      grep -qF 'compile_test EVDI_HAVE_DRM_FB_HELPER_H' "$1/conftest.sh"
    }

    # the package layout (nixpkgs, `-p1`), both releases
    mkdir v150
    tar -xzf ${evdi150} -C v150 --strip-components=1
    cp -R ${evdi151} v151
    chmod -R u+w v150 v151
    for tree in v150 v151; do
      apply_all $tree 1
      repaired $tree/module
    done

    # the DKMS layout (`/usr/src/evdi-*`): `module/` copied flat, `-p2`
    fresh() {
      rm -rf usr-src && mkdir -p usr-src/evdi-1.15.1
      cp -R ${evdi151}/module/. usr-src/evdi-1.15.1/
      chmod -R u+w usr-src
      touch usr-src/evdi-1.15.1/dkms.conf
    }
    src=usr-src/evdi-1.15.1

    # without the carry the header line is the old one
    fresh
    grep -qF 'drm/clients/drm_fbdev_helper.h' $src/evdi_fb.c && fail "the release already has the new header"
    grep -qF '#include <drm/drm_fb_helper.h>' $src/evdi_fb.c

    mode=$(stat -c %a $src)
    ${patchSource}
    repaired $src
    [ "$(stat -c %a $src)" = "$mode" ] || fail "the exchanged source has another mode"
    [ "$(ls -A usr-src)" = evdi-1.15.1 ] || fail "a work copy was left behind"
    cp -R --no-preserve=mode $src patched
    ${patchSource}
    diff -r patched $src || fail "a second run changed a repaired source"

    # a source with the hot-unplug commits only gets the others, and none twice
    fresh
    ${lib.concatMapStringsSep "\n" (r: "patch -d $src -p2 -N --no-backup-if-mismatch < ${r.patch}") (
      lib.take 2 fix.repairs
    )}
    ${patchSource}
    diff -r patched $src || fail "a partly carried source did not end up complete"

    # all or nothing: the third commit cannot apply, so the two before it may not stay either
    fresh
    sed -i 's/= drm_atomic_helper_plane_reset,/= some_other_reset,/' $src/evdi_modeset.c
    grep -qF some_other_reset $src/evdi_modeset.c
    cp -R --no-preserve=mode $src before
    ! ${patchSource} || fail "a commit that does not apply was accepted"
    diff -r before $src || fail "a failed series changed the source"
    [ "$(ls -A usr-src)" = evdi-1.15.1 ] || fail "a work copy was left behind"

    # the oneshot: two kernels with headers, the running one already removed by an update
    fresh
    ${patchSource}
    mkdir -p modules/new/build modules/lts/build dkms/evdi/1.15.1/{new,lts}/x86_64/module
    touch modules/new/build/Makefile modules/lts/build/Makefile
    find $src -exec touch -d '2001-01-01' {} +
    for k in new lts; do touch -d '2002-01-01' dkms/evdi/1.15.1/$k/x86_64/module/evdi.ko.zst; done
    export STUB_LOG=$PWD/dkms.log STUB_RUNNING=gone STUB_WITHOUT_MODULE=gone
    : > "$STUB_LOG"
    ${ensure} || fail "a removed running kernel made the unit fail"
    grep -q '^build' "$STUB_LOG" && fail "a fresh module was rebuilt"

    # a repair to any other source file makes the module stale
    touch -d '2003-01-01' $src/evdi_fb.c
    ${ensure}
    grep -qF 'build --force -m evdi -v 1.15.1 -k new' "$STUB_LOG" || fail "no rebuild after a newer source file"

    # an installed kernel without the module is a failure, whether it runs or not
    ! STUB_WITHOUT_MODULE=lts ${ensure} || fail "a kernel without the module passed"
    # and so is the running one while its modules are on disk, even without headers
    mkdir -p modules/old/kernel
    ! STUB_RUNNING=old STUB_WITHOUT_MODULE=old ${ensure} || fail "the running kernel was not checked"

    touch "$out"
  ''

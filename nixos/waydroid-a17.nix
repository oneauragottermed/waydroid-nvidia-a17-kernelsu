# Waydroid with Android 17 (LineageOS 24.0 + WayDroid-ATV) on an NVIDIA GPU, with optional KernelSU root.
# Import it from configuration.nix (imports = [ ./waydroid-a17.nix ];) after following the README: it uses the
# images you built, added to the Nix store by hand, and (with KernelSU) the certificate of your own manager key.
#
# Android renders on the GPU through its own vendor image: Mesa NVK plus waydroid-nvidia's Rust backend for the
# NVIDIA kernel module ("nvidia-prolapse" mode, no host NVIDIA libraries inside Android), ANGLE for GLES. The host
# side (Waydroid and the tools that gate and install the vendor image) is built here from the same sources.
{ config, lib, pkgs, ... }:
let
  # From your build (README, "Add the images to the Nix store" and "KernelSU manager")
  tag = throw "waydroid-a17.nix: set tag to your bundle's release (a17-local-<commit>)";
  imagesHash = lib.fakeHash; # what `nix hash path` prints for the images folder
  # Optional: KernelSU root inside Android (README, "KernelSU manager"). Off: no kernel module, no setup command,
  # and the two values below aren't needed.
  withKernelSU = false;
  ksuExpectedSize = throw "waydroid-a17.nix: withKernelSU needs ksuExpectedSize from apk_certificate.py";
  ksuExpectedHash = throw "waydroid-a17.nix: withKernelSU needs ksuExpectedHash from apk_certificate.py";
  # Optional: the phone Android tells apps it is (README, "Device identity"); null keeps LineageOS's own identity.
  # The fingerprint gives brand, name, device, build type and tags; e.g. a Galaxy S26 (global):
  #   { manufacturer = "samsung"; model = "SM-S942B";
  #     fingerprint = "samsung/m1sxxx/m1s:17/CP2A.260605.016/S942BXXS6BZK1:user/release-keys"; }
  deviceIdentity = null;

  fork = pkgs.fetchFromGitHub {
    owner = "cagedbird043";
    repo = "waydroid-a17-nvidia";
    rev = "fb834fbc1cdf40d8eedb4b0b48b577e4be7449ca";
    hash = "sha256-wU9dxym7UigDIxrKPoqW2mFnmxiu6ukL8CiPX2sdEH8=";
  };
  # waydroid-nvidia v0.2.0-rc10 (the commit the fork's release notes name) plus the fork's patches; `git apply`
  # because they carry binary shaders and test streams
  src = pkgs.runCommand "waydroid-nvidia-a17-source" { nativeBuildInputs = [ pkgs.git ]; } ''
    cp -r ${pkgs.fetchFromGitHub {
      owner = "Shiro836";
      repo = "waydroid-nvidia";
      rev = "29ffa3a237b0d79a751748bd9bb82c50dd577808";
      hash = "sha256-xkpB+Ox7PRBtExROcyFaIqMlY2UjoigLjjUp1/MfCHU=";
    }} $out
    chmod -R u+w $out
    for p in ${fork}/patches/waydroid-nvidia/*.patch; do git -C $out apply --whitespace=nowarn $p; done
  '';
  # system.img, the vendor image as a Waydroid OTA zip + channel, the native bundle it was built against and, with
  # KernelSU, the manager app
  images = pkgs.requireFile {
    name = "waydroid-a17-${tag}";
    hashMode = "recursive";
    hash = imagesHash;
    message = ''
      The Android 17 images are built from source (README). Add them with
        nix-store --add-fixed --recursive sha256 <workspace>/out/waydroid-a17-${tag}
    '';
  };
  vendorZip = "${images}/waydroid-nvidia-vendor-x86_64-v${tag}.zip";
  # deviceIdentity as Waydroid [properties]: they go into /vendor/waydroid.prop, which init loads after every
  # build.prop, so they win over the build's values in every partition
  deviceProps = lib.optionalAttrs (deviceIdentity != null) (with deviceIdentity; let
    f = lib.splitString "/" fingerprint; # brand/name/device:release/id/incremental:type/tags
    inc = lib.splitString ":" (lib.elemAt f 4);
    product = {
      brand = lib.elemAt f 0; name = lib.elemAt f 1; device = lib.head (lib.splitString ":" (lib.elemAt f 2));
      inherit manufacturer model;
    };
  in lib.listToAttrs (lib.concatMap (p:
    lib.mapAttrsToList (k: v: lib.nameValuePair "ro.product.${p}${k}" v) product
    ++ [ (lib.nameValuePair "ro.${p}build.fingerprint" fingerprint) ])
    [ "" "system." "system_ext." "product." "vendor." "odm." ]) // {
    "ro.bootimage.build.fingerprint" = fingerprint;
    "ro.build.product" = product.device;
    "ro.build.version.incremental" = lib.elemAt inc 0;
    "ro.build.type" = lib.elemAt inc 1;
    "ro.build.tags" = lib.elemAt f 5;
    "ro.build.flavor" = "${product.name}-${lib.elemAt inc 1}";
    "ro.build.display.id" = "${lib.elemAt f 3}.${lib.elemAt inc 0}";
  });
  # what waydroid-nvidia-setup and the gate shell out to, when run from sudo or a systemd unit
  setupPath = lib.makeBinPath (with pkgs; [ python3 binutils e2fsprogs erofs-utils util-linux lxc kmod ]);

  waydroid = (pkgs.waydroid.override { withNftables = true; }).overrideAttrs (old: {
    pname = "waydroid-nvidia-a17";
    version = tag;
    src = pkgs.fetchFromGitHub {
      owner = "waydroid";
      repo = "waydroid";
      rev = "a33a5c0b31d89d6ce687381104b30aff4dd2d330";
      hash = "sha256-V8TTnfnsujDnW9Q2SZN/+2jPxxtWLbiSTydK8Jv4QS0=";
    };
    # NVIDIA integration, then the fork's: native mounts, KernelSU's supercall in the seccomp filter, clipboard
    # through hwcomposer, host shared folders
    patches = [ "${src}/patches/waydroid/0001-nvidia-integration.patch" ] ++ map (p: "${src}/waydroid/${p}.patch") [
      "0001-lxc-nvidia-native-mounts"
      "0002-seccomp-allow-kernelsu-supercall"
      "0003-drop-python-clipboard-service"
      "0004-host-shared-folders"
    ];
    nativeBuildInputs = old.nativeBuildInputs ++ [ pkgs.zstd ];
    # the bundle's Android binaries are checked against its BUILD-RECORD.json sha256s at every gate run
    dontStrip = true;
    dontPatchELF = true;
    postPatch = (old.postPatch or "") + ''
      cmp ${src}/waydroid/nvidia_native.py tools/helpers/nvidia_native.py
      # imported as a module: keeps nixpkgs' program wrapper and patchShebangs off it
      chmod -x tools/helpers/nvidia_native.py
    '';
    postInstall = (old.postInstall or "") + ''
      # The bundle, the vendor image and the tools that gate and activate it, by upstream's installer. It checks
      # the bundle against BUILD-RECORD.json and the image against its OTA channel.
      bash ${src}/packaging/native/install-native.sh ${src} ${images}/waydroid-a17-nvidia-native-x86_64-${tag}.tar.zst \
        ${vendorZip} ${images}/waydroid-nvidia-vendor-ota-v${tag}.json root ${tag}
      mv root/usr/lib/waydroid-nvidia $out/lib/
      # the setup sets vendor_ota to this channel's URL: this package's own copy, not a web address (Waydroid never
      # fetches channels for preinstalled images anyway)
      substituteInPlace $out/lib/waydroid-nvidia/vendor/waydroid-nvidia-vendor-ota-v${tag}.json --replace-fail \
        "https://github.com/local/waydroid-a17/releases/download/v${tag}" "file://$out/lib/waydroid-nvidia/vendor"
      # shortcut: no guest stack (lib/waydroid-nvidia/guest stays empty) and no Venus renderer, so only the default
      # nvidia-prolapse mode works; add the guest tarballs and a virglrenderer build for venus/glibc-shim.
      mkdir $out/lib/waydroid-nvidia/guest
      install -Dm755 ${src}/packaging/aur/waydroid-nvidia-bin/waydroid-nvidia-setup -t $out/bin
      install -Dm644 ${src}/packaging/aur/waydroid-nvidia-bin/waydroid-nvidia-gpu.rules \
        $out/lib/udev/rules.d/70-waydroid-nvidia-gpu.rules

      # Upstream's distro paths, except in the hash-checked bundle (native/release). NixOS keeps /etc/systemd
      # read-only, so the container drop-in the activation writes goes to /var/lib, unused: the waydroid-container
      # unit below carries its settings.
      substituteInPlace $(grep -rIl --exclude-dir=release -e /usr/lib/waydroid -e /usr/bin/python3 \
          -e /etc/systemd/system/waydroid-container $out) \
        --replace-quiet /usr/lib/waydroid-nvidia $out/lib/waydroid-nvidia \
        --replace-quiet /usr/lib/waydroid $out/lib/waydroid \
        --replace-quiet /usr/bin/python3 ${pkgs.python3}/bin/python3 \
        --replace-quiet /etc/systemd/system/waydroid-container.service.d /var/lib/waydroid-nvidia/systemd
      # nixpkgs turns waydroid.py into a shell wrapper (preFixup): run Waydroid as a program
      substituteInPlace $out/lib/waydroid-nvidia/native/dev/source-native \
        --replace-fail "return [PYTHON, str(SYSTEM_WAYDROID / 'waydroid.py')]" "return ['$out/bin/waydroid']"
      substituteInPlace $out/bin/waydroid-nvidia-setup --replace-fail '#!/bin/bash' '#!${pkgs.runtimeShell}' \
        --replace-fail 'export LC_ALL=C' "export LC_ALL=C PATH=$out/bin:${setupPath}:\$PATH"
      # the runtime compares both copies of the generator by sha256
      install -m644 $out/lib/waydroid/tools/helpers/nvidia_native.py $out/lib/waydroid-nvidia/native/waydroid/

      if grep -rIl --exclude-dir=release -e /usr/lib/waydroid -e /usr/bin/python3 \
          -e /etc/systemd/system/waydroid-container $out; then
        echo "the files above still use upstream's distro paths" >&2; exit 1
      fi
    '';
  });

  # KernelSU as a module of the running kernel (github.com/supechicken/KernelSU, branch waydroid-experimental, the
  # base of the fork's maintained KernelSU); Android's init runs ksud from /data/adb at container start
  kernelsu = config.boot.kernelPackages.callPackage ({ stdenv, kernel, kernelModuleMakeFlags }:
    stdenv.mkDerivation {
      pname = "kernelsu";
      version = "3.3.1-33-g4e752f94-${kernel.version}";
      src = pkgs.fetchFromGitHub {
        owner = "supechicken";
        repo = "KernelSU";
        rev = "b42ad45981ede55fa84ccdf102956349812e31a5";
        hash = "sha256-lmXls1fnM1g0GIeDAK+n/YO1zBn53PjM43uY2n2fY84=";
      };
      sourceRoot = "source/kernel";
      # the fork's 17ec2351: the wrapper takes its own reference to the file it reopens
      postPatch = ''
        substituteInPlace infra/file_wrapper.c --replace-fail 'fp->private_data = wrapper;' 'fput(orig_file); fp->private_data = wrapper;'
        # Where ext4 is a module (NixOS), its unexported ext4_unregister_sysfs can't be resolved and the module
        # doesn't load ("Unknown symbol"); it only hides the sysfs entry of KernelSU's module image
        # (`ksud kernel nuke-ext4-sysfs`)
        substituteInPlace runtime/boot_event.c --replace-fail \
          'ext4_unregister_sysfs(path.dentry->d_inode->i_sb);' 'path_put(&path); return -EOPNOTSUPP;'
      '';
      nativeBuildInputs = kernel.moduleBuildDependencies;
      makeFlags = kernelModuleMakeFlags ++ [
        "-C" "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build" "M=$(PWD)"
        "CONFIG_KSU=m" "CONFIG_KSU_NON_ANDROID=y" "CONFIG_KSU_X86_PATCH_SYSCALL_DISPATCHER=y"
        "CONFIG_KSU_SELINUX=n" "CONFIG_KSU_DEBUG=n" "KBUILD_MODPOST_WARN=1"
        # the manager and ksud of commit 4e752f94 (versionCode 30000 + its commit count)
        "KSU_GIT_VERSION_VALID=1" "KSU_GIT_VERSION=2713"
        # the only manager the module accepts: the certificate of your signing key (public values)
        "KSU_EXPECTED_SIZE=${ksuExpectedSize}" "KSU_EXPECTED_HASH=${ksuExpectedHash}"
      ];
      buildFlags = [ "modules" ];
      installPhase = ''
        install -Dm444 kernelsu.ko $out/lib/modules/${kernel.modDirVersion}/extra/kernelsu.ko
      '';
    }) { };
  # loads the module, resolving the kernel symbols it uses but the kernel does not export from /proc/kallsyms
  ksuinit = pkgs.rustPlatform.buildRustPackage {
    pname = "ksuinit";
    inherit (kernelsu) version src;
    cargoHash = "sha256-9tPD87Zia04lv1PkbuJ7tYkUpHJq4BLp+G5omQjbWjo=";
    postPatch = ''
      substituteInPlace userspace/ksuinit/src/init.rs --replace-fail \
        'format!("/lib/modules/{}/extra/kernelsu.ko", System::kernel_version().unwrap()).as_str()' \
        '"${kernelsu}/lib/modules/${config.boot.kernelPackages.kernel.modDirVersion}/extra/kernelsu.ko"'
    '';
    cargoBuildFlags = [ "-p" "ksuinit" ];
    doCheck = false;
  };
  # once per Android data directory (again after clearing it), with a running session: ksud into /data/adb and
  # the manager app
  kernelsuSetup = pkgs.writeShellApplication {
    name = "waydroid-kernelsu-setup";
    runtimeInputs = [ pkgs.unzip waydroid ];
    text = ''
      apk=${images}/KernelSU_v3.3.1-33-g4e752f94_32713-local.apk
      data=$HOME/.local/share/waydroid/data
      [ -d "$data" ] || { echo "no $data: run 'waydroid session start' first" >&2; exit 1; }
      ksud=$(mktemp)
      trap 'rm -f "$ksud"' EXIT
      unzip -p "$apk" lib/x86_64/libksud.so > "$ksud"
      sudo install -D -m 755 -o root -g root "$ksud" "$data/adb/ksud"
      sudo waydroid shell -- /data/adb/ksud install
      waydroid app install "$apk"
      echo "KernelSU: open the KernelSU app; it should say Working (LKM)"
    '';
  };
in
{
  # `waydroid session start` as usual
  virtualisation.waydroid = { enable = true; package = waydroid; };
  services.udev.packages = [ waydroid ]; # names the NVIDIA render node's systemd device unit
  environment.systemPackages = lib.optional withKernelSU kernelsuSetup;
  # The container drop-in waydroid-nvidia-setup would write to /etc/systemd (render_override in dev/source-native):
  # wait for the NVIDIA render node, and refuse a vendor image the setup didn't gate on the loaded driver.
  systemd.services.waydroid-container = {
    wants = [ "sys-subsystem-waydroid_nvidia-render.device" ];
    after = [ "sys-subsystem-waydroid_nvidia-render.device" ];
    path = with pkgs; [ e2fsprogs erofs-utils ]; # debugfs, dump.erofs
    serviceConfig.ExecStartPre = [
      # Android 17 loads ANGLE (ro.hardware.egl=angle) only from /system, and a system image built from this guide
      # has none (SurfaceFlinger aborts: "couldn't find an OpenGL ES implementation"). Copy the installed vendor
      # image's ANGLE into Waydroid's overlay, which Waydroid lays over the system image at each session start.
      (pkgs.writeShellScript "waydroid-system-angle" ''
        set -eu
        vendor=/etc/waydroid-extra/images/vendor.img
        [ -e "$vendor" ] || exit 0 # a fresh Waydroid: the setup installs it, then restarts the container
        for d in lib lib64; do
          o=/var/lib/waydroid/overlay/system/$d
          install -d -m 755 "$o"
          for l in EGL GLESv1_CM GLESv2; do
            rm -f "$o/lib''${l}_angle.so"
            debugfs -R "dump /$d/egl/lib''${l}_angle.so $o/lib''${l}_angle.so" "$vendor" 2>/dev/null
            test -s "$o/lib''${l}_angle.so" || { echo "no $d/egl/lib''${l}_angle.so in $vendor" >&2; exit 1; }
          done
        done
      '')
      "${pkgs.python3}/bin/python3 ${waydroid}/lib/waydroid-nvidia/native/dev/driver-mode verify-active"
    ];
  };
  # A fresh Waydroid starts from these images (Waydroid's preinstalled-images folder; the vendor image there is only
  # what `waydroid init` asks for); the setup then gates and installs the GPU vendor image, on the first switch,
  # after an NVIDIA driver update and after a new build, which the container otherwise refuses to start with. A
  # Waydroid initialized from other images is left alone: move it aside first (README).
  systemd.services.waydroid-nvidia-setup = {
    description = "Install Waydroid's Android 17 images and its NVIDIA vendor image";
    wantedBy = [ "multi-user.target" ];
    after = [ "waydroid-container.service" ]; # the setup stops and restarts the container itself
    restartTriggers = [ waydroid ];
    path = [ waydroid pkgs.unzip ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      images=/etc/waydroid-extra/images cfg=/var/lib/waydroid/waydroid.cfg
      if [ ! -e "$cfg" ]; then
        install -d -m 755 "$images"
        ln -sfn ${images}/system.img "$images/system.img"
        unzip -p ${vendorZip} vendor.img > "$images/vendor.img"
        waydroid init
      elif ! grep -qx "images_path = $images" "$cfg"; then
        echo "Waydroid is initialized from other images ($(grep '^images_path' "$cfg")); move it aside first" >&2
        exit 1
      fi
      ln -sfn ${images}/system.img "$images/system.img" # a new build: used from the next start
      # deviceIdentity's properties, minus the ones an earlier deviceIdentity set; a change re-runs the setup, whose
      # `waydroid upgrade -o` writes them into waydroid_base.prop
      changed=$(${pkgs.python3}/bin/python3 -I - "$cfg" ${pkgs.writeText "device-props.json" (builtins.toJSON deviceProps)} \
        /var/lib/waydroid-nvidia/device-props.json <<'EOF'
      import configparser, json, os, sys
      cfg, want_path, state = sys.argv[1:]
      want = json.load(open(want_path))
      old = json.load(open(state)) if os.path.exists(state) else {}
      cp = configparser.ConfigParser()
      cp.optionxform = str  # property names are case-sensitive
      cp.read(cfg)
      if not cp.has_section("properties"):
          cp.add_section("properties")
      p = cp["properties"]
      before = dict(p)
      for k in old:
          if k not in want:
              p.pop(k, None)
      p.update(want)
      if dict(p) != before:
          with open(cfg, "w") as f:
              cp.write(f)
      os.makedirs(os.path.dirname(state), exist_ok=True)
      with open(state, "w") as f:
          json.dump(want, f)
      print(int(dict(p) != before))
      EOF
      )
      if [ "$changed" = 0 ] && grep -qx 'nvidia_prolapse_install = vendor-image' "$cfg" &&
        systemctl is-active --quiet waydroid-container.service; then
        exit 0
      fi
      waydroid-nvidia-setup
    '';
  };
  # Root inside Android: KernelSU in the host kernel, loaded before the container starts. Anything granted root in
  # Android can act as root on this computer (Waydroid's container shares the host's users).
  systemd.services.kernelsu = lib.mkIf withKernelSU {
    description = "Load the KernelSU kernel module (root inside Waydroid)";
    wantedBy = [ "waydroid-container.service" ];
    before = [ "waydroid-container.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${ksuinit}/bin/ksuinit"; # takes no arguments
      ExecStartPost = "${pkgs.coreutils}/bin/test -d /sys/module/kernelsu"; # ksuinit itself always exits 0
    };
  };
}

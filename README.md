# waydroid-nvidia-android17

Android 17 (LineageOS 24.0) in [Waydroid](https://waydro.id), rendered on an NVIDIA GPU, with optional KernelSU root. It is
built entirely from source on your own machine and signed with your own keys, and installed declaratively on NixOS.

This repository has no images and no install script. It holds:

- a step-by-step build guide (this README);
- the few patches the build needed on top of the upstream projects;
- the two build containers;
- a NixOS module that installs the result.

| Path | What it is |
|---|---|
| [`nixos/waydroid-a17.nix`](nixos/waydroid-a17.nix) | NixOS module: Waydroid + the NVIDIA vendor image + optional KernelSU (kernel module, loader, `waydroid-kernelsu-setup`) |
| [`patches/waydroid-nvidia/`](patches/waydroid-nvidia/) | 2 build fixes for waydroid-nvidia's native bundle (on top of the fork's patches) |
| [`patches/waydroid-a17-nvidia/`](patches/waydroid-a17-nvidia/) | 2 fixes for the fork's build scripts (bundle re-pinning, rootless podman) |
| [`containers/android-build.Containerfile`](containers/android-build.Containerfile) | The Android build environment (the fork's, without its China mirrors) |
| [`containers/ksu-manager.Containerfile`](containers/ksu-manager.Containerfile) | The KernelSU manager build environment (Ubuntu 22.04, Android SDK/NDK, Rust) |

## How it fits together

- **Android:** LineageOS 24.0 with [WayDroid-ATV](https://github.com/WayDroid-ATV)'s Waydroid device tree and patches.
- **GPU:** [waydroid-nvidia](https://github.com/Shiro836/waydroid-nvidia)'s `nvidia-prolapse` mode. Android gets its
  own vendor image with Mesa NVK, a Rust backend that talks to the host's NVIDIA open kernel module, and ANGLE for
  GLES. None of the host's NVIDIA userspace libraries go into Android.
- **Android 17 port:** the port of that stack to Android 17 comes from
  [cagedbird043/waydroid-a17-nvidia](https://github.com/cagedbird043/waydroid-a17-nvidia). It is referred to as
  "the fork" below.
- **Root (optional, off by default):** KernelSU runs as a loadable module in the *host* kernel. It is built from
  [supechicken/KernelSU](https://github.com/supechicken/KernelSU)'s `waydroid-experimental` branch and loaded by
  `ksuinit` before the container starts. The manager app is built from the fork's maintained KernelSU and signed
  with your own key. The kernel module accepts only a manager signed with that key. Without it, skip step 8 and
  leave `withKernelSU = false` in the module.

## Requirements

- **System:** x86_64 NixOS.
- **GPU:** an NVIDIA GPU on the **open** kernel module (`hardware.nvidia.open = true`). The driver version must be
  in the Rust backend's compatibility table, which waydroid-nvidia's setup checks. This build was made on 595.112.07
  with an RTX 5070 Ti.
- **Kernel:** the module was built against kernel 6.18 (NixOS 26.05's default `kernelPackages`). Secure Boot module
  signing and lockdown must allow out-of-tree modules.
- **Disk:** about 350 GB free:
  - about 140 GB for the Android source;
  - about 100–150 GB for the build output;
  - up to 60 GB for ccache;
  - 18 GB for ANGLE.
- **Memory:** 48 GB for the build container (the default here). With less, lower `WAYDROID_BUILD_MEMORY` and
  `WAYDROID_BUILD_JOBS`.
- **Tools:** rootless podman, `repo`, `git-lfs`. On NixOS, `nix-build` them into the workspace as shown below.

## Build time

Measured on an i7-13700KF (16 cores, 24 threads) with 62 GiB RAM, an NVMe disk and a fast connection:

| Step | Time |
|---|---|
| `repo sync` (140 GB) | ~18 min (depends on your connection) |
| Native bundle (Mesa NVK, Rust backend, media) | 3–5 min per run, plus the build-env image the first time |
| ANGLE (incl. `gclient sync`) | ~6 min |
| Signing keys | ~10 min |
| Android pass 1 (Soong analysis + Codec2 service) | ~10 min |
| Android pass 2 (system + vendor image, 218k steps, cold ccache) | ~3.5 h (peak memory 39 GB) |
| KernelSU manager (optional) | a few minutes |

Expect **about 4–5 hours** from scratch on a similar machine. Almost all of it is Android pass 2. Rebuilds with a warm
ccache are much faster.

## Pinned sources

| Source | Revision |
|---|---|
| [LineageOS/android](https://github.com/LineageOS/android) | branch `lineage-24.0`, synced at build time (not pinned) |
| [WayDroid-ATV/android_vendor_waydroid](https://github.com/WayDroid-ATV/android_vendor_waydroid) | `ea47f8f3651a0e595ec6e4e3de05629e7f4d8eef` (manifests-37, patches) |
| [Shiro836/waydroid-nvidia](https://github.com/Shiro836/waydroid-nvidia) | `29ffa3a237b0d79a751748bd9bb82c50dd577808` (v0.2.0-rc10) |
| [cagedbird043/waydroid-a17-nvidia](https://github.com/cagedbird043/waydroid-a17-nvidia) | `fb834fbc1cdf40d8eedb4b0b48b577e4be7449ca` |
| ANGLE | the commit in waydroid-nvidia's `packaging/ci/pins.env` (`c1a25085…`) + its `angle/patches` |
| [supechicken/KernelSU](https://github.com/supechicken/KernelSU) | `b42ad45981ede55fa84ccdf102956349812e31a5` (kernel module, + the fork's `fput` fix) |
| KernelSU manager | `4e752f94` from the fork's release bundle `a17-20261111-1/KernelSU-4e752f94.bundle` (sha256 `012f1989…632a`) |
| [waydroid/waydroid](https://github.com/waydroid/waydroid) | `a33a5c0b31d89d6ce687381104b30aff4dd2d330` (+ waydroid-nvidia's and the fork's patches) |

The LineageOS tree follows the branch head. The patches below may need small rebases if LineageOS has moved on
since. That happened once here: one SetupWizard patch, covered in step 5.

## Build

All commands run as your normal user. Pick a workspace and keep this repository's checkout next to it:

```bash
export WS=~/waydroid-a17 REPO=~/waydroid-nvidia-android17
mkdir -p $WS/{src,nvidia,bin,out}
```

### 1. Tools

Put podman, `repo` and git-lfs into `$WS/bin`.

waydroid-nvidia's native build calls `docker run`. Add a small `docker` wrapper that runs rootless podman with your
uid kept inside the container, so the files it writes stay yours:

```bash
cd $WS
nix-build '<nixpkgs>' -A podman -o .podman && ln -sfn $WS/.podman/bin/podman bin/podman
nix-build '<nixpkgs>' -A gitRepo -o .repo-tool && ln -sfn $WS/.repo-tool/bin/repo bin/repo
nix-build '<nixpkgs>' -A git-lfs -o .git-lfs && ln -sfn $WS/.git-lfs/bin/git-lfs bin/git-lfs
cat > bin/docker <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = run ] && { shift; exec "$(dirname "$0")/podman" run --userns=keep-id "$@"; }
exec "$(dirname "$0")/podman" "$@"
EOF
chmod +x bin/docker
export PATH=$WS/bin:$PATH
```

Rootless podman needs `/etc/subuid` and `/etc/subgid` entries for your user. On NixOS, `users.users.<you>.autoSubUidGidRange = true;`.

### 2. The fork and waydroid-nvidia

```bash
cd $WS
git clone https://github.com/cagedbird043/waydroid-a17-nvidia.git publish
git -C publish checkout fb834fbc1cdf40d8eedb4b0b48b577e4be7449ca
git -C publish apply $REPO/patches/waydroid-a17-nvidia/*.patch

git clone https://github.com/Shiro836/waydroid-nvidia.git nvidia/waydroid-nvidia
cd nvidia/waydroid-nvidia
git checkout -b a17-local 29ffa3a237b0d79a751748bd9bb82c50dd577808
git am --committer-date-is-author-date --whitespace=nowarn $WS/publish/patches/waydroid-nvidia/*.patch
git am $REPO/patches/waydroid-nvidia/*.patch
```

The fork's product layer and build scripts go into the workspace:

```bash
cd $WS
mkdir -p nvidia/product scripts
rsync -a publish/nvidia-product/ nvidia/product/
cp publish/scripts/stage-product.sh publish/scripts/build.sh scripts/
```

### 3. Native bundle (Mesa NVK, Rust RM backend, Codec2 media libraries)

```bash
cd $WS/nvidia/waydroid-nvidia
packaging/native/build-native.sh
```

The output goes to `build/native-release`. Next, check that the checked-in Vulkan compute shaders regenerate
byte for byte from their sources. Use the build-env image tag that `podman images` shows (`native-buildenv:<hash>`):

```bash
R=$PWD; podman run --rm --userns=keep-id -v "$R:$R" -w "$R" -e HOME=$R/build/.buildenv-home -e PROLAPSE_ROOT=$R \
  native-buildenv:<hash> python3 nvidia-prolapse/driver-source/native/tools/gen-kernels.py --check
```

### 4. ANGLE

This builds ANGLE the way waydroid-nvidia's CI does: the pinned commit, its patches and its GN args. It runs in the
KernelSU manager image, built here and reused in step 8. The output is the vendor image's
`libEGL/GLESv2/GLESv1_CM_angle.so`.

```bash
cd $WS && podman build -t localhost/ksu-manager-build -f $REPO/containers/ksu-manager.Containerfile $REPO/containers
podman run --rm -it --userns=keep-id -e HOME=$WS/angle/home -v "$WS:$WS" -w "$WS" localhost/ksu-manager-build bash
# inside the container:
WN=$WS/nvidia/waydroid-nvidia; eval "$(grep -E '^ANGLE_(UPSTREAM|SHA)=' $WN/packaging/ci/pins.env)"
mkdir -p $WS/angle/home && cd $WS/angle
git clone https://chromium.googlesource.com/chromium/tools/depot_tools.git
export PATH=$PWD/depot_tools:$PATH DEPOT_TOOLS_UPDATE=0
git init angle && cd angle && git fetch "$ANGLE_UPSTREAM" "$ANGLE_SHA" && git checkout FETCH_HEAD
python3 scripts/bootstrap.py && echo "target_os = ['android']" >> .gclient
gclient sync --no-history -j8
git apply $WN/angle/patches/*.patch
out=$WS/nvidia/release/guest-prebuilts/vendor
for a in X64:x86_64:lib64 X86:x86:lib; do IFS=: read -r d gn lib <<<"$a"
  mkdir -p out/Android$d $out/$lib/egl && cp $WN/build/angle/args-$gn.gn out/Android$d/args.gn
  buildtools/linux64/gn gen out/Android$d && third_party/ninja/ninja -C out/Android$d libEGL libGLESv2 libGLESv1_CM
  cp out/Android$d/lib{EGL,GLESv2,GLESv1_CM}_angle.so $out/$lib/egl/
done
```

### 5. Android source

```bash
cd $WS/src
repo init -u https://github.com/LineageOS/android.git -b lineage-24.0 --git-lfs --depth=1 --no-clone-bundle
git clone https://github.com/WayDroid-ATV/android_vendor_waydroid.git $WS/atv-vendor
git -C $WS/atv-vendor checkout ea47f8f3651a0e595ec6e4e3de05629e7f4d8eef
mkdir -p .repo/local_manifests && cp $WS/atv-vendor/manifest_scripts/manifests-37/*.xml .repo/local_manifests/
repo sync -c -j8 --no-tags --no-clone-bundle --retry-fetches=5 --force-sync --optimized-fetch
git -C vendor/extra checkout ea47f8f3651a0e595ec6e4e3de05629e7f4d8eef   # ATV's patches at the pinned commit
# the WebView is a git-lfs file (364 MB); repo can leave it as a pointer, which fails the build at ~93%
(cd external/chromium-webview/prebuilt/x86_64 && git lfs install --local && git lfs pull && git lfs ls-files)   # "*" = fetched
```

Run WayDroid-ATV's patches (49 projects):

```bash
TERM=dumb bash vendor/extra/waydroid-patches/apply-patches.sh
```

If SetupWizard conflicts (LineageOS moved its files into `app/src/main`), apply that one patch by hand:

```bash
cd packages/apps/SetupWizard
git am --abort; git am --directory=app/src/main ../../../vendor/extra/waydroid-patches/base-patches-37/packages/apps/SetupWizard/0001-Skip-bluetooth-pairing-screen.patch
# if it still conflicts on firstAction:
sed -i 's/wizard:firstAction="bluetooth_setup">/wizard:firstAction="welcome">/' app/src/main/res/raw/lineage_wizard_script.xml app/src/main/res/raw-television/lineage_wizard_script.xml
git add app/src/main/res && git am --continue
cd $WS/src
```

Then apply the fork's Android 17 patches:

```bash
for e in external_minigbm:external/minigbm device_waydroid_waydroid:device/waydroid/waydroid \
         vendor_waydroid_init:vendor/waydroid/init build_blueprint:build/blueprint \
         external_wayland-protocols:external/wayland-protocols build_soong:build/soong \
         hardware_interfaces:hardware/interfaces hardware_waydroid:hardware/waydroid; do
  IFS=: read -r d p <<<"$e"; git -C $p am -3 $WS/publish/patches/$d/*.patch || break
done
```

The fork also carries about 67 security-hardening patches for `frameworks_base`, `frameworks_av` and other
projects. Its own README says they are not part of its released image, so they are not applied here.

### 6. Build container and signing keys

```bash
cd $WS
podman build --build-arg ROOT=$WS -t localhost/waydroid-a17-build -f $REPO/containers/android-build.Containerfile $REPO/containers
```

Generate your own platform, app, APEX and verity keys in `src/vendor/lineage-priv/keys`. LineageOS's inline signing
(`keys.mk`) then signs everything with them, so the build is `release-keys`, not AOSP's public test keys. Run this
in the container from `src/`. It takes about 10 minutes and produces about 180 certificates and 110 APEX keys.

```bash
podman run --rm -it --userns=keep-id -v "$WS:$WS" -w "$WS/src" localhost/waydroid-a17-build bash
# inside the container:
K=vendor/lineage-priv/keys; umask 077; mkdir -p $K
subject='/C=XX/O=Waydroid A17 local build/CN=Waydroid A17 local build'
cert() { [ -f $K/$1.pk8 ] || echo | development/tools/make_key $K/$1 "$subject" >/dev/null 2>&1 || [ -f $K/$1.pk8 ]; }
for c in bluetooth cyngn-app media networkstack nfc platform releasekey sdk_sandbox shared testcert testkey verity; do cert $c; done
names=$(grep -rhoE --include=Android.bp '(public|private)_key: *"[^":]+\.(avbpubkey|pem)"' . | sed -E 's/.*"(.+)\.(avbpubkey|pem)"/\1/' | grep -v / | sort -u)
certs=$(grep -rhoE --include=Android.bp 'certificate: *"[^":]+"' . | sed -E 's/.*"(.+)"/\1/' | grep -v / | sort -u)
for n in $names; do
  [ -f $K/$n.pem ] || openssl genrsa -out $K/$n.pem 4096 2>/dev/null
  [ -f $K/$n.avbpubkey ] || python3 external/avb/avbtool.py extract_public_key --key $K/$n.pem --output $K/$n.avbpubkey
done
# APEX public keys under the file names Android.bp gives them (one is com.android.vndk.pubkey, not .avbpubkey)
for p in $(grep -rhoE --include=Android.bp 'public_key: *"[^":]+"' . | sed -E 's/.*"(.+)"/\1/' | grep -v / | sort -u); do
  [ -f $K/$p ] || python3 external/avb/avbtool.py extract_public_key --key $K/${p%.*}.pem --output $K/$p
done
for n in $names $certs; do cert $n; done
echo 'PRODUCT_DEFAULT_DEV_CERTIFICATE := vendor/lineage-priv/keys/releasekey' > $K/keys.mk
```

These keys are private. Never commit them anywhere, and keep them for future builds: a system signed with different
keys can't update the apps in your existing Android data.

### 7. Build Android (two passes)

The Codec2 media service is built inside the Android tree. The native bundle is then re-pinned with it, and the
images are built against that bundle.

```bash
cd $WS
export WAYDROID_BUILD_JOBS=16 WAYDROID_BUILD_MEMORY=48g
LUNCH=lineage_nvidia_waydroid_x86_64-cp2a-userdebug
OUT=src/out/target/product/waydroid_nvidia_x86_64
SVC=vendor/odm/bin/hw/android.hardware.media.c2@1.2-service-nvprolapse
TAG=a17-local-$(git -C nvidia/waydroid-nvidia rev-parse --short HEAD)
stage() { podman run --rm --userns=keep-id -v "$WS:$WS" -w "$WS" localhost/waydroid-a17-build bash scripts/stage-product.sh; }

# pass 1: Codec2 service, against the bundle from step 3
WAYDROID_A17_WS=$WS python3 publish/.agents/skills/waydroid-a17-build/scripts/make-bundle.py \
  --base nvidia/waydroid-nvidia/build/native-release --out nvidia/build/native-a17-local --note "local from-source build" --release $TAG
stage
scripts/build.sh $LUNCH android.hardware.media.c2@1.2-service-nvprolapse

# re-pin the bundle with that service, then pass 2: the images
WAYDROID_A17_WS=$WS python3 publish/.agents/skills/waydroid-a17-build/scripts/make-bundle.py \
  --base nvidia/waydroid-nvidia/build/native-release --out nvidia/build/native-a17-local --note "local from-source build" --release $TAG \
  --service $OUT/$SVC
stage
scripts/build.sh $LUNCH systemimage vendorimage
```

Check that the images carry exactly the bundle's binaries:

```bash
B=nvidia/build/native-a17-local
cmp $OUT/$SVC $B/payload/odm/bin/hw/android.hardware.media.c2@1.2-service-nvprolapse
for l in lib64 lib; do
  cmp $OUT/vendor/$l/libnv_bionic_native.so $B/payload/vendor_extra/$l/libnv_bionic_native.so
  cmp $OUT/vendor/$l/egl/libEGL_nvrm.so $B/payload/vendor/$l/egl/libEGL_nvrm.so
done
```

### 8. KernelSU manager (optional)

Only for root (`withKernelSU = true`); otherwise go to step 9.

```bash
mkdir -p $WS/ksu/dl && cd $WS/ksu
curl -fLo dl/KernelSU-4e752f94.bundle https://github.com/cagedbird043/waydroid-a17-nvidia/releases/download/a17-20261111-1/KernelSU-4e752f94.bundle
echo '012f19894b81ae606f17bcec0673e16ce3d810bdf1c881abc888cfdd8c81632a  dl/KernelSU-4e752f94.bundle' | sha256sum -c
git clone https://github.com/supechicken/KernelSU src
git -C src fetch ../dl/KernelSU-4e752f94.bundle HEAD:refs/heads/fork-maintained
git clone src KernelSU && git -C KernelSU checkout --detach 4e752f941797dfe203788d618e026abf5a1088b5
git -C KernelSU fetch ../src 'refs/tags/*:refs/tags/*'
git -C KernelSU rev-list --count HEAD   # must print 2713 (versionCode 32713); the clone must not be shallow
mkdir -p manager && cp $WS/publish/kernelsu/manager/{build-manager.sh,generate-key.sh,sign-manager.sh,x86_64.init.gradle,apk_certificate.py} manager/
```

Build ksud and the app:

```bash
podman run --rm -v "$PWD/KernelSU:/work/KernelSU" -v "$PWD/manager/build-manager.sh:/work/build-manager.sh:ro" \
  -v "$PWD/manager/x86_64.init.gradle:/work/x86_64.init.gradle:ro" -v ksu-gradle-cache:/root/.gradle \
  -v ksu-cargo-cache:/root/.cargo/registry -v ksu-cargo-git:/root/.cargo/git localhost/ksu-manager-build bash /work/build-manager.sh
```

Make your signing key. The scripts read its settings from `keystore/README`, which never leaves this folder:

```bash
umask 077; mkdir -p keystore
python3 -c 'import secrets; print("KEYSTORE_FILE=/work/keystore/ksu-local.jks\nKEY_ALIAS=ksu-local\nKEYSTORE_PASSWORD=%s\nKEY_PASSWORD=%s" % (secrets.token_hex(24), secrets.token_hex(24)))' > keystore/README
podman run --rm -v "$PWD:/work" localhost/ksu-manager-build bash /work/manager/generate-key.sh
```

Sign the app (v2 only, which KernelSU requires) and print the values the kernel module needs:

```bash
podman run --rm -v "$PWD:/work" localhost/ksu-manager-build bash /work/manager/sign-manager.sh
python3 manager/apk_certificate.py out/KernelSU_*.apk     # prints KSU_EXPECTED_SIZE and KSU_EXPECTED_HASH
```

The size and hash describe your public certificate, so they are safe to put in your NixOS config. The keystore is
not: keep it private and back it up. A manager signed with another key is refused by the module.

### 9. Add the images to the Nix store

The vendor image becomes a Waydroid OTA zip plus its channel JSON. `vendor-ota.py` refuses an image that was built
against a different bundle. Collect it together with system.img, the bundle and, with KernelSU, the manager app. Use the same
shell as step 7, since this reuses `$OUT`, `$B` and `$TAG`:

```bash
cd $WS
D=out/waydroid-a17-$TAG; mkdir -p $D
cp $OUT/system.img $D/
podman run --rm --userns=keep-id -v "$WS:$WS" -w "$WS" localhost/waydroid-a17-build \
  python3 nvidia/waydroid-nvidia/packaging/vendor-ota.py $OUT/vendor.img $B/BUILD-RECORD.json $D --tag v$TAG --repo local/waydroid-a17
tar --zstd -C $B -cf $D/waydroid-a17-nvidia-native-x86_64-$TAG.tar.zst .
cp ksu/out/KernelSU_v3.3.1-33-g4e752f94_32713-local.apk $D/   # only with KernelSU (step 8)
chmod -R a+rX,go-w $D
nix-store --add-fixed --recursive sha256 $D
nix hash path $D     # -> imagesHash
echo $TAG            # -> tag
```

Keep `--tag v$TAG --repo local/waydroid-a17` as written: `vendor-ota.py` only takes tags that start with `v`, and
the module rewrites that placeholder URL to a path in the Nix store.

## Install on NixOS

1. Copy [`nixos/waydroid-a17.nix`](nixos/waydroid-a17.nix) next to your `configuration.nix`. Fill in `tag` and
   `imagesHash` at the top. For root, also set `withKernelSU = true`, `ksuExpectedSize` and `ksuExpectedHash`.
   Optionally set `deviceIdentity` (see "Device identity" below).
2. Add `imports = [ ./waydroid-a17.nix ];` and remove any other `virtualisation.waydroid` setup.
3. If Waydroid was already set up with other images, stop it and **move** its data aside. The setup service refuses
   to touch a Waydroid initialized from other images.

   ```bash
   waydroid session stop; sudo systemctl stop waydroid-container
   sudo mv /var/lib/waydroid /var/lib/waydroid.old
   mv ~/.local/share/waydroid ~/.local/share/waydroid.old
   sudo mv /var/lib/waydroid-nvidia /var/lib/waydroid-nvidia.old   # if present
   ```

4. Try it with `test` first. A `test` generation is gone after a reboot if anything goes wrong, which matters with
   KernelSU: it patches the kernel's syscall dispatcher.

   ```bash
   sudo nixos-rebuild test
   systemctl status waydroid-nvidia-setup waydroid-container   # and kernelsu, with KernelSU
   ```

5. Start Android with `waydroid session start`. With KernelSU, set up root once per Android data folder:

   ```bash
   waydroid session start &
   waydroid-kernelsu-setup
   ```

   Open the KernelSU app. It should say **Working (LKM)**.
   If `kernelsu.service` fails, `journalctl -u kernelsu` shows the reason (for example `Unknown symbol …`: a
   kernel symbol the module needs that your kernel doesn't provide).
6. If everything works: `sudo nixos-rebuild switch`.

To check the GPU path, run `sudo waydroid shell -- dumpsys SurfaceFlinger | grep GLES`. It should name ANGLE on Vulkan
(NVK) on your NVIDIA GPU.

Three warnings at first boot are expected:

- **"There's an internal problem with your device. Contact your manufacturer for details."** Android 17 shows this
  at every start when its vendor-interface (VINTF) compatibility check fails (which part fails wasn't pinned down;
  the check includes the host's kernel). Press OK. Android 13 skipped that check on Waydroid.
- **"Low battery" in Google's setup**, on a PC without a battery. Run
  `sudo waydroid shell -- dumpsys battery set level 100` and finish setup; the override lasts until Android restarts.
- **"Missing DMA-BUF support"** (a notification) when the host kernel has no DMA-BUF heaps (`/dev/dma_heap`). NixOS's
  default kernel doesn't (`CONFIG_DMABUF_HEAPS` is off); YouTube still played. Waydroid passes `/dev/dma_heap` in
  whenever the host has it. Enabling it needs a kernel built with `DMABUF_HEAPS` and `DMABUF_HEAPS_SYSTEM`.

After an NVIDIA driver update or a new build, `waydroid-nvidia-setup.service` re-gates and reinstalls the vendor
image by itself.

## Device identity (optional)

By default Android reports itself as LineageOS on `waydroid_nvidia_x86_64`. To have apps see a real phone model
instead, set `deviceIdentity` in the module. For example, a Galaxy S26 (global model SM-S942B, codename `m1s`):

```nix
deviceIdentity = {
  manufacturer = "samsung";
  model = "SM-S942B";
  fingerprint = "samsung/m1sxxx/m1s:17/CP2A.260605.016/S942BXXS6BZK1:user/release-keys";
};
```

- **Where the values go:** the module writes them into Waydroid's `[properties]`, which become
  `/vendor/waydroid.prop`. Android loads that file after every `build.prop`, so its values win in every partition.
- **What changes:** brand, manufacturer, model, device and product name, all fingerprints, build type and tags,
  incremental and display ID.
- **What apps see:** `Build.MANUFACTURER`, `MODEL`, `BRAND`, `DEVICE`, `PRODUCT`, `FINGERPRINT`, `TYPE`, `TAGS` and
  `DISPLAY` all match.
- **Fingerprint:** it is built in Samsung's format from public values: the S26's codename, the latest Android 17
  firmware (S942BXXS6BZK1, November 2026) and this build's own build ID. The S26's real fingerprint isn't published.
  If you have the phone, use its `getprop ro.build.fingerprint` instead.
- **First boot after a change:** Android treats a new fingerprint like a system update, so the next boot rescans
  apps once. Setting it back to `null` removes the properties again.

This changes what apps are *told*. It doesn't make Waydroid a phone, and these things still give it away:

- **CPU:** the CPU is x86_64. The ABI list starts with `x86_64`, and `/proc/cpuinfo` shows your Intel or AMD chip.
- **GPU:** the GPU strings say ANGLE / NVK / NVIDIA, not Samsung's Xclipse.
- **Hardware:** there are no sensors, no telephony or IMEI, and no Samsung software (One UI, Knox, Samsung account
  features).
- **Waydroid traces:** `ro.hardware=waydroid`, the `waydroid.*` properties and LineageOS's `ro.lineage.*`
  properties remain.
- **Play Integrity:** device integrity needs hardware-backed attestation, so changed properties don't pass it.
  Root from KernelSU, if enabled, can also be detected unless it is hidden.

## What was verified

- **Shaders:** the Vulkan compute shaders regenerate byte-identically from source (`gen-kernels.py --check`).
- **Native bundle:** every binary in the bundle and in the vendor image matches its BUILD-RECORD.json sha256. The
  setup checks this again at every container start.
- **ARM translation:** `libndk_translation.so` and `ndk_translation_program_runner_binfmt_misc_arm64` are
  byte-identical to Google's Android 17 SDK emulator image (x86_64-37.0 r06, CE2A.260420.019).
- **Google apps:** the GApps APKs carry Google's signatures (apksigner).
- **Not verified: Widevine.** It comes from Celadon (L3) as a prebuilt and was not checked against anything.
- **On hardware:** on an RTX 5070 Ti with driver 595.112.07 and Linux 6.18.66, Android 17 boots to the launcher,
  SurfaceFlinger renders with ANGLE on Vulkan (NVK), and `kernelsu.ko` loads and registers its hooks.

## Security notes

- **With KernelSU, root in Android is effectively root on your computer.** Waydroid runs in a privileged LXC container that shares
  the host's user IDs. Grant root in the KernelSU app only to apps you would trust with host root.
- **KernelSU, if enabled, runs in your host kernel.** It loads as an out-of-tree module that patches the syscall dispatcher, and it
  is `waydroid-experimental` code. A bug there can crash the whole machine, not just Android.
- **The build is `userdebug`** (`adb root` works), signed with your own release keys.
- **Security patch level:** whatever LineageOS 24.0 had when you synced (2026-11-01 for this build). Re-sync and
  rebuild to update it.
- **Modes:** the module installs only the default `nvidia-prolapse` mode. waydroid-nvidia's `venus` and `glibc-shim`
  modes would also need its guest tarballs and a virglrenderer build.

## Licenses and credits

- **Licenses:** the files written for this repository are MIT ([LICENSE](LICENSE)). The patches under `patches/`
  modify upstream projects and keep their licenses. The Containerfiles are adapted from the fork's.
- **WayDroid-ATV:** the LineageOS device tree and patches.
- **Shiro836/waydroid-nvidia:** the NVIDIA stack (NVK, the Rust RM backend, the vendor image tooling).
- **cagedbird043/waydroid-a17-nvidia:** the Android 17 port and the maintained KernelSU.
- **supechicken/KernelSU** and **tiann/KernelSU:** KernelSU.
- **The Waydroid, LineageOS, Mesa and ANGLE projects.**

# Surface Pro 4 Tools

Bash diagnostic, kernel-management, and hardware restoration utilities for running **Ubuntu Linux (24.04)** on a **Microsoft Surface Pro 4** (`linux-surface` kernel, `iptsd` touch/pen, PipeWire/WirePlumber audio, and Intel IPU3 cameras via `libcamera` + `v4l2loopback`).

> **OS Warning:** These scripts target **Ubuntu Linux on Surface Pro 4** and must **not** be executed on Windows. `.gitattributes` enforces LF (`\n`) line endings for `*.sh` files when edited on Windows.

## Utilities on `main`

### 1. `restore_surface_media.sh`
Modular hardware diagnostic and recovery script for Touch/Stylus, Audio, and Cameras.

**Usage (run as normal desktop user, NOT `sudo` — it calls `systemctl --user` and resets user state while invoking `sudo` internally for system steps):**
```bash
./restore_surface_media.sh [OPTIONS]
```

**Options:**
- `-s, --status`: Non-destructive diagnostics for kernel (`linux-surface`), `iptsd` / `/dev/hidraw*`, PipeWire/WirePlumber, and IPU3 camera config/modules (exits immediately).
- `-a, --auto`: Inspects subsystems and conditionally restores failing ones (note: camera auto-check only tests whether `/usr/share/libcamera/ipa/ipu3/ov8865.yaml` exists, not `dw9719` or `v4l2loopback`).
- `-t, --touch`: Reloads `hid_multitouch`/`surface_hid` modules and restarts `iptsd@*.service`.
- `-u, --audio`: Stops PipeWire/WirePlumber user units, **permanently deletes `~/.local/state/pipewire` and `~/.local/state/wireplumber`** (factory-resetting saved audio routing/volumes), and restarts `pipewire.service` + `wireplumber.service`.
- `-c, --camera`: Writes `/usr/share/libcamera/ipa/ipu3/ov8865.yaml` (`Af`, `Agc`, `Awb`, `ToneMapping`), symlinks `INT347A.yaml`, **overwrites `uncalibrated.yaml`**, writes `/etc/modules-load.d/surface-camera.conf`, loads `dw9719` + `v4l2loopback` (`video_nr=42`, `card_label="Surface Bridge"`, `exclusive_caps=0`), clears `~/.cache/gstreamer-1.0`, and restarts `pipewire` + `wireplumber`. *(Note: does not unload an already-loaded `v4l2loopback` module before `modprobe`.)*
- `-A, --all`: Restores Camera → Audio → Touch (default when no option is passed).
- `-h, --help`: Display help text.

### 2. `configure_surface_kernel.sh`
Locks the system to `linux-image-6.18.7-surface-1` to avoid Intel IPU3 camera regressions on newer kernels (`6.19` / `7.0`).

**Usage:**
```bash
sudo ./configure_surface_kernel.sh
sudo reboot
```

**Prerequisites & Behavior:**
- **Assumes the `linux-surface` APT repository and GPG key are already configured.**
- Sets `DEBIAN_FRONTEND=noninteractive` and `NEEDRESTART_MODE=a`, purges generic/HWE Ubuntu kernels plus all installed `6.19*` and `7.0.0-*` kernels (including a running kernel), and removes `linux-image-surface` / `linux-headers-surface` metapackages.
- Installs `linux-image-6.18.7-surface-1`, `linux-headers-6.18.7-surface-1`, `iptsd`, `v4l2loopback-utils`, `git`, and `build-essential`, then runs `apt-mark hold` on the `6.18.7-surface-1` image and headers.
- Clones `https://github.com/umlaeute/v4l2loopback.git` (`--depth 1`) into a temp directory and builds/installs `v4l2loopback.ko` from source for `KERNELRELEASE="6.18.7-surface-1"`, runs `depmod -a`, writes `/etc/modules-load.d/surface-camera.conf` (`dw9719`, `v4l2loopback`), and updates `/etc/default/grub` (`GRUB_TIMEOUT_STYLE=menu`, `GRUB_TIMEOUT=3`) + `update-grub`.

### 3. `bridge_camera.sh`
Interactive GStreamer + `libcamera` bridge exposing the Surface Pro 4 Front (`CAMF`) or Rear (`CAMR`) camera on **`/dev/video42`** (`card_label="Surface Bridge"`, `exclusive_caps=0` for Zoom detection) at `1280×720` (`YUYV`/`YUY2`).

**Usage (prompts for `sudo` internally for `modprobe`):**
```bash
./bridge_camera.sh
```

- **Dependencies:** `gstreamer1.0-tools`, `gstreamer1.0-libcamera`, `gstreamer1.0-plugins-base`, `gstreamer1.0-plugins-good`, `v4l-utils`.
- **Controls:** Starts on `FRONT`, `[s]` switches between `FRONT` (`\_SB_.PCI0.I2C2.CAMF`) and `REAR` (`\_SB_.PCI0.I2C3.CAMR`, with `videoflip method=horizontal-flip`), `[q]` stops the pipeline and unloads `v4l2loopback`.

### 4. `apply_camera_fix.sh`
Standalone script that writes `/usr/share/libcamera/ipa/ipu3/ov8865.yaml` (tuning `Af`, `Agc`, `Awb`, `ToneMapping` to fix rear camera green tint) and creates/overwrites `INT347A.yaml` and `uncalibrated.yaml`. Must be invoked as root (`sudo ./apply_camera_fix.sh`); overlaps with `restore_surface_media.sh -c`.

## Hardware, Security & Maintenance Caveats

- **Destructive / High-Impact Operations:**
  - `configure_surface_kernel.sh` purges existing `6.19*`/`7.0.0-*` kernels *before* fetching `6.18.7-surface-1` via `apt-get`, clones/compiles unpinned upstream `v4l2loopback` `HEAD` from GitHub as `root`, and places an indefinite `apt-mark hold` on `6.18.7-surface-1` (blocking kernel security updates until manually unheld).
  - `restore_surface_media.sh -c` and `apply_camera_fix.sh` overwrite `/usr/share/libcamera/ipa/ipu3/uncalibrated.yaml` (which may be reset by future `libcamera` APT upgrades).
  - `bridge_camera.sh` unloads `v4l2loopback` on launch and exit, affecting any other process using virtual video devices.
- **Known Script Quirks on `main`:**
  - `restore_surface_media.sh` checks `systemctl is-active "iptsd@*.service" | grep -c "active"`, which also matches `"inactive"` as a substring.
  - `bridge_camera.sh` lacks a `SIGINT`/`SIGTERM`/`EXIT` `trap` (Ctrl+C can leave `gst-launch-1.0` running) and spawns duplicate pipelines if any key other than `s` or `q` is pressed.
  - `origin/fix/camera-pipeline-restoration` contains newer camera/bridge fixes that have not yet been merged into `main`.

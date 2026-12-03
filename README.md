# Surface Pro 4 Tools

Bash diagnostic, kernel-management, and hardware restoration utilities for running **Ubuntu Linux (24.04)** on a **Microsoft Surface Pro 4** (`linux-surface` kernel, `iptsd` touch/pen, PipeWire/WirePlumber audio, and Intel IPU3 cameras via `libcamera` + `v4l2loopback`).

> **OS Warning:** These scripts target **Ubuntu Linux on Surface Pro 4** and must **not** be executed on Windows. `.gitattributes` enforces LF (`\n`) line endings for `*.sh` files when edited on Windows.

## Utilities

### 1. `restore_surface_media.sh`
Modular hardware diagnostic and recovery script for Touch/Stylus, Audio, and Cameras.

**Usage (recommended as normal desktop user; also works under `sudo` — it resolves the desktop user session for PipeWire/WirePlumber user units and cache/state paths, and invokes `sudo` internally only when needed):**
```bash
./restore_surface_media.sh [OPTIONS]
```

**Options:**
- `-s, --status`: Non-destructive diagnostics for kernel (`linux-surface`), `iptsd` / `/dev/hidraw*`, PipeWire/WirePlumber (with live runtime fallback if D-Bus is unavailable), and IPU3 camera config/modules (exits immediately).
- `-a, --auto`: Inspects subsystems and conditionally restores failing ones (note: camera auto-check only tests whether `/usr/share/libcamera/ipa/ipu3/ov8865.yaml` exists, not `dw9719` or `v4l2loopback`).
- `-t, --touch`: Escalating Touchscreen & Stylus recovery with stability verification (1: `udevadm trigger --action=add` + `iptsd-systemd` restart; 2: `ipts` kernel module reload; 3: dedicated IPTS MEI PCI controller unbind/rebind). Exits non-zero with recent `iptsd` logs if touch still fails to stabilize.
- `-u, --audio`: Stops PipeWire/WirePlumber/PipeWire-Pulse user units, **permanently deletes `~/.local/state/pipewire` and `~/.local/state/wireplumber`** (factory-resetting saved audio routing/volumes), restarts the audio sockets/services, and verifies recovery.
- `-c, --camera`: Writes `/usr/share/libcamera/ipa/ipu3/ov8865.yaml` (`Af`, `Agc`, `Awb`, `ToneMapping`), symlinks `INT347A.yaml`, **overwrites `uncalibrated.yaml`**, writes `/etc/modules-load.d/surface-camera.conf`, loads `dw9719` + `v4l2loopback` (`video_nr=42`, `card_label="Surface Bridge"`, `exclusive_caps=0`), and clears `~/.cache/gstreamer-1.0`. *(Note: does not unload an already-loaded `v4l2loopback` module before `modprobe`.)*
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
- **Controls:** Starts on `FRONT`, `[s]` switches between `FRONT` (`\_SB_.PCI0.I2C2.CAMF`, `1280×720`) and `REAR` (`\_SB_.PCI0.I2C3.CAMR`, captured at `1920×1080` via `still-capture` role to avoid `ov8865`'s broken `1632×1224` CIO2 binned mode and downscaled to `1280×720`), `[q]` (or `Ctrl+C`) cleanly terminates the active GStreamer pipeline via `trap`.

## Hardware, Security & Maintenance Caveats

- **Destructive / High-Impact Operations:**
  - `configure_surface_kernel.sh` purges existing `6.19*`/`7.0.0-*` kernels *before* fetching `6.18.7-surface-1` via `apt-get`, clones/compiles unpinned upstream `v4l2loopback` `HEAD` from GitHub as `root`, and places an indefinite `apt-mark hold` on `6.18.7-surface-1` (blocking kernel security updates until manually unheld).
  - `restore_surface_media.sh -c` overwrites `/usr/share/libcamera/ipa/ipu3/uncalibrated.yaml` (which may be reset by future `libcamera` APT upgrades).
- **Known Hardware Quirks (`6.18.7-surface-1`):**
  - The rear `ov8865` sensor's `1632×1224` binned CIO2 mode hits a payload-length mismatch (`payload length is 2585088, received 2588672`) and stalls on a green frame when apps request `1280×720` directly via `libcamera`. `bridge_camera.sh` works around this by capturing the rear camera at `1920×1080` (`still-capture` role → full `3264×2448` sensor mode) and downscaling to `1280×720` on `/dev/video42`.
- **Branches:**
  - `origin/fix/camera-pipeline-restoration` contains additional libcamera `/usr/local` conflict checks that have not yet been merged into `main`.

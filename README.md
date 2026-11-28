# HandBrakeCLI 1.3.0 — Debian Stretch (armhf) installer

Builds and installs a working `HandBrakeCLI` for **Debian Stretch on armhf**, specifically the Asus Tinkerboard S, where the stock x265 ARM assembly code crashes deterministically during HEVC encoding (`x265_10bit::Search::codeIntraLumaQT()`, ~frame 94–103).

The fix: disable x265's NEON assembly (`-DENABLE_ASSEMBLY=OFF`) so the pure-C fallback compiles, plus a few contrib/namespace patches that make the build idempotent on Stretch's gcc 4.9 toolchain. Verified by a full encode through the old crash zone.

## Requirements
- Debian **Stretch (9.x)**, armhf (armv7l) — the script checks and bails otherwise
- `sudo` access for apt + directory ownership
- Disk: ~2 GB free in the current directory (source tree + build artifacts)
- Build time on armhf: roughly 1–2 hours

## Usage
```Quick
curl -fsSL [https://raw.githubusercontent.com/krazeedrivr/HandkbrakeCLI-on-Tinkerboard-S/main/hb-install.sh](https://raw.githubusercontent.com/krazeedrivr/HandkbrakeCLI-on-Tinkerboard-S/main/hb-install.sh) | sudo bash
```

OR

```bash
git clone [https://github.com/krazeedrivr/HandkbrakeCLI-on-Tinkerboard-S ](https://github.com/krazeedrivr/HandkbrakeCLI-on-Tinkerboard-S.git)
cd HandkbrakeCLI-on-Tinkerboard-S 
sudo bash hb-install.sh
```

Run it from whatever directory you like, although my recommendation is not on the emmc — **all artifacts live in the current directory**:

| Directory | Purpose |
|---|---|
| `./hbcli-src` | HandBrake source + build tree (WORK) |
| `./handbrakecli/bin/HandBrakeCLI` | installed binary (PREFIX) |
| `./hb-temp` | downloads + all build logs (TDIR — override with `TDIR=/elsewhere`) |

The script is idempotent: safe to re-run, and any failure rolls back the whole install (source tree, install prefix, and any apt packages it added). A stretch-backports apt source is added automatically if missing. After installing, a smoke test encodes a real HEVC clip through the crash zone.

## Putting it on your PATH
The installer prints this at the end — run it yourself:

```bash
sudo cp ./handbrakecli/bin/HandBrakeCLI /usr/bin/ && sudo chmod 755 /usr/bin/HandBrakeCLI
# verify:
HandBrakeCLI --version
```

## Cleanup (optional)
After a successful install + smoke test you can delete `./hbcli-src` and `./hb-temp`; keep `./handbrakecli` until you've moved the binary.

# HandBrakeCLI 1.3.0 — Debian Stretch (armhf) installer

<<<<<<< HEAD
Builds and installs a working `HandBrakeCLI` for **Debian Stretch on armhf** (e.g. Raspberry Pi 2/3, Tinker Board), where the stock x265 ARM assembly code crashes deterministically during HEVC encoding (`x265_10bit::Search::codeIntraLumaQT()`, ~frame 94–103).
=======
Builds and installs a working `HandBrakeCLI` for **Debian Stretch on armhf**, specifically the Asus Tinkerboard S, where the stock x265 ARM assembly code crashes deterministically during HEVC encoding (`x265_10bit::Search::codeIntraLumaQT()`, ~frame 94–103).
>>>>>>> origin/main

The fix: disable x265's NEON assembly (`-DENABLE_ASSEMBLY=OFF`) so the pure-C fallback compiles, plus a few contrib/namespace patches that make the build idempotent on Stretch's gcc 4.9 toolchain. Verified by a full encode through the old crash zone.

## Requirements
- Debian **Stretch (9.x)**, armhf (armv7l) — the script checks and bails otherwise
- `sudo` access for apt + directory ownership
- Disk: ~2 GB free in the current directory (source tree + build artifacts)
- Build time on armhf: roughly 1–2 hours

> Stretch is EOL: `deb.debian.org` no longer serves it. The script automatically
> rewrites dead `deb.debian.org`/`security.debian.org` sources to
> `archive.debian.org`, adds `stretch-backports` if missing, and relaxes apt's
> Valid-Until check (via `apt.conf.d` — old apt has no `[opt]` source syntax).

## Usage
```Quick
curl -fsSL https://raw.githubusercontent.com/krazeedrivr/HandkbrakeCLI-on-Tinkerboard-S/main/hb-install.sh | sudo bash
```

OR

```bash
git clone https://github.com/krazeedrivr/HandkbrakeCLI-on-Tinkerboard-S.git
cd HandkbrakeCLI-on-Tinkerboard-S 
sudo bash hb-install.sh
```

Run it from whatever directory you like, although my recommendation is not on the emmc — **all artifacts live in the current directory**:

| Directory | Purpose |
|---|---|
| `./hbcli-src` | HandBrake source + build tree (WORK) |
| `./hbcli-src/tools` | build-only tools (nasm) — deliberately NOT in the install prefix |
| `./handbrakecli/bin/HandBrakeCLI` | installed binary (PREFIX) — contains only the CLI |
| `./hb-temp` | downloads, build logs, apt package manifest (TDIR — override with `TDIR=/elsewhere`) |

The script is idempotent: safe to re-run, and any failure rolls back the whole install (source tree, install prefix, and any apt packages it added).

## Post-install smoke test
After installing, the script runs a real HEVC encode (lavfi `testsrc` clip, 250 frames) through the old crash zone. `--crop 0:0:0:0` is required: auto-cropping the test pattern yields a picture below x265's minimum CTU and fails on every run. The test pattern itself encodes quickly; the point is passing through the code path, so this finishes in a minute or two on armhf.

If the smoke encode fails, the install is kept and the exact manual rollback commands are printed.

## Putting it on your PATH
The installer prints this at the end — run it yourself:

```bash
sudo cp ./handbrakecli/bin/HandBrakeCLI /usr/bin/ && sudo chmod 755 /usr/bin/HandBrakeCLI
# verify:
HandBrakeCLI --version
```

## Cleanup (optional)
After a successful install + smoke test you can delete `./hbcli-src` and `./hb-temp`; keep `./handbrakecli` until you've moved the binary.

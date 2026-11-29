# Patches

The scripts in this directory run **during the Docker build**, not at container
runtime.

Flow (builder stage in the `Dockerfile`):

1. HandBrake sources are cloned to `/build/HandBrake`.
2. `COPY patches/ /tmp/patches/` copies this directory into the image.
3. `for patch in /tmp/patches/*.sh; do sh "${patch}"; done` runs every script in
   alphabetical order; the working directory is `/build/HandBrake` and the
   scripts are called without arguments, so they patch `.`.
4. `configure` and `make` follow.

Rules for new patches:

- Name them `NN-name.sh`; the number sets the order.
- A script must be idempotent and exit non-zero when its anchor is missing, so
  the build fails loudly instead of producing an unpatched binary.
- `PATCHES.md` itself is not executed (no `.sh`).

## 50-apply-nvdec-fix.sh

Sizes the NVDEC decoder surface pool in `libhb/decavcodec.c`.

HandBrake sets `extra_hw_frames` for QSV, MF (D3D11VA) and AMF, but not for
`AV_HWDEVICE_TYPE_CUDA`. FFmpeg then uses only the DPB size from the SPS, which
is too small for the libhb frame FIFO. The decoder reports
`No decoder surfaces left`, HandBrake still exits with "Encode done!" and status
0, and the automatic converter moves the source to the trash.

The patch:

- adds `nvdecExtraHwFrames()` and sets `extra_hw_frames` for CUDA decodes,
- sets `pv->threads = 1`, since hardware decoding is incompatible with frame
  threading,
- adds `ret` to the `error transferring data to system memory` message,
- works through anchors (`decavcodecvInit`, the log message, `hb_avcodec_open`)
  instead of line numbers, and is idempotent (marker `nvdec-extra-hw-frames`).

Environment variables:

| Variable | Default | Effect |
| --- | --- | --- |
| `NVDEC_EXTRA_HW_FRAMES` | `48` | Build time: compiled-in default. Runtime: overrides it, valid 1–1024. |

Usage: `50-apply-nvdec-fix.sh [handbrake-source-dir]` (default `.`).

#!/bin/sh
#
# Anchor-based patch for HandBrake: size the NVDEC decoder surface pool.
#
# HandBrake sets extra_hw_frames for QSV, MF (D3D11VA) and AMF, but has no
# branch for AV_HWDEVICE_TYPE_CUDA.  For CUDA it therefore leaves FFmpeg's
# default in place, which is just the DPB size derived from the SPS.  That is
# too small for libhb's frame FIFO, so the decoder runs out of surfaces:
#
#   [hevc @ ...] No decoder surfaces left
#   [hevc @ ...] Error constructing the frame RPS.
#
# HandBrake then still reports "Encode done!" and exit status 0 while having
# dropped most of the frames, so the automatic converter marks the file as
# successfully converted and moves the source to the trash.
#
# The patch is applied by anchor rather than by line number or a fixed diff
# context, so it keeps working as upstream moves code around.  It is
# idempotent and fails the build loudly if the anchor disappears.
#
# The build-time value is only the default.  The generated code reads
# NVDEC_EXTRA_HW_FRAMES from the environment of the HandBrake process and
# overrides the compiled-in value when it holds an integer in 1..1024, so a
# finished container can be tuned with `docker run -e NVDEC_EXTRA_HW_FRAMES=64`.
# Invalid values are logged and ignored.
#
# Usage: 50-apply-nvdec-fix.sh [handbrake-source-dir]
# Env:   NVDEC_EXTRA_HW_FRAMES (default 48)

set -eu

SRC="${1:-.}"
FILE="${SRC}/libhb/decavcodec.c"
FRAMES="${NVDEC_EXTRA_HW_FRAMES:-48}"
MARKER="nvdec-extra-hw-frames"

if [ ! -f "${FILE}" ]; then
    echo "ERROR: ${FILE} not found" >&2
    exit 1
fi

case "${FRAMES}" in
    ''|*[!0-9]*)
        echo "ERROR: NVDEC_EXTRA_HW_FRAMES must be a positive integer, got '${FRAMES}'" >&2
        exit 1
        ;;
esac

if [ "${FRAMES}" -lt 1 ]; then
    echo "ERROR: NVDEC_EXTRA_HW_FRAMES must be at least 1, got '${FRAMES}'" >&2
    exit 1
fi

if grep -q "${MARKER}" "${FILE}"; then
    echo "nvdec-extra-hw-frames: already applied, skipping."
    exit 0
fi

tmp="$(mktemp)"

if ! awk -v frames="${FRAMES}" -v marker="${MARKER}" '
    { line[NR] = $0 }

    # Primary anchor: the decoder init function itself.
    /^static int decavcodecvInit[[:space:]]*\(/ { func_start = NR }

    # Fallback anchor: the unique log message emitted by that function.
    /decavcodecvInit: avcodec_open failed/ { init_log = NR }

    END {
        open_line = 0

        # Preferred: first hb_avcodec_open() call inside decavcodecvInit().
        # decavcodecvWork() has an identical call, so the search is bounded by
        # the next function definition.
        if (func_start) {
            for (i = func_start; i <= NR; i++) {
                if (line[i] ~ /hb_avcodec_open\( *pv->context/) {
                    open_line = i
                    break
                }
                if (i > func_start && line[i] ~ /^static int decavcodec/) {
                    break
                }
            }
        }

        # Fallback: walk back from the log message to its hb_avcodec_open().
        if (!open_line && init_log) {
            for (i = init_log; i > 0; i--) {
                if (line[i] ~ /hb_avcodec_open\( *pv->context/) {
                    open_line = i
                    break
                }
            }
        }

        if (!open_line) {
            print "ERROR: could not locate hb_avcodec_open() in decavcodecvInit()" > "/dev/stderr"
            print "ERROR: neither the function definition nor the log message anchor matched" > "/dev/stderr"
            exit 1
        }

        # The helper must sit in front of the enclosing function definition.
        helper_line = func_start
        if (!helper_line) {
            for (i = open_line; i > 0; i--) {
                if (line[i] ~ /^static /) {
                    helper_line = i
                    break
                }
            }
        }
        if (!helper_line) {
            print "ERROR: could not locate the function definition for the helper" > "/dev/stderr"
            exit 1
        }

        for (i = 1; i <= NR; i++) {
            if (i == helper_line) {
                print "#if HB_PROJECT_FEATURE_NVDEC"
                print "/* " marker ": runtime override for the NVDEC surface pool size."
                print " * The value compiled in below is only the default; the environment"
                print " * variable NVDEC_EXTRA_HW_FRAMES of the HandBrake process wins when it"
                print " * holds an integer in 1..1024. Invalid values are logged and ignored."
                print " * The result is cached, so the variable is read once per process. */"
                print "static int nvdecExtraHwFrames(void)"
                print "{"
                print "    /* 0 means \"not computed yet\"; it is never a valid pool size, so it"
                print "     * cannot be mistaken for a real result. */"
                print "    static int frames = 0;"
                print ""
                print "    if (frames == 0)"
                print "    {"
                print "        int value       = " frames ";"
                print "        const char *env = getenv(\"NVDEC_EXTRA_HW_FRAMES\");"
                print ""
                print "        if (env != NULL && *env != 0)"
                print "        {"
                print "            char *end = NULL;"
                print "            long val  = strtol(env, &end, 10);"
                print ""
                print "            if (end  != NULL && *end == 0 && val >= 1 && val <= 1024)"
                print "            {"
                print "                value = (int)val;"
                print "            }"
                print "            else"
                print "            {"
                print "                hb_log(\"nvdec-extra-hw-frames: ignoring invalid NVDEC_EXTRA_HW_FRAMES value [%s] (expected 1..1024)\", env);"
                print "            }"
                print "        }"
                print "        frames = value;"
                print "    }"
                print "    return frames;"
                print "}"
                print "#endif"
                print ""
            }
            if (i == open_line) {
                print "#if HB_PROJECT_FEATURE_NVDEC"
                print "        /* " marker ": HandBrake sizes the decoder surface pool for QSV,"
                print "         * MF and AMF but not for CUDA, so FFmpeg falls back to the bare DPB"
                print "         * size from the SPS. That is too small for the libhb frame FIFO,"
                print "         * which makes the decoder run out of surfaces and drop frames while"
                print "         * still reporting success. The pool is sized for every CUDA decode,"
                print "         * not only for the zero-copy path: with hw_pix_fmt == NONE the"
                print "         * frames are downloaded to system memory, and an undersized pool"
                print "         * makes that transfer fail. */"
                print "        if (w->hw_accel && w->hw_accel->type == AV_HWDEVICE_TYPE_CUDA)"
                print "        {"
                print "            pv->context->extra_hw_frames = nvdecExtraHwFrames();"
                print "            /* " marker ": hardware decoding is not compatible with"
                print "             * frame threading. hb_avcodec_open() enables"
                print "             * FF_THREAD_FRAME|FF_THREAD_SLICE with ncpu/2+1 threads for"
                print "             * every video decoder, which makes the NVDEC decoder return"
                print "             * AVERROR_INVALIDDATA for a large part of the frames. */"
                print "            pv->threads = 1;"
                print "        }"
                print "#endif"
                print ""
            }
            print line[i]
        }
    }
' "${FILE}" > "${tmp}"; then
    rm -f "${tmp}"
    echo "ERROR: failed to patch ${FILE}" >&2
    exit 1
fi

cat "${tmp}" > "${FILE}"
rm -f "${tmp}"

# Surface the underlying AVERROR instead of a bare message.
sed -i 's/error transferring data to system memory")/error transferring data to system memory (%d)", ret)/' "${FILE}"

if ! grep -q "${MARKER}" "${FILE}"; then
    echo "ERROR: patch verification failed for ${FILE}" >&2
    exit 1
fi

echo "nvdec-extra-hw-frames: applied to ${FILE} (extra_hw_frames=${FRAMES})."

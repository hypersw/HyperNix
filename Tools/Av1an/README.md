# Av1an AV1 toolchain notes

This flake pins Av1an and its current Nixpkgs media stack for reproducible local
archival encodes.

It includes VapourSynth with the maintained BestSource plugin and supplies its
VapourSynth configuration. This is the preferred default for frame-accurate
scene extraction; it prevents FFmpeg's `hybrid` splitter from drifting from
Av1an's scene-frame map on awkward source timestamps. Confirm the startup log
says `bestsource` before a production run.

## SVT-AV1 scaling

SVT-AV1 chooses a large internal parallelism level when `--lp` is omitted.
Av1an starts one encoder per scene worker, so this multiplies both threads and
working memory.  A four-worker 4K VMAF run without a limit reached roughly
47 GB resident memory.

For future runs, set `--lp` explicitly in *both* parameter sets, and size it
together with Av1an's `--workers` for the host's CPU and RAM.  For example:

```
--workers 4 --vmaf-threads 4 \
--video-params "--preset 4 --lp 4" \
--probe-video-params "--preset 6 --lp 4"
```

The right values depend on resolution and available memory; reduce workers or
`--lp` before increasing either.  Also set `--vmaf-threads`: it otherwise
defaults to the host's available cores (32 on this host), and can dominate RAM
during parallel 4K target-quality probes. Keep VMAF/probing capacity in that
budget as well.

## AOM target quality

With Av1an 0.6.0 and libaom 3.15.2, include `--ivf` in the final AOM
parameters and `--end-usage=q` in custom AOM probe parameters:

```
--encoder aom --passes 2 \
--video-params "--cpu-used=6 --threads=4 --ivf" \
--probe-video-params "--cpu-used=8 --threads=4 --ivf --end-usage=q"
```

Without `--ivf`, the first pass aborted when writing to `/dev/null` with the
pinned Nix build. Custom probe parameters replace Av1an's default probe
parameters, so they need to specify quality mode explicitly. Test metric
alignment and color range when validating a completed encode.

# OverlookCodeVAD Provenance

- **Upstream repository:** https://github.com/cnbeining/code-vad
- **Pinned commit:** `d7c6467`
- **Vendored files:** `include/code_vad.h`, `src/l0`..`src/l6` (18 C99 source files and 18 internal headers), and `LICENSE`.
- **Code license:** MIT (see `LICENSE`).
- **Model table provenance note:** Per `arXiv:2612.49265 §7`, the shipped fitted tables in `src/l0/model.c` carry an open provenance note regarding upstream corpora licensed under `CC BY-NC` (`EARS`) and `CC BY-NC-SA` (`GTSinger`). This target is kept strictly isolated and gated behind experimental feature flags (`codeVADActivityMonitor` and `codeVADSilenceGate`, both defaulting to `false`) while table provenance remains open.

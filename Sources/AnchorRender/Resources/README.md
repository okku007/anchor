# Bundled HRIR table

`sadie-D1-44100.hrir` is the head-related impulse response table this renderer
convolves system audio against. One binary file, 12 787 328 bytes, committed to the
repository.

## What is in it

| | |
|---|---|
| Subject | SADIE II **D1** — Neumann KU100 dummy head |
| Grid | 2° azimuth × 5° elevation, full sphere — 180 × 37 = 6660 directions |
| Taps | 240 per ear |
| Sample rate | 44 100 Hz |
| Format | Float32, little-endian, 128-byte header — see `../HRIRTableFormat.swift` |
| Layout | elevation-major, azimuth inner, left ear then right |
| Payload hash | `0x65d24aac83c7cdc1` (FNV-1a 64, verified at load) |

## Why it is committed rather than generated

Generating it needs a 145 MB SOFA download, Python, numpy, scipy and h5py. Requiring
all of that to build an audio application would be a poor trade for 12.8 MB in git.
The file is also *derived* data with a deterministic recipe — identical input yields
byte-identical output — so the committed blob is auditable rather than mysterious:

1. `tools/hrir-convert.py` is tracked and performs the whole conversion.
2. `tools/requirements.txt` pins the Python versions it was run with.
3. The converter's header records the source filename, its URL, and its SHA-256, and
   verifies that digest before reading anything.
4. The payload hash above is checked on every load.

## Regenerating it

```bash
python3 -m venv tools/.venv
tools/.venv/bin/pip install -r tools/requirements.txt
tools/.venv/bin/python tools/hrir-convert.py \
    --input <the SADIE II D1 48 kHz SOFA file> \
    --sha256 9af7cb19531e52fb7ae8ec92621e6ab62b1d5fe584b3742be36699a0ddb0ccd4 \
    --subject SADIE-II-D1 \
    --output Sources/AnchorRender/Resources/sadie-D1-44100.hrir
```

The source `.sofa` is **not** in this repository. It belongs to the SADIE II project
at the University of York and is downloaded from them directly; the converter refuses
to run on a file whose digest does not match.

Swapping subjects is a converter re-run plus a file replacement — `hrirResourceURL()`
discovers whatever `.hrir` file is here rather than hardcoding a name.

## Licensing

The source measurements are Apache-2.0. Attribution, the verbatim licence
declaration, and a statement of the modifications applied are in
`THIRD-PARTY-NOTICES.md` at the repository root.

## Why the file lives inside the target

SwiftPM rejects resource paths outside their own target's directory, so a 12.8 MB
data file ends up under `Sources/`. It is data, not code.

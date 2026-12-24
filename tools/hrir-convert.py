#!/usr/bin/env python3
"""Convert a SADIE II SOFA file into the flat .hrir table AnchorRender loads.

Dev-time only. Never ships, never runs at runtime. Everything expensive or
fiddly happens here so the audio thread does integer indexing, four scaled
vector adds and eight dot products.

Source data:
    file:    D1_48K_24bit_256tap_FIR_SOFA.sofa
    subject: SADIE II D1 — Neumann KU100 dummy head, 8802 measured directions
    url:     https://www.york.ac.uk/sadie-project/database.html
             (subject D1 -> "HRIR (SOFA)", 48 kHz / 24 bit / 256 tap variant)
    sha256:  9af7cb19531e52fb7ae8ec92621e6ab62b1d5fe584b3742be36699a0ddb0ccd4
    paper:   https://doi.org/10.3390/app8112029

The file's own metadata states SOFAConventions=SimpleFreeFieldHRIR,
RoomType=free field, Data.SamplingRate=48000, Data.IR=(8802, 2, 256), and
Data.Delay identically zero — so the interaural delay is carried inside the
impulse responses themselves, which is what `peak_delays` below relies on.

Licensing is recorded in THIRD-PARTY-NOTICES.md at the repository root: the
SOFA file declares Apache License 2.0, not the Creative Commons licence the
design spec assumed.

Usage:
    tools/.venv/bin/python tools/hrir-convert.py \
        --input ~/Downloads/D1_HRIR_SOFA/D1_48K_24bit_256tap_FIR_SOFA.sofa \
        --sha256 9af7cb19531e52fb7ae8ec92621e6ab62b1d5fe584b3742be36699a0ddb0ccd4 \
        --subject SADIE-II-D1 \
        --output Sources/AnchorRender/Resources/sadie-D1-44100.hrir
"""

import argparse
import hashlib
import struct
import sys

import h5py
import numpy as np
from scipy.signal import butter, resample_poly, sosfiltfilt
from scipy.spatial import cKDTree

MAGIC = b"XM5HRIR\0"
HEADER_BYTES = 128
VERSION = 1

TARGET_RATE = 44100
SOURCE_RATE = 48000
TAPS = 240
AZ_STEP = 2.0
EL_STEP = 5.0
EL_START = -90.0
AZ_COUNT = 180
EL_COUNT = 37

NEIGHBOURS = 3
MAX_NEIGHBOUR_GAP_DEG = 15.0
ITD_RANGE_S = (0.0004, 0.0009)
ITD_LOWPASS_HZ = 1500.0
PEAK_RANGE = (0.01, 4.0)


def fnv1a64(data: bytes) -> int:
    h = 0xCBF29CE484222325
    for byte in data:
        h ^= byte
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)


def verify_digest(path: str, expected: str) -> None:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    actual = digest.hexdigest()
    if actual != expected.lower():
        fail(f"input sha256 is {actual}, expected {expected.lower()}")
    print(f"input digest verified: {actual}")


def load_sofa(path: str):
    with h5py.File(path, "r") as sofa:
        irs = np.array(sofa["Data.IR"], dtype=np.float64)          # (M, 2, N)
        rate = float(np.array(sofa["Data.SamplingRate"]).ravel()[0])
        positions = np.array(sofa["SourcePosition"], dtype=np.float64)  # (M, 3)
    if irs.ndim != 3 or irs.shape[1] != 2:
        fail(f"expected (M, 2, N) receiver-pair IRs, got {irs.shape}")
    if abs(rate - SOURCE_RATE) > 1e-6:
        fail(f"input sample rate is {rate}, expected {SOURCE_RATE}")
    return irs, positions


def unit_vectors(positions: np.ndarray) -> np.ndarray:
    """SOFA spherical (azimuth, elevation, radius) in degrees to x-forward,
    y-left, z-up unit vectors. SOFA azimuth is counter-clockwise from front,
    which is the same convention AnchorRender uses, so no sign flip belongs here.
    A flipped convention would still produce a loadable table, so it is caught
    by BundledTableTests instead: at azimuth 90 the LEFT ear must be louder."""
    az = np.radians(positions[:, 0])
    el = np.radians(positions[:, 1])
    horizontal = np.cos(el)
    return np.stack([horizontal * np.cos(az), horizontal * np.sin(az), np.sin(el)], axis=1)


def peak_delays(irs: np.ndarray) -> np.ndarray:
    """Fractional peak position per (direction, ear), in samples.

    The peak of |h| is the direct sound. Parabolic refinement around it gives
    sub-sample resolution, which matters because the whole point of aligning
    before interpolating is to avoid summing impulses that sit a fraction of a
    sample apart."""
    magnitude = np.abs(irs)
    peaks = np.argmax(magnitude, axis=-1)
    delays = peaks.astype(np.float64)
    for m in range(irs.shape[0]):
        for r in range(irs.shape[1]):
            k = peaks[m, r]
            if 0 < k < irs.shape[-1] - 1:
                a, b, c = magnitude[m, r, k - 1: k + 2]
                denominator = a - 2 * b + c
                if abs(denominator) > 1e-20:
                    delays[m, r] = k + 0.5 * (a - c) / denominator
    return delays


def interaural_delays(irs: np.ndarray) -> np.ndarray:
    """Interaural time difference per direction, in samples, right minus left.

    Measured by cross-correlating the two ears after a low-pass, NOT by
    differencing the two `peak_delays`. Those two disagree, and the difference
    is not academic — measured on SADIE II D1 the peak method reports a maximum
    |ITD| of 1042 us where this reports 792 us.

    The peak method fails at fully lateral directions, and only there. With the
    source at azimuth ~90 degrees the far ear is head-shadowed: its high
    frequencies are gone, its remaining energy is smeared, and the peak of |h|
    lands roughly 40 samples after the wavefront actually arrives. At azimuth 98
    the far ear's peak sits at sample 140 while its onset is sample 63 — earlier
    than the near ear's 65, because low frequencies diffract around the head. The
    peak method therefore measures shadow smear, not arrival time, and inflates
    |ITD| by ~250 us at the 16 directions where the shadow is deepest.

    ITD is a low-frequency cue, so low-passing first removes exactly the
    shadowed high-frequency content that misleads the peak. The result is
    symmetric to the sample (-792 to +792 us), which a head-shaped object should
    be and the peak method's -875 to +1042 was not.

    `peak_delays` remains correct for what `regrid` uses it for: aligning each
    IR against itself before interpolation. Measured across the native grid, a
    direction's peak delay differs from its three nearest neighbours' median by
    a maximum of 13 samples and a median of 0, so neighbours align against the
    same feature and the blend does not comb-filter.
    """
    sos = butter(4, ITD_LOWPASS_HZ / (SOURCE_RATE / 2), btype="low", output="sos")
    length = irs.shape[-1]
    out = np.zeros(irs.shape[0])
    for m in range(irs.shape[0]):
        left = sosfiltfilt(sos, irs[m, 0])
        right = sosfiltfilt(sos, irs[m, 1])
        correlation = np.correlate(right, left, mode="full")
        out[m] = np.argmax(np.abs(correlation)) - (length - 1)
    return out


def fractional_shift(signal: np.ndarray, shift: float) -> np.ndarray:
    """Shift by a fractional number of samples via an FFT phase ramp.

    Zero-padded to twice the length first: without the pad the shift is
    circular, and energy wrapping from the tail to the head of an HRIR is
    exactly the artefact this whole alignment step exists to avoid."""
    n = signal.shape[-1]
    padded = np.zeros(2 * n)
    padded[:n] = signal
    spectrum = np.fft.rfft(padded)
    freqs = np.fft.rfftfreq(2 * n, d=1.0)
    spectrum *= np.exp(-2j * np.pi * freqs * shift)
    return np.fft.irfft(spectrum, n=2 * n)[:n]


def regrid(irs: np.ndarray, vectors: np.ndarray, delays: np.ndarray):
    """ITD-aligned interpolation onto the uniform output grid.

    For each target direction: take the nearest native measurements, shift each
    ear's IR to zero delay, average the aligned IRs and the delays separately,
    then re-apply the averaged delay. Averaging unaligned IRs would sum impulses
    at different offsets and comb-filter the result."""
    tree = cKDTree(vectors)
    length = irs.shape[-1]
    out = np.zeros((EL_COUNT, AZ_COUNT, 2, length))
    worst_gap = 0.0

    for j in range(EL_COUNT):
        el = EL_START + j * EL_STEP
        for i in range(AZ_COUNT):
            az = i * AZ_STEP
            target = np.array([
                np.cos(np.radians(el)) * np.cos(np.radians(az)),
                np.cos(np.radians(el)) * np.sin(np.radians(az)),
                np.sin(np.radians(el)),
            ])
            distances, indices = tree.query(target, k=NEIGHBOURS)
            distances = np.atleast_1d(distances)
            indices = np.atleast_1d(indices)

            # Chord distance to angular degrees, for the gap check.
            gap = np.degrees(2 * np.arcsin(np.clip(distances[0] / 2, 0, 1)))
            worst_gap = max(worst_gap, gap)

            weights = 1.0 / np.maximum(distances, 1e-9)
            weights /= weights.sum()

            for r in range(2):
                aligned = np.zeros(length)
                for weight, index in zip(weights, indices):
                    aligned += weight * fractional_shift(irs[index, r], -delays[index, r])
                mean_delay = float(np.dot(weights, delays[indices, r]))
                out[j, i, r] = fractional_shift(aligned, mean_delay)

    return out, worst_gap


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", required=True)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--subject", required=True)
    parser.add_argument("--output", required=True)
    args = parser.parse_args()

    verify_digest(args.input, args.sha256)
    irs, positions = load_sofa(args.input)
    vectors = unit_vectors(positions)

    # Reported because these numbers are the evidence for the 2 degree grid
    # choice and belong in the commit message.
    tree = cKDTree(vectors)
    spacings, _ = tree.query(vectors, k=2)
    print(f"native grid: {irs.shape[0]} directions, {irs.shape[-1]} taps at {SOURCE_RATE} Hz")
    print(f"native nearest-neighbour spacing: median "
          f"{np.degrees(2 * np.arcsin(np.clip(np.median(spacings[:, 1]) / 2, 0, 1))):.2f} deg")

    peaks = np.max(np.abs(irs), axis=-1)
    if np.any(peaks < PEAK_RANGE[0]) or np.any(peaks > PEAK_RANGE[1]):
        fail(f"HRIR peak magnitudes span {peaks.min():.4f}..{peaks.max():.4f}, "
             f"outside the plausible {PEAK_RANGE} range")
    if np.any(np.all(irs == 0, axis=-1)):
        fail("at least one HRIR is entirely zero")

    delays = peak_delays(irs)
    itd = interaural_delays(irs) / SOURCE_RATE
    max_itd = float(np.max(np.abs(itd)))
    print(f"ITD range: {np.min(itd) * 1e6:+.1f} to {np.max(itd) * 1e6:+.1f} us "
          f"(low-passed cross-correlation, see interaural_delays)")
    # An ITD near zero means the delay extraction is broken, which would
    # silently destroy the cue the 2 degree grid exists to protect while still
    # producing a table that loads and plays.
    if not (ITD_RANGE_S[0] <= max_itd <= ITD_RANGE_S[1]):
        fail(f"maximum |ITD| is {max_itd * 1e6:.1f} us, outside the plausible "
             f"{ITD_RANGE_S[0] * 1e6:.0f}..{ITD_RANGE_S[1] * 1e6:.0f} us range for a human-scale head")

    gridded, worst_gap = regrid(irs, vectors, delays)
    print(f"worst interpolation gap: {worst_gap:.2f} deg")
    if worst_gap > MAX_NEIGHBOUR_GAP_DEG:
        fail(f"native grid leaves a {worst_gap:.2f} deg gap, wider than the "
             f"{MAX_NEIGHBOUR_GAP_DEG} deg limit; this subject is too sparsely measured")

    # 44100 / 48000 = 147 / 160 exactly, so this is a rational resample with no
    # arbitrary-ratio interpolation error.
    resampled = resample_poly(gridded, 147, 160, axis=-1)
    if resampled.shape[-1] >= TAPS:
        trimmed = resampled[..., :TAPS]
    else:
        pad = TAPS - resampled.shape[-1]
        trimmed = np.pad(resampled, [(0, 0)] * 3 + [(0, pad)])

    payload = trimmed.astype(np.float32).reshape(-1)
    expected = EL_COUNT * AZ_COUNT * 2 * TAPS
    if payload.size != expected:
        fail(f"payload has {payload.size} floats, expected {expected}")

    payload_bytes = payload.tobytes()
    payload_hash = fnv1a64(payload_bytes)

    subject = args.subject.encode("utf-8")[:36]
    subject += b"\0" * (36 - len(subject))
    header = (
        MAGIC
        + struct.pack("<I", VERSION)
        + struct.pack("<I", TAPS)
        + struct.pack("<d", float(TARGET_RATE))
        + struct.pack("<I", AZ_COUNT)
        + struct.pack("<f", AZ_STEP)
        + struct.pack("<I", EL_COUNT)
        + struct.pack("<f", EL_STEP)
        + struct.pack("<f", EL_START)
        + subject
        + struct.pack("<Q", len(payload_bytes))
        + struct.pack("<Q", payload_hash)
        + b"\0" * 32
    )
    assert len(header) == HEADER_BYTES, len(header)

    with open(args.output, "wb") as handle:
        handle.write(header)
        handle.write(payload_bytes)

    print(f"wrote {args.output}")
    print(f"  {EL_COUNT} elevations x {AZ_COUNT} azimuths x 2 ears x {TAPS} taps")
    print(f"  {HEADER_BYTES + len(payload_bytes)} bytes total")
    print(f"  payloadHash 0x{payload_hash:016x}")


if __name__ == "__main__":
    main()

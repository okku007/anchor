# Third-party notices

## SADIE II Database

`Sources/AnchorRender/Resources/sadie-D1-44100.hrir` is derived from the SADIE II
binaural measurement database (Spatial Audio for Domestic Interactive
Entertainment), AudioLab, Department of Electronic Engineering, University of
York, United Kingdom.

### Source

| | |
|---|---|
| File | `D1_48K_24bit_256tap_FIR_SOFA.sofa` |
| Subject | D1 — Neumann KU100 dummy head, 8802 measured directions |
| SHA-256 | `9af7cb19531e52fb7ae8ec92621e6ab62b1d5fe584b3742be36699a0ddb0ccd4` |
| Database | https://www.york.ac.uk/sadie-project/database.html |
| Reference | https://doi.org/10.3390/app8112029 (recorded in the file's own `References` attribute) |

### Licence

The SOFA file declares its own licence in its `License` attribute. Transcribed
verbatim:

> Copyright 2018, University of York, Licensed under the Apache License, Version
> 2.0 (the "License"); you may not use this file except in compliance with the
> License. You may obtain a copy of the License at
> http://www.apache.org/licenses/LICENSE-2.0 Unless required by applicable law or
> agreed to in writing, software distributed under the License is distributed on
> an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express
> or implied. See the License for the specific language governing permissions and
> limitations under the License.

### Statement of modifications

The shipped `.hrir` file is a modified derivative, not the original data.
`tools/hrir-convert.py` performs the conversion and records the source file and
its digest. The changes are:

1. Interpolated from the native 8802-direction measurement grid onto a uniform
   2° azimuth × 5° elevation grid (180 × 37 = 6660 directions), using the three
   nearest measured neighbours with inter-aural time difference alignment.
2. Resampled from 48 000 Hz to 44 100 Hz by the exact rational ratio 147/160.
3. Truncated to 240 taps per ear.
4. Converted to 32-bit float and flattened into the repository's own `.hrir`
   container, described in `Sources/AnchorRender/HRIRTableFormat.swift`.

No claim is made that the converted table preserves the measurement accuracy of
the original database.

## JetBrains Mono

`Sources/AnchorApp/Resources/Fonts/JetBrainsMono-{Regular,Medium,SemiBold,Bold}.ttf` are
JetBrains Mono, used for the app's numeric readouts and panel labels.

| | |
|---|---|
| Upstream | https://github.com/JetBrains/JetBrainsMono |
| Licence | SIL Open Font License 1.1 |
| Licence text | `Sources/AnchorApp/Resources/Fonts/OFL.txt`, shipped inside the app bundle |

Four faces of the family are bundled rather than all 32; the rest are not used.

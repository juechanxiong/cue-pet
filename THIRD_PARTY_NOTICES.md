# Third-Party Notices & Asset Provenance（第三方开源声明与素材溯源）

CuePet strictly separates **source code licensing** from **third-party vendor software and non-commercial media assets** (modeled after community provenance conventions in [`MeteorNOX/DeepSeek-Balance-Whale-Widget`](https://github.com/MeteorNOX/DeepSeek-Balance-Whale-Widget) and [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet)):

| Path / Scope | License / Usage Scope | Summary |
|---|---|---|
| `src/**`, `hooks/**`, `tools/**`, `assets/logo.png`, `assets/AppIcon.icns`, `build.sh`, `README.md`, `.github/**` | **[MIT License](LICENSE)** | Original CuePet application code, original pastel anime mascot app logo & macOS `.icns` icon bundle, build/cutout scripts, hooks, and documentation. |
| `assets/vendor/fzstd.umd.js` | **MIT License** | Pure-JS Zstandard decompression fallback library ([`101arrowz/fzstd`](https://github.com/101arrowz/fzstd) by Arjun Barrett). |
| `assets/sprites/dsh.png` | **[`CC BY-NC-SA 4.0`](https://creativecommons.org/licenses/by-nc-sa/4.0/)** (Excluded from MIT · Strictly Non-Commercial, Attribution & ShareAlike) | Pastel-calibrated derivative of `characters/deepseek/forgiven.webp` from [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet) (ecosystem ref [`PC2005-cloud/dsh-pet`](https://github.com/PC2005-cloud/dsh-pet); character prototype by [`@上善无形`](https://space.bilibili.com/4456176), outfit design by [`@ZipZipPipe`](https://space.bilibili.com/4168597)). |
| `assets/sprites/glm.png` | **[`CC BY-NC-SA 4.0`](https://creativecommons.org/licenses/by-nc-sa/4.0/)** (Excluded from MIT · Strictly Non-Commercial, Attribution & ShareAlike) | Pastel-calibrated derivative of [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet) (`characters/glm/`) & [`hunmer/aboutme-pets`](https://github.com/hunmer/aboutme-pets) (`pets/glm/avatar.webp`); character concept by [`@ZipZipPipe`](https://space.bilibili.com/4168597). |
| `assets/sprites/antigravity.png`, `assets/sprites/gpt.png`, `assets/sprites/claude.png` | **Excluded from MIT · Non-Commercial `As-Is` Demo Bundle** (Copyright Retained by Creator; No Commercial / Sublicensing Grant) | Pastel chibi artwork by Bilibili creator [`@黑糖小小姐`](https://space.bilibili.com/392781262) ([opus](https://www.bilibili.com/opus/1277816722664980481) · [`BV1wWkhzjENt`](https://www.bilibili.com/video/BV1wWkhzjENt/)), design lineage [`@ZipZipPipe`](https://space.bilibili.com/4168597) & [`@丩卩夂忄`](https://space.bilibili.com/4494421); bundled `as-is` solely for local non-commercial personal tool display. |
| `assets/sounds/task_done.wav`, `assets/sounds/ask_input.wav`, `assets/sounds/approve_wait.wav`, `assets/sounds/error_alert.wav` | **[MIT License](LICENSE)** (100% Original Synthesized Audio) | Original pure-mathematical additive/FM synthesized stereo PCM notification chimes (`48 kHz` / 16-bit, zero external samples), created specifically for CuePet and licensed under this repository's MIT License. |

---

## 1. Bundled Open-Source Software (`assets/vendor/`)

### `fzstd` (`assets/vendor/fzstd.umd.js`)

- **Project**: `fzstd` (`v0.1.1`) — High performance Zstandard decompression in pure JavaScript (used by `src/ZstdDecoder.swift` via `JavaScriptCore` when native `libzstd.dylib` is not installed on the system).
- **Repository**: <https://github.com/101arrowz/fzstd>
- **Author**: Arjun Barrett (`101arrowz`)
- **License**: MIT License

```text
MIT License

Copyright (c) 2020 Arjun Barrett

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 2. Creators & Character Sprite Provenance (`assets/sprites/`)

All character sprites under `assets/sprites/` are **explicitly excluded from this repository's MIT License** and **strictly prohibited from any commercial use（严禁用于任何商业用途）**.

### Highlighted Creators & Upstream Credits

- **`@黑糖小小姐`**：[Bilibili Space (`392781262`)](https://space.bilibili.com/392781262) · [Character Creation Post (`opus/1277816722664980481`)](https://www.bilibili.com/opus/1277816722664980481) · [Original Video (`BV1wWkhzjENt`)](https://www.bilibili.com/video/BV1wWkhzjENt/) — Illustrator of the pastel chibi artwork for `antigravity.png`, `gpt.png`, and `claude.png`.
- **`@ZipZipPipe`**：[Bilibili Space (`4168597`)](https://space.bilibili.com/4168597) · [Original AI Persona Design Post (`opus/1233069202138464289`)](https://www.bilibili.com/opus/1233069202138464289) — Original creator of the community AI-persona character outfits and design concepts.
- **`@上善无形`**：[Bilibili Space (`4456176`)](https://space.bilibili.com/4456176) · [Prototype & Non-Commercial Declaration (`opus/1247156596114456581`)](https://www.bilibili.com/opus/1247156596114456581) — Original creator of the DeepSeek character prototype design.
- **`@丩卩夂忄`**：[Bilibili Space (`4494421`)](https://space.bilibili.com/4494421) · [AI Persona Design Compilation (`opus/1273519324419588136`)](https://www.bilibili.com/opus/1273519324419588136) — Community AI-persona design specification compilation and chibi proportion reference.
- **Open-Source Desktop Pet Projects**：
  - [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet) — Upstream `CC BY-NC-SA 4.0` chibi character sprites (`forgiven.webp` / `characters/glm/`) and cross-platform AI desktop pet pioneer.
  - [`hunmer/aboutme-pets`](https://github.com/hunmer/aboutme-pets) — `glm.png` (`pets/glm/avatar.webp`) chibi asset curation and multi-character pet reference.
  - [`PC2005-cloud/dsh-pet`](https://github.com/PC2005-cloud/dsh-pet) — DeepSeek task-notification desktop pet inspiration and ecosystem reference.
  - [`MeteorNOX/DeepSeek-Balance-Whale-Widget`](https://github.com/MeteorNOX/DeepSeek-Balance-Whale-Widget) — Compact floating desktop widget interaction inspiration and asset provenance structure reference.

### Per-File Provenance & Terms

1. **`assets/sprites/dsh.png` (DeepSeek Harness)**
   - **Provenance**: Derived (upscaled, refined, and pastel-color-balanced) from `characters/deepseek/forgiven.webp` in [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet), with ecosystem reference to [`PC2005-cloud/dsh-pet`](https://github.com/PC2005-cloud/dsh-pet); original DeepSeek character prototype by [`@上善无形`](https://space.bilibili.com/4456176) ([`opus/1247156596114456581`](https://www.bilibili.com/opus/1247156596114456581)) and outfit secondary design by [`@ZipZipPipe`](https://space.bilibili.com/4168597) ([`opus/1233069202138464289`](https://www.bilibili.com/opus/1233069202138464289)).
   - **License Terms**: Governed by **[Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International (`CC BY-NC-SA 4.0`)](https://creativecommons.org/licenses/by-nc-sa/4.0/)** per `lokicorvus/crosspet` (`LICENSE` & `characters/LICENSE.md`). Strictly **Non-Commercial (`NC`)**; full attribution to `@上善无形`, `@ZipZipPipe`, `lokicorvus/crosspet`, and `PC2005-cloud/dsh-pet` must be preserved, and any visual adaptations must be shared under **`CC BY-NC-SA 4.0` (`SA`)**.

2. **`assets/sprites/glm.png` (ZCode / GLM)**
   - **Provenance**: Extracted and pastel-color-calibrated from [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet) (`characters/glm/`) and [`hunmer/aboutme-pets`](https://github.com/hunmer/aboutme-pets) (`pets/glm/avatar.webp`); original character concept by [`@ZipZipPipe`](https://space.bilibili.com/4168597) ([`opus/1233069202138464289`](https://www.bilibili.com/opus/1233069202138464289)), with community design reference by [`@丩卩夂忄`](https://space.bilibili.com/4494421) ([`opus/1273519324419588136`](https://www.bilibili.com/opus/1273519324419588136)).
   - **License Terms**: Governed by **[`CC BY-NC-SA 4.0`](https://creativecommons.org/licenses/by-nc-sa/4.0/)**. Strictly **Non-Commercial (`NC`)**; full attribution to `@ZipZipPipe`, `lokicorvus/crosspet`, and `hunmer/aboutme-pets` must be retained, and any visual adaptations must be distributed under **`CC BY-NC-SA 4.0` (`SA`)**.

3. **`assets/sprites/antigravity.png`, `assets/sprites/gpt.png`, `assets/sprites/claude.png` (Antigravity/Gemini, GPT/Codex, Claude)**
   - **Provenance**: Cropped, matted, and upscaled from the pastel chibi artwork by Bilibili creator **[`@黑糖小小姐`](https://space.bilibili.com/392781262)** ([creation post `opus/1277816722664980481`](https://www.bilibili.com/opus/1277816722664980481) · [video `BV1wWkhzjENt`](https://www.bilibili.com/video/BV1wWkhzjENt/)), with community AI-persona design lineage by [`@ZipZipPipe`](https://space.bilibili.com/4168597) ([`opus/1233069202138464289`](https://www.bilibili.com/opus/1233069202138464289)) and [`@丩卩夂忄`](https://space.bilibili.com/4494421) ([`opus/1273519324419588136`](https://www.bilibili.com/opus/1273519324419588136)).
   - **Usage Scope**: All copyright in these 3 chibi illustrations belongs to `@黑糖小小姐` (and respective character concept creators). They are **not covered by the MIT License**, grant **no commercial rights and no sublicensing rights**, and are bundled **`as-is` solely as local default demonstration assets** for this free, non-commercial, unofficial personal productivity tool. Users can hot-swap them at any time via `~/.harness-pet/sprites/`, and we honor unconditional immediate updates or takedown upon any request from the creator (see Section 5).

---

## 3. Original Synthesized Sound Effect Assets (`assets/sounds/`)

- **Files**:
  - `assets/sounds/task_done.wav` — Cute water-droplet bubble pop into a pastel music-box `Gmaj9` arpeggio & fairy-starlight twinkle (`580→1240 Hz` pop + `G5 → B5 → D6 → A6` + `D7 → F#7 → A7`, completion chime)
  - `assets/sounds/ask_input.wav` — Bouncy pudding-kalimba tap & rising question-inflection bubble glide (`A5` bounce + `B5 → E6` glide, `"Poko-pyon?"` input prompt)
  - `assets/sounds/approve_wait.wav` — Twin miniature ribbon/collar-bell celesta tinkles with warm bubble undertones (`E6+B6 / E5` → `A6+E7 / A5`, `"Chirin-chirin~"` permission prompt)
  - `assets/sounds/error_alert.wav` — Soft ocarina/pudding chibi pouty pitch droop with gentle vibrato (`E5 → D5`, `C5 → G4`, `"Puu~un…"` non-jarring error cue)
- **Provenance & License**: All 4 `.wav` files in `assets/sounds/` are **100% original mathematically synthesized audio** generated from pure additive/FM waveform equations (`48 kHz`, 16-bit signed stereo PCM, smooth raised-cosine envelopes, zero external samples or third-party recordings) and are licensed under this repository's **[MIT License](LICENSE)**.
- **Native Fallback & Hot-Swap Support**: CuePet (`HarnessPet.app`) does not depend on bundled `.wav` files to build or run — if absent, `SoundAndNotify.swift` automatically falls back to built-in macOS system alert sounds (`NSSound`), and users can replace all cues at any time via `~/.harness-pet/sounds/`.

---

## 4. Trademark & Non-Affiliation Disclaimer（商标与非官方声明）

`Antigravity`, `Gemini`, `DeepSeek`, `ZCode`, `GLM`, `ChatGPT`, `Codex`, `Claude`, and related product names are trademarks or registered trademarks of their respective companies. **CuePet** is an independent, non-commercial, unofficial personal open-source utility and is not affiliated with, endorsed by, or sponsored by any of the aforementioned companies.

---

## 5. Zero-Rebuild Local Replacement & Unconditional Takedown Policy（本地热替换与权利人无条件即时下架承诺）

### Replacing Sprites & Sounds Locally (Zero Rebuild)

Users can customize or replace every sprite and sound cue without editing repository files or recompiling:

- **Custom Sprites (`~/.harness-pet/sprites/`)**:
  Right-click the desktop pet (or status bar icon) → **`打开自定义皮肤目录…`**, and place transparent PNGs named `antigravity.png`, `dsh.png`, `glm.png`, `gpt.png`, and `claude.png` into `~/.harness-pet/sprites/` (hot-reloaded automatically within 10 seconds).
- **Custom Sounds (`~/.harness-pet/sounds/`)**:
  Right-click the desktop pet → **`自定义提示音…`** to import any `.wav`, `.mp3`, `.m4a`, `.aac`, `.caf`, `.aiff`, or `.flac` audio per status or per harness, or place files directly into `~/.harness-pet/sounds/`.

### Unconditional Rights-Holder Priority & Takedown Policy（权利人联系与即时下架承诺）

衷心感谢所有画师、设定原作者与开源项目作者为社区带来的优秀作品！若任何原作者或权利人对署名方式或 `assets/` 下的随附素材有任何异议，请随时在本仓库提交 GitHub Issue 说明文件路径与诉求；我们将在核实后**无条件第一时间更新署名、替换或移除对应素材**，不附加任何前提条件。

We deeply appreciate every illustrator, character designer, audio author, and open-source contributor credited above. If you are a creator or copyright holder of any material bundled or referenced under `assets/` and have any concern regarding attribution or inclusion, please open a GitHub Issue in this repository. Upon verification, we will **unconditionally update attribution, replace, or remove the corresponding asset immediately**.

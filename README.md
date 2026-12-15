<p align="center">
  <img src="icon.png" width="128" height="128" alt="threemf icon">
</p>

<h1 align="center">threemf</h1>

<p align="center">
  <a href="https://github.com/guanchzhou/threemf/releases/latest"><img src="https://img.shields.io/github/v/release/guanchzhou/threemf?style=flat-square&color=blue" alt="Release"></a>
  <a href="https://github.com/guanchzhou/threemf/actions/workflows/test.yml"><img src="https://img.shields.io/github/actions/workflow/status/guanchzhou/threemf/test.yml?style=flat-square&label=tests" alt="Tests"></a>
  <a href="https://github.com/guanchzhou/threemf/actions/workflows/codeql.yml"><img src="https://img.shields.io/github/actions/workflow/status/guanchzhou/threemf/codeql.yml?style=flat-square&label=CodeQL" alt="CodeQL"></a>
  <a href="https://github.com/guanchzhou/threemf/blob/main/LICENSE"><img src="https://img.shields.io/github/license/guanchzhou/threemf?style=flat-square" alt="License"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2014+-black?style=flat-square&logo=apple" alt="Platform">
  <img src="https://img.shields.io/badge/arch-universal-black?style=flat-square&logo=apple" alt="Universal">
  <a href="https://github.com/guanchzhou/threemf/releases/latest"><img src="https://img.shields.io/github/downloads/guanchzhou/threemf/total?style=flat-square&color=green" alt="Downloads"></a>
  <img src="https://img.shields.io/badge/SLSA-Level%202-brightgreen?style=flat-square" alt="SLSA L2">
</p>

<p align="center">Quick Look plugin for previewing <code>.3mf</code>, <code>.stl</code>, and <code>.gcode</code> 3D printing files on macOS.<br>Press Space in Finder to see interactive 3D previews — no need to open a slicer.</p>

## Features

- **Instant preview** — shows the embedded thumbnail immediately for `.3mf` files, with a "Show 3D" button to load the full interactive view on demand
- **G-code toolpath preview** for standalone files and sliced Bambu/Orca plates, with a layer scrubber, playback and six color modes (layer, travel vs extrusion, feedrate, uniform, feature, filament). Use the arrow keys to switch plates and `C` to change colors.
- Interactive 3D preview with mouse rotation, pan, and zoom
- Progress bar while loading large models (2M+ triangles)
- Supports `.3mf` (Bambu Lab, PrusaSlicer, etc.), `.stl` (binary and ASCII), and `.gcode`
- Fast byte-level 3MF parser — 5–10x faster than XML-based parsing for large files
- Signed and notarized for easy distribution

<p align="center">
  <img src="images/demo-orbit.gif" width="300" alt="Orbit">
  <img src="images/demo-pan.gif" width="300" alt="Pan & Zoom">
</p>

## Install

### Homebrew

```
brew install --cask guanchzhou/tap/threemf
```

### Manual

1. Download `threemf.zip` from [Releases](https://github.com/guanchzhou/threemf/releases)
2. Unzip and move `threemf.app` to `/Applications/`
3. Open the app once to register the Quick Look extensions

## CLI

threemf ships an optional headless CLI for thumbnail generation and file inspection — useful for CI pipelines, automation, or print-farm dashboards.

### Build from source

```
xcodegen generate
xcodebuild -scheme threemf-cli -configuration Release build
```

### SwiftPM

```
swift build -c release
.build/release/threemf-cli info path/to/file.3mf
```

### Usage

```
threemf-cli info <file>                                                # prints JSON: format, counts, bounding box, materials
threemf-cli info --bambu [--plate N] <file.3mf>                         # optional sidecar JSON, defaults to plate 1
threemf-cli thumbnail <file.gcode.3mf> <out.png> --plate 7              # sliced plate ID, not position in the archive
threemf-cli validate <file>                                            # parses file and prints PASS/FAIL
threemf-cli thumbnail <input> <output.png> [--size N] [--plate N] [--cache] # renders 3D/toolpath thumbnail (default 512×512)
threemf-cli batch info <files...>                                      # parallel JSONL info across files
threemf-cli batch validate <files...>                                  # parallel PASS/FAIL validation across files
threemf-cli --version                                                  # prints version
```

## Requirements

macOS 14 (Sonoma) or later. Apple Silicon by default; release builds ship a universal binary (arm64 + x86_64).

## Build from source

Requires [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```
brew install xcodegen
xcodegen generate
xcodebuild -scheme ThreeMFQuickLook -configuration Release build
```

To build a universal (arm64 + x86_64) binary locally:

```
xcodebuild -scheme ThreeMFQuickLook -configuration Release \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build
```

## License

MIT

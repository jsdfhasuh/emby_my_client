---
name: Obsidian Cinema
colors:
  surface: '#111416'
  surface-dim: '#111416'
  surface-bright: '#37393c'
  surface-container-lowest: '#0c0f11'
  surface-container-low: '#191c1e'
  surface-container: '#1d2022'
  surface-container-high: '#272a2c'
  surface-container-highest: '#323537'
  on-surface: '#e1e2e5'
  on-surface-variant: '#becab7'
  inverse-surface: '#e1e2e5'
  inverse-on-surface: '#2e3133'
  outline: '#899482'
  outline-variant: '#3f4a3b'
  surface-tint: '#78dd67'
  primary: '#78dd67'
  on-primary: '#003a01'
  primary-container: '#55b948'
  on-primary-container: '#004502'
  inverse-primary: '#006e06'
  secondary: '#89d4cd'
  on-secondary: '#003734'
  secondary-container: '#01625d'
  on-secondary-container: '#8fdbd4'
  tertiary: '#ffb954'
  on-tertiary: '#452b00'
  tertiary-container: '#da972f'
  on-tertiary-container: '#533400'
  error: '#ffb4ab'
  on-error: '#690005'
  error-container: '#93000a'
  on-error-container: '#ffdad6'
  primary-fixed: '#93fa80'
  primary-fixed-dim: '#78dd67'
  on-primary-fixed: '#002201'
  on-primary-fixed-variant: '#005303'
  secondary-fixed: '#a4f0e9'
  secondary-fixed-dim: '#89d4cd'
  on-secondary-fixed: '#00201e'
  on-secondary-fixed-variant: '#00504b'
  tertiary-fixed: '#ffddb4'
  tertiary-fixed-dim: '#ffb954'
  on-tertiary-fixed: '#291800'
  on-tertiary-fixed-variant: '#633f00'
  background: '#111416'
  on-background: '#e1e2e5'
  surface-variant: '#323537'
typography:
  headline-lg:
    fontFamily: Inter
    fontSize: 32px
    fontWeight: '600'
    lineHeight: 40px
  headline-lg-mobile:
    fontFamily: Inter
    fontSize: 24px
    fontWeight: '600'
    lineHeight: 32px
  headline-md:
    fontFamily: Inter
    fontSize: 22px
    fontWeight: '500'
    lineHeight: 28px
  title-lg:
    fontFamily: Inter
    fontSize: 18px
    fontWeight: '600'
    lineHeight: 24px
  title-md:
    fontFamily: Inter
    fontSize: 15px
    fontWeight: '500'
    lineHeight: 20px
  body-lg:
    fontFamily: Inter
    fontSize: 15px
    fontWeight: '400'
    lineHeight: 22px
  body-md:
    fontFamily: Inter
    fontSize: 13px
    fontWeight: '400'
    lineHeight: 18px
  label-mono-lg:
    fontFamily: JetBrains Mono
    fontSize: 14px
    fontWeight: '500'
    lineHeight: 18px
  label-mono-md:
    fontFamily: JetBrains Mono
    fontSize: 12px
    fontWeight: '400'
    lineHeight: 16px
  label-mono-sm:
    fontFamily: JetBrains Mono
    fontSize: 10px
    fontWeight: '400'
    lineHeight: 14px
rounded:
  sm: 0.25rem
  DEFAULT: 0.5rem
  md: 0.75rem
  lg: 1rem
  xl: 1.5rem
  full: 9999px
spacing:
  gutter: 1rem
  gutter-mobile: 0.75rem
  margin: 2.5rem
  margin-mobile: 1.25rem
  space-xs: 0.25rem
  space-sm: 0.5rem
  space-md: 1rem
  space-lg: 1.5rem
  space-xl: 2.25rem
---

## Brand & Style

This design system delivers an ultra-immersive 16:9 cinema experience for high-end landscape playback across Android and iPadOS tablets. The aesthetic merges cinematic minimalism with dark glassmorphism and technical precision. The visual interface steps back into the shadows during playback, prioritizing content fidelity while providing tactile, high-density telemetry when summoned.

Targeted at cinephiles, media collectors, and home theater enthusiasts, the interface invokes calm authority, theater-like focus, and uncompromised clarity. Glass surfaces subtly diffuse active media frames without muddying deep blacks, anchoring controls into the physical chassis of the tablet.

## Colors

The color palette is built for zero light-leak and total dynamic range preservation in dark viewing rooms:
- **Obsidian Dark (`#0D1012`)**: Serves as the deep bedrock canvas, absorbing peripheral glare.
- **Glass Slate Surface (`#171B1D` at 85% opacity with subtle borders of `#30373A`)**: Distinguishes hovering control surfaces, playback drawers, and telemetry HUDs.
- **Emby Signature Green (`#55B948`)**: Drives active progress states, scrub head positions, and primary operational confirmations.
- **Soft Teal (`#80CBC4`)**: Distinguishes audio format chips, stream containers, HDR tags, and active subtitle tracks.
- **Warm Amber (`#FFB74D`)**: Accents transcode buffer states, dynamic network degradation alerts, and disk caching limits.
- **Crisp Optical White (`#F2F4F2`)**: High-contrast, glare-free primary text rendering across all layers.

## Typography

Typography balances clean editorial hierarchy with analytical telemetry:
- **Inter** provides pristine neutral readability for media titles, season/episode hierarchies, audio/subtitle selectors, and general metadata.
- **JetBrains Mono** is enforced across all timecodes, playback speeds, bitrate calculations, audio channels (e.g., `7.1.4`, `48kHz`), buffer graphs, and container designations. Its tabular alignment eliminates jitter during active scrubber tracking or real-time playback.

## Layout & Spacing

The layout is optimized for 16:9 fixed-canvas viewports operating strictly in landscape mode on high-resolution touch displays.
- **Layout Grid**: Uses an asymmetric fluid 12-column overlay system layered atop the master video canvas. Interactive panels dock to peripheral edges, keeping the center 60% of the display completely unobstructed.
- **Safe Margins**: Desktop/iPad landscape modes reserve a `2.5rem` (`margin`) envelope to maintain breathing room around hardware bezels and home indicators. Compact tablet and foldable landscape viewports collapse to `1.25rem` (`margin-mobile`).
- **Touch Targets**: All touch interaction points strictly honor an absolute minimum size of 44x44 points, surrounded by at least `0.5rem` (`space-sm`) of visual separation.

## Elevation & Depth

Visual hierarchy is constructed through structural dark glass tiers and precise hairline borders:
- **Layer 0 (Canvas)**: Native raw 16:9 frame render.
- **Layer 1 (Overlays & Vignettes)**: Linear alpha gradient ramps (`#0D1012` at 92% to 0%) anchored to top and bottom horizons, guaranteeing legibility of overlaid metadata and progress timelines.
- **Layer 2 (HUD Panels & Flyout Drawers)**: Frosted glass panels formed by `#171B1D` tinted at 85% opacity, paired with a `24px` backdrop blur and a crisp `1px` outer hairline border of `#30373A`.
- **Layer 3 (Modals, Popovers & Scrub Thumbnails)**: Solid `#171B1D` backed by deep, diffuse obsidian drop shadows (`0 12px 32px rgba(0, 0, 0, 0.75)`), finished with `#55B948` or `#30373A` perimeter highlights.

## Shapes

The interface embraces balanced corner curvature (`roundedness: 2` / base `8px` / `0.5rem`), providing a refined, modern hardware feel without sliding into childish circular bubbles.
- Standard buttons, telemetry badges, and input dropdowns utilize `0.5rem` radius.
- Large flyout panels, chapter selection cards, and thumbnail scrubber popups scale to `1rem` (`rounded-lg`).
- Continuous pill shapes are reserved exclusively for contextual status pills (e.g., `4K HDR`, `DIRECT PLAY`) and the timeline scrubber thumb.

## Components

### Video Scrubber Timeline
- **Rail**: A 4px high base track in `#30373A` spanning the width of the lower overlay.
- **Buffer Track**: An overlaid bar in `#FFB74D` (at 45% alpha) displaying current hardware transcode or disk cache fill.
- **Playhead Progress**: Vibrant `#55B948` solid line with a high-contrast pill thumb (`12px` x `20px`) that smoothly expands to a circular focus disc during active touch manipulation.
- **Timecode Cluster**: JetBrains Mono tabular numerals positioned left (elapsed) and right (remaining) with sub-second accuracy on drag.

### Player Control Action Buttons
- **Transport Group**: Large, circular frosted glass triggers (`48px` to `64px`) centered or grouped bottom-left. Play/Pause features high-contrast `#F2F4F2` vector icons with a subtle glow on active states.
- **Secondary Actions**: Icon-only frosted glass buttons (`40px`) with a `1px` `#30373A` rim for Subtitles, Audio Tracks, Playback Speed, and Aspect Ratio Fit/Fill. Hover/press turns border to `#55B948`.

### Badges & Technical Indicators
- **Format Indicators**: Compact inline tags composed of `#80CBC4` text on a low-opacity `#80CBC415` tint (e.g., `HEVC`, `TRUEHD`, `DOLBY VISION`).
- **Telemetry Pills**: Mono-spaced network metrics and buffer warnings rendered in warm amber `#FFB74D` with matching `1px` translucent strokes.

### Quick Settings & Stream Selection Drawer
- Glassmorphic side-sheet sliding from the right bezel with a `1px` `#30373A` dividing border.
- Segmented radio buttons using filled `#55B948` chips for active audio channels and subtitle track selection.
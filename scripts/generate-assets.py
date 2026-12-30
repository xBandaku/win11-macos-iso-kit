#!/usr/bin/env python3
"""Reproducible generator for original, royalty-free Win11 macOS-Edition assets.

Generates:
  - assets/wallpapers/macos-wave-light.png (3840x2160 4K PNG)
  - assets/wallpapers/macos-wave-dark.png  (3840x2160 4K PNG)
  - assets/sounds/chime.wav, alert.wav, trash-empty.wav, shutter.wav (16-bit 44.1kHz PCM)
  - assets/icons/{folder,folder-open,desktop,documents,downloads,music,pictures,videos,terminal}.ico
    (multi-size RGBA ICO: 16, 32, 48, 64, 128, 256)

All artwork and audio are procedurally synthesized from scratch (zero copyrighted material).
"""

from __future__ import annotations

import argparse
import math
import random
import struct
import wave
from pathlib import Path
from typing import Callable, Iterable, Sequence

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

REPO_ROOT = Path(__file__).resolve().parent.parent
ASSETS_DIR = REPO_ROOT / "assets"
WALLPAPERS_DIR = ASSETS_DIR / "wallpapers"
SOUNDS_DIR = ASSETS_DIR / "sounds"
ICONS_DIR = ASSETS_DIR / "icons"

SAMPLE_RATE = 44100
ICO_SIZES = [(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)]


# ---------------------------------------------------------------------------
# 1. 4K Layered Gradient Wave Wallpapers
# ---------------------------------------------------------------------------

def _hex_to_rgb01(hex_color: str) -> np.ndarray:
    hex_color = hex_color.lstrip("#")
    return np.array(
        [int(hex_color[i : i + 2], 16) / 255.0 for i in (0, 2, 4)],
        dtype=np.float32,
    )


def _smoothstep(edge0: float, edge1: float, x: np.ndarray) -> np.ndarray:
    t = np.clip((x - edge0) / (edge1 - edge0), 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def generate_wave_wallpaper(
    out_path: Path,
    *,
    width: int = 3840,
    height: int = 2160,
    mode: str = "light",
) -> None:
    """Synthesize a crisp, band-free 4K flowing layered wave wallpaper."""
    rng = np.random.default_rng(20261228 if mode == "light" else 20261229)

    xs = np.linspace(0.0, 1.0, width, dtype=np.float32)[None, :]  # (1, W)
    ys = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None]  # (H, 1)

    if mode == "light":
        bg_top = _hex_to_rgb01("#dceeff")
        bg_mid = _hex_to_rgb01("#eef4ff")
        bg_bot = _hex_to_rgb01("#e2dcf8")
        bloom_color = _hex_to_rgb01("#ffffff")
        bloom_center = (0.28, 0.20)
        bloom_strength = 0.45
        layers = [
            # (base_y, amp1, freq1, phase1, amp2, freq2, phase2, color_left, color_right, crest_color, opacity, feather)
            (0.24, 0.075, 1.05, 0.4, 0.030, 2.3, 1.1, "#9ac6ff", "#c7b8ff", "#ffffff", 0.55, 0.045),
            (0.38, 0.095, 0.90, 1.6, 0.035, 2.1, 2.4, "#6aa8ff", "#a78bfa", "#eef6ff", 0.65, 0.035),
            (0.52, 0.085, 1.15, 2.9, 0.028, 2.6, 0.6, "#3b82f6", "#818cf8", "#dbeafe", 0.72, 0.028),
            (0.65, 0.075, 1.00, 4.1, 0.024, 2.4, 3.2, "#2563eb", "#7c3aed", "#c7d2fe", 0.78, 0.022),
            (0.78, 0.065, 1.25, 5.2, 0.020, 2.9, 1.8, "#1d4ed8", "#ec4899", "#f5d0fe", 0.62, 0.020),
            (0.89, 0.045, 1.10, 0.9, 0.015, 2.5, 4.0, "#60a5fa", "#f472b6", "#ffffff", 0.48, 0.025),
        ]
    else:
        bg_top = _hex_to_rgb01("#050816")
        bg_mid = _hex_to_rgb01("#0b132b")
        bg_bot = _hex_to_rgb01("#160e2e")
        bloom_color = _hex_to_rgb01("#1e3a8a")
        bloom_center = (0.72, 0.22)
        bloom_strength = 0.42
        layers = [
            (0.24, 0.075, 1.05, 0.4, 0.030, 2.3, 1.1, "#0f2557", "#2e1065", "#38bdf8", 0.62, 0.045),
            (0.38, 0.095, 0.90, 1.6, 0.035, 2.1, 2.4, "#0c4a6e", "#4c1d95", "#22d3ee", 0.68, 0.035),
            (0.52, 0.085, 1.15, 2.9, 0.028, 2.6, 0.6, "#0369a1", "#5b21b6", "#67e8f9", 0.74, 0.026),
            (0.65, 0.075, 1.00, 4.1, 0.024, 2.4, 3.2, "#1d4ed8", "#6d28d9", "#a5b4fc", 0.78, 0.022),
            (0.78, 0.065, 1.25, 5.2, 0.020, 2.9, 1.8, "#0f766e", "#9d174d", "#f0abfc", 0.65, 0.020),
            (0.89, 0.045, 1.10, 0.9, 0.015, 2.5, 4.0, "#082f49", "#3b0764", "#38bdf8", 0.72, 0.024),
        ]

    # Diagonal-vertical ambient background gradient
    t_bg = np.clip(0.78 * ys + 0.22 * xs, 0.0, 1.0)
    upper = _smoothstep(0.0, 0.55, t_bg)
    lower = _smoothstep(0.45, 1.0, t_bg)

    canvas = np.empty((height, width, 3), dtype=np.float32)
    for c in range(3):
        base = bg_top[c] * (1.0 - upper) + bg_mid[c] * upper
        canvas[:, :, c] = base * (1.0 - lower) + bg_bot[c] * lower

    # Soft radial light bloom
    bx, by = bloom_center
    dist2 = ((xs - bx) * 1.15) ** 2 + ((ys - by) * 1.45) ** 2
    bloom = np.exp(-dist2 * 5.2) * bloom_strength
    for c in range(3):
        canvas[:, :, c] = canvas[:, :, c] * (1.0 - bloom) + bloom_color[c] * bloom

    # Flowing layered waves with luminous crest highlight
    two_pi = np.float32(2.0 * math.pi)
    for (
        base_y,
        amp1,
        freq1,
        phase1,
        amp2,
        freq2,
        phase2,
        c_left_hex,
        c_right_hex,
        c_crest_hex,
        opacity,
        feather,
    ) in layers:
        curve = (
            base_y
            + amp1 * np.sin(two_pi * freq1 * xs + phase1)
            + amp2 * np.cos(two_pi * freq2 * xs + phase2)
            + 0.012 * np.sin(two_pi * 3.7 * xs + phase1 * 1.7)
        )  # (1, W)
        delta = ys - curve  # positive below curve

        # Soft translucent fill below the wave curve
        mask = _smoothstep(-feather, feather, delta)
        # Subtle vertical depth shading inside each ribbon
        depth = np.exp(-np.maximum(delta, 0.0) * 3.4)
        alpha = mask * (opacity * (0.55 + 0.45 * depth))

        # Luminous rim along the wave crest
        crest = np.exp(-((delta / (feather * 0.72)) ** 2)) * (0.34 if mode == "light" else 0.28)

        c_left = _hex_to_rgb01(c_left_hex)
        c_right = _hex_to_rgb01(c_right_hex)
        c_crest = _hex_to_rgb01(c_crest_hex)

        horiz_t = np.clip(xs * 0.92 + 0.04, 0.0, 1.0)
        for c in range(3):
            ribbon_col = c_left[c] * (1.0 - horiz_t) + c_right[c] * horiz_t
            canvas[:, :, c] = canvas[:, :, c] * (1.0 - alpha) + ribbon_col * alpha
            canvas[:, :, c] = canvas[:, :, c] * (1.0 - crest) + c_crest[c] * crest

    # Subtle triangular dithering in [-0.5/255, +0.5/255] to eliminate 8-bit banding
    dither = (
        rng.random((height, width, 1), dtype=np.float32)
        - rng.random((height, width, 1), dtype=np.float32)
    ) / 255.0
    rgb_u8 = np.clip((canvas + dither) * 255.0 + 0.5, 0.0, 255.0).astype(np.uint8)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(rgb_u8, mode="RGB").save(out_path, format="PNG", compress_level=6)


# ---------------------------------------------------------------------------
# 2. Synthesized Original WAV System Sounds (16-bit 44.1 kHz PCM)
# ---------------------------------------------------------------------------

def _write_wav(out_path: Path, samples: Sequence[float], sample_rate: int = SAMPLE_RATE) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    peak = max((abs(s) for s in samples), default=1.0)
    scale = (0.82 / peak) if peak > 0.82 else 1.0
    pcm = bytearray()
    for s in samples:
        clamped = max(-1.0, min(1.0, s * scale))
        pcm.extend(struct.pack("<h", int(round(clamped * 32767.0))))
    with wave.open(str(out_path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(bytes(pcm))


def _exp_envelope(t: float, attack: float, decay: float) -> float:
    if t < 0.0:
        return 0.0
    if t < attack:
        # Cosine-eased attack prevents clicks
        return 0.5 * (1.0 - math.cos(math.pi * t / max(attack, 1e-6)))
    return math.exp(-(t - attack) / max(decay, 1e-6))


def _fade_edges(samples: list[float], fade_ms: float = 8.0) -> list[float]:
    n = min(len(samples) // 2, int(SAMPLE_RATE * fade_ms / 1000.0))
    for i in range(n):
        w = 0.5 * (1.0 - math.cos(math.pi * i / max(n, 1)))
        samples[i] *= w
        samples[-1 - i] *= w
    return samples


def generate_sounds(sounds_dir: Path) -> None:
    sounds_dir.mkdir(parents=True, exist_ok=True)

    # chime.wav — warm glassy two-note ascending major-9th chime (0.58s)
    dur = 0.58
    n = int(SAMPLE_RATE * dur)
    chime: list[float] = []
    for i in range(n):
        t = i / SAMPLE_RATE
        # Note 1: F5 (698.46 Hz) + gentle 2nd/3rd harmonics
        e1 = _exp_envelope(t, 0.008, 0.16)
        s1 = (
            math.sin(2.0 * math.pi * 698.46 * t)
            + 0.28 * math.sin(2.0 * math.pi * 1396.91 * t)
            + 0.09 * math.sin(2.0 * math.pi * 2095.37 * t)
        ) * e1 * 0.45
        # Note 2: C6 (1046.50 Hz) + G6 shimmer starting at 0.11s
        t2 = t - 0.11
        e2 = _exp_envelope(t2, 0.008, 0.20)
        s2 = (
            math.sin(2.0 * math.pi * 1046.50 * t2)
            + 0.25 * math.sin(2.0 * math.pi * 1567.98 * t2)
            + 0.08 * math.sin(2.0 * math.pi * 2093.00 * t2)
        ) * e2 * 0.50 if t2 >= 0.0 else 0.0
        chime.append(s1 + s2)
    _write_wav(sounds_dir / "chime.wav", _fade_edges(chime))

    # alert.wav — subtle, crisp glassy double-pulse alert (0.42s)
    dur = 0.42
    n = int(SAMPLE_RATE * dur)
    alert: list[float] = []
    for i in range(n):
        t = i / SAMPLE_RATE
        e1 = _exp_envelope(t, 0.005, 0.075)
        p1 = (
            math.sin(2.0 * math.pi * 587.33 * t)
            + 0.30 * math.sin(2.0 * math.pi * 880.00 * t)
        ) * e1 * 0.55
        t2 = t - 0.14
        e2 = _exp_envelope(t2, 0.005, 0.105)
        p2 = (
            math.sin(2.0 * math.pi * 523.25 * t2)
            + 0.25 * math.sin(2.0 * math.pi * 783.99 * t2)
        ) * e2 * 0.50 if t2 >= 0.0 else 0.0
        alert.append(p1 + p2)
    _write_wav(sounds_dir / "alert.wav", _fade_edges(alert))

    # trash-empty.wav — tactile organic paper-crinkle/rustle burst (0.46s)
    dur = 0.46
    n = int(SAMPLE_RATE * dur)
    prng = random.Random(20261228)
    raw = [prng.uniform(-1.0, 1.0) for _ in range(n)]
    # Band-pass via simple one-pole high-pass + low-pass cascade for crisp paper texture
    hp_prev_x = 0.0
    hp_prev_y = 0.0
    lp_prev_y = 0.0
    trash: list[float] = []
    for i in range(n):
        t = i / SAMPLE_RATE
        x = raw[i]
        # High-pass (~900 Hz)
        hp = 0.88 * (hp_prev_y + x - hp_prev_x)
        hp_prev_x, hp_prev_y = x, hp
        # Low-pass (~5200 Hz)
        lp = lp_prev_y + 0.45 * (hp - lp_prev_y)
        lp_prev_y = lp
        # Three overlapping organic crinkle bursts
        env = (
            0.70 * _exp_envelope(t, 0.012, 0.085)
            + 0.85 * _exp_envelope(t - 0.085, 0.010, 0.095)
            + 0.55 * _exp_envelope(t - 0.190, 0.012, 0.110)
        )
        # Subtle flutter modulation
        flutter = 0.72 + 0.28 * math.sin(2.0 * math.pi * 34.0 * t)
        trash.append(lp * env * flutter * 0.85)
    _write_wav(sounds_dir / "trash-empty.wav", _fade_edges(trash))

    # shutter.wav — crisp mechanical two-stage camera shutter click (0.18s)
    dur = 0.18
    n = int(SAMPLE_RATE * dur)
    prng2 = random.Random(9001)
    shutter: list[float] = []
    prev_x = 0.0
    prev_y = 0.0
    for i in range(n):
        t = i / SAMPLE_RATE
        noise = prng2.uniform(-1.0, 1.0)
        hp = 0.82 * (prev_y + noise - prev_x)
        prev_x, prev_y = noise, hp
        # Stage 1: blade open (0.000s), Stage 2: blade close (0.052s)
        c1 = _exp_envelope(t, 0.0015, 0.012) * (
            0.65 * hp + 0.35 * math.sin(2.0 * math.pi * 2400.0 * t)
        )
        t2 = t - 0.052
        c2 = (
            _exp_envelope(t2, 0.0015, 0.018)
            * (0.72 * hp + 0.28 * math.sin(2.0 * math.pi * 1850.0 * t2))
            if t2 >= 0.0
            else 0.0
        )
        shutter.append((c1 + 0.85 * c2) * 0.90)
    _write_wav(sounds_dir / "shutter.wav", _fade_edges(shutter, fade_ms=3.0))


# ---------------------------------------------------------------------------
# 3. Original macOS-Inspired Multi-Size RGBA .ico Shell Icons
# ---------------------------------------------------------------------------

def _vertical_gradient(
    size: int, top_rgba: tuple[int, int, int, int], bot_rgba: tuple[int, int, int, int]
) -> Image.Image:
    ys = np.linspace(0.0, 1.0, size, dtype=np.float32)[:, None, None]
    top = np.array(top_rgba, dtype=np.float32)[None, None, :]
    bot = np.array(bot_rgba, dtype=np.float32)[None, None, :]
    arr = np.clip(top * (1.0 - ys) + bot * ys + 0.5, 0, 255).astype(np.uint8)
    arr = np.broadcast_to(arr, (size, size, 4)).copy()
    return Image.fromarray(arr, mode="RGBA")


def _draw_base_folder(size: int = 512, *, open_style: bool = False) -> Image.Image:
    """Draw a glossy, rounded translucent blue macOS-inspired folder at 512x512."""
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))

    # Soft drop shadow
    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    sd = ImageDraw.Draw(shadow)
    sd.rounded_rectangle([42, 130, 470, 444], radius=40, fill=(10, 28, 62, 72))
    shadow = shadow.filter(ImageFilter.GaussianBlur(radius=14))
    img.alpha_composite(shadow)

    # Back folder plate + top-left tab
    back_mask = Image.new("L", (size, size), 0)
    bd = ImageDraw.Draw(back_mask)
    bd.rounded_rectangle([42, 82, 224, 178], radius=28, fill=255)
    bd.rounded_rectangle([42, 118, 470, 424], radius=38, fill=255)
    back_grad = _vertical_gradient(size, (76, 162, 248, 255), (42, 118, 214, 255))
    back_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    back_layer.paste(back_grad, (0, 0), back_mask)
    img.alpha_composite(back_layer)

    # If open folder, draw a crisp peeking document sheet between back & front
    if open_style:
        sheet = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        shd = ImageDraw.Draw(sheet)
        shd.rounded_rectangle([84, 140, 428, 260], radius=16, fill=(248, 251, 255, 242))
        shd.line([118, 176, 360, 176], fill=(195, 212, 235, 220), width=8)
        shd.line([118, 204, 310, 204], fill=(195, 212, 235, 190), width=8)
        img.alpha_composite(sheet)

    # Front translucent glossy folder body
    front_top_y = 196 if open_style else 156
    front_mask = Image.new("L", (size, size), 0)
    fd = ImageDraw.Draw(front_mask)
    fd.rounded_rectangle([38, front_top_y, 474, 434], radius=40, fill=255)
    front_grad = _vertical_gradient(size, (124, 204, 255, 248), (58, 148, 242, 252))
    front_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    front_layer.paste(front_grad, (0, 0), front_mask)
    img.alpha_composite(front_layer)

    # Crisp top specular rim & subtle inner border
    rim = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    rd = ImageDraw.Draw(rim)
    rd.rounded_rectangle(
        [42, front_top_y + 3, 470, 430],
        radius=38,
        outline=(255, 255, 255, 110),
        width=4,
    )
    # Soft top highlight bar
    rd.rounded_rectangle(
        [68, front_top_y + 12, 444, front_top_y + 24],
        radius=6,
        fill=(255, 255, 255, 70),
    )
    img.alpha_composite(rim)
    return img


def _emboss_glyph(base: Image.Image, draw_fn: Callable[[ImageDraw.ImageDraw, tuple[int, int, int, int]], None]) -> Image.Image:
    """Draw a subtle macOS-style embossed glyph centered on the folder front."""
    size = base.size[0]
    highlight = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw_fn(ImageDraw.Draw(highlight), (230, 246, 255, 115))
    draw_fn(ImageDraw.Draw(shadow), (20, 74, 152, 165))
    # Slight vertical offset for embossed feel
    out = base.copy()
    out.alpha_composite(highlight, (0, 3))
    out.alpha_composite(shadow, (0, 0))
    return out


def _glyph_desktop(d: ImageDraw.ImageDraw, col: tuple[int, int, int, int]) -> None:
    d.rounded_rectangle([168, 224, 344, 344], radius=16, outline=col, width=14)
    d.rectangle([238, 344, 274, 372], fill=col)
    d.rounded_rectangle([206, 368, 306, 384], radius=8, fill=col)


def _glyph_documents(d: ImageDraw.ImageDraw, col: tuple[int, int, int, int]) -> None:
    d.rounded_rectangle([188, 214, 324, 382], radius=16, outline=col, width=14)
    for y, x2 in [(258, 296), (294, 296), (330, 270)]:
        d.rounded_rectangle([216, y, x2, y + 12], radius=6, fill=col)


def _glyph_downloads(d: ImageDraw.ImageDraw, col: tuple[int, int, int, int]) -> None:
    d.ellipse([176, 218, 336, 378], outline=col, width=14)
    d.rounded_rectangle([248, 248, 264, 326], radius=7, fill=col)
    d.polygon([(216, 302), (256, 346), (296, 302)], fill=col)


def _glyph_music(d: ImageDraw.ImageDraw, col: tuple[int, int, int, int]) -> None:
    d.rounded_rectangle([214, 228, 320, 250], radius=8, fill=col)
    d.rectangle([214, 236, 230, 344], fill=col)
    d.rectangle([304, 236, 320, 332], fill=col)
    d.ellipse([184, 326, 232, 368], fill=col)
    d.ellipse([274, 314, 322, 356], fill=col)


def _glyph_pictures(d: ImageDraw.ImageDraw, col: tuple[int, int, int, int]) -> None:
    d.rounded_rectangle([168, 224, 344, 366], radius=16, outline=col, width=14)
    d.ellipse([200, 250, 230, 280], fill=col)
    d.polygon([(186, 348), (242, 282), (282, 324), (304, 300), (328, 348)], fill=col)


def _glyph_videos(d: ImageDraw.ImageDraw, col: tuple[int, int, int, int]) -> None:
    d.rounded_rectangle([168, 224, 344, 366], radius=18, outline=col, width=14)
    d.polygon([(234, 260), (234, 330), (296, 295)], fill=col)


def _draw_terminal_icon(size: int = 512) -> Image.Image:
    """Draw a sleek macOS-style dark-glass Terminal icon at 512x512."""
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))

    # Drop shadow
    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle([48, 56, 464, 468], radius=96, fill=(0, 0, 0, 100))
    shadow = shadow.filter(ImageFilter.GaussianBlur(radius=14))
    img.alpha_composite(shadow)

    # Outer metallic silver-slate frame
    outer_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(outer_mask).rounded_rectangle([44, 44, 468, 468], radius=96, fill=255)
    outer_grad = _vertical_gradient(size, (226, 232, 240, 255), (148, 163, 184, 255))
    outer_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    outer_layer.paste(outer_grad, (0, 0), outer_mask)
    img.alpha_composite(outer_layer)

    # Inner dark obsidian glass screen
    inner_mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(inner_mask).rounded_rectangle([66, 66, 446, 446], radius=78, fill=255)
    inner_grad = _vertical_gradient(size, (30, 34, 46, 255), (15, 18, 26, 255))
    inner_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    inner_layer.paste(inner_grad, (0, 0), inner_mask)
    img.alpha_composite(inner_layer)

    d = ImageDraw.Draw(img)
    # Subtle macOS traffic-light dots
    for cx, color in [(116, (255, 95, 86, 240)), (150, (255, 189, 46, 240)), (184, (39, 201, 63, 240))]:
        d.ellipse([cx - 10, 100 - 10, cx + 10, 100 + 10], fill=color)

    # Crisp ">_" prompt glyph
    d.line([(128, 212), (206, 268), (128, 324)], fill=(241, 245, 249, 255), width=26, joint="curve")
    d.rounded_rectangle([232, 306, 348, 332], radius=12, fill=(56, 189, 248, 255))
    return img


def generate_icons(icons_dir: Path) -> None:
    icons_dir.mkdir(parents=True, exist_ok=True)
    icon_builders: dict[str, Callable[[], Image.Image]] = {
        "folder.ico": lambda: _draw_base_folder(512, open_style=False),
        "folder-open.ico": lambda: _draw_base_folder(512, open_style=True),
        "desktop.ico": lambda: _emboss_glyph(_draw_base_folder(512), _glyph_desktop),
        "documents.ico": lambda: _emboss_glyph(_draw_base_folder(512), _glyph_documents),
        "downloads.ico": lambda: _emboss_glyph(_draw_base_folder(512), _glyph_downloads),
        "music.ico": lambda: _emboss_glyph(_draw_base_folder(512), _glyph_music),
        "pictures.ico": lambda: _emboss_glyph(_draw_base_folder(512), _glyph_pictures),
        "videos.ico": lambda: _emboss_glyph(_draw_base_folder(512), _glyph_videos),
        "terminal.ico": lambda: _draw_terminal_icon(512),
    }
    for filename, builder in icon_builders.items():
        img = builder()
        img.save(icons_dir / filename, format="ICO", sizes=ICO_SIZES)


# ---------------------------------------------------------------------------
# CLI entrypoint
# ---------------------------------------------------------------------------

def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Generate original Win11 macOS-Edition assets.")
    parser.add_argument("--skip-wallpapers", action="store_true", help="Skip 4K wallpaper generation")
    parser.add_argument("--skip-sounds", action="store_true", help="Skip WAV sound generation")
    parser.add_argument("--skip-icons", action="store_true", help="Skip ICO icon generation")
    args = parser.parse_args(list(argv) if argv is not None else None)

    if not args.skip_wallpapers:
        print("Generating 4K wallpapers...")
        generate_wave_wallpaper(WALLPAPERS_DIR / "macos-wave-light.png", mode="light")
        generate_wave_wallpaper(WALLPAPERS_DIR / "macos-wave-dark.png", mode="dark")

    if not args.skip_sounds:
        print("Generating WAV system sounds...")
        generate_sounds(SOUNDS_DIR)

    if not args.skip_icons:
        print("Generating multi-size RGBA .ico icons...")
        generate_icons(ICONS_DIR)

    print("All assets generated successfully.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TerminalPalette {
    pub bg: u32,
    pub fg: u32,
    pub cursor: u32,
    pub selection_bg: u32,
    pub search_match_bg: u32,
    pub search_active_bg: u32,
    pub ansi: [u32; 16],
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TerminalAppearance {
    pub palette: TerminalPalette,
    pub minimum_contrast: f32,
}

impl TerminalAppearance {
    pub fn from_theme(theme_id: &str) -> Self {
        Self { palette: palette_for_theme(theme_id), minimum_contrast: 4.5 }
    }
}

pub fn palette_for_theme(theme_id: &str) -> TerminalPalette {
    match theme_id {
        "obsidian-gold" => TerminalPalette {
            bg: 0xFF080B0A,
            fg: 0xFFEFE9DA,
            cursor: 0xFFD4AF63,
            selection_bg: 0xFF3E3522,
            search_match_bg: 0xFF4D3F1A,
            search_active_bg: 0xFF184C61,
            ansi: [
                0xFF1B201E, 0xFFE06A64, 0xFF5EC4A6, 0xFFD4AF63,
                0xFF67A8E5, 0xFFB88AE0, 0xFF5BDCF4, 0xFFEFE9DA,
                0xFF555E58, 0xFFF28B84, 0xFF81DFC4, 0xFFE5C683,
                0xFF8FC4F5, 0xFFD0AEF0, 0xFF8CE7F8, 0xFFFBF7ED,
            ],
        },
        "jade-ink" => TerminalPalette {
            bg: 0xFF091112,
            fg: 0xFFE2F1EE,
            cursor: 0xFF5EC4A6,
            selection_bg: 0xFF1C3B36,
            search_match_bg: 0xFF4D3F1A,
            search_active_bg: 0xFF184C61,
            ansi: [
                0xFF142122, 0xFFE57373, 0xFF5EC4A6, 0xFFE0B866,
                0xFF62B5E5, 0xFFBA8DE6, 0xFF56D8D8, 0xFFDDECE9,
                0xFF4B6263, 0xFFF29696, 0xFF84E0C6, 0xFFF0CF88,
                0xFF8CCDF2, 0xFFD2B0F2, 0xFF87E8E8, 0xFFF5FCFA,
            ],
        },
        "nord-slate" => TerminalPalette {
            bg: 0xFF141920,
            fg: 0xFFE5E9F0,
            cursor: 0xFF88C0D0,
            selection_bg: 0xFF2E3A4A,
            search_match_bg: 0xFF4D3F1A,
            search_active_bg: 0xFF22506A,
            ansi: [
                0xFF2E3440, 0xFFBF616A, 0xFFA3BE8C, 0xFFEBCB8B,
                0xFF81A1C1, 0xFFB48EAD, 0xFF88C0D0, 0xFFE5E9F0,
                0xFF4C566A, 0xFFD0757E, 0xFFB9D2A4, 0xFFF5DAA0,
                0xFF9AB8D6, 0xFFC7A4C0, 0xFF9FD3E0, 0xFFECEFF4,
            ],
        },
        // Default: orbit-vivid
        _ => TerminalPalette {
            bg: 0xFF080B0A,
            fg: 0xFFEFE9DA,
            cursor: 0xFFD4AF63,
            selection_bg: 0xFF33423D,
            search_match_bg: 0xFF4D3F1A,
            search_active_bg: 0xFF184C61,
            ansi: [
                0xFF1C2321, 0xFFE66B66, 0xFF59D6A0, 0xFFF0C265,
                0xFF64B5F6, 0xFFA78BFA, 0xFF5BDCF4, 0xFFEFE9DA,
                0xFF59635E, 0xFFFF8A85, 0xFF80E8BA, 0xFFF8D88B,
                0xFF8CCAFA, 0xFFC2AEFC, 0xFF8CE7F8, 0xFFFFFFFF,
            ],
        },
    }
}

pub fn indexed_color_to_argb(index: u8, palette: &TerminalPalette) -> u32 {
    if index < 16 {
        return palette.ansi[index as usize];
    }
    if index < 232 {
        let i = index - 16;
        let r = i / 36;
        let g = (i % 36) / 6;
        let b = i % 6;
        let map = |v: u8| if v == 0 { 0u32 } else { u32::from(55 + v * 40) };
        return 0xFF00_0000 | (map(r) << 16) | (map(g) << 8) | map(b);
    }
    let gray = u32::from(8 + (index - 232) * 10);
    0xFF00_0000 | (gray << 16) | (gray << 8) | gray
}

pub fn dim_argb(argb: u32) -> u32 {
    let r = ((argb >> 16) & 0xFF) * 2 / 3;
    let g = ((argb >> 8) & 0xFF) * 2 / 3;
    let b = (argb & 0xFF) * 2 / 3;
    0xFF00_0000 | (r << 16) | (g << 8) | b
}

/// Adjacent cells commonly share either their background or both colors.
pub(crate) struct ContrastCache {
    min_ratio: f32,
    pair: Option<(u32, u32, u32)>,
    palette: [(u32, u32, u32); 32],
    background: Option<(u32, f32)>,
}

impl ContrastCache {
    pub(crate) fn new(min_ratio: f32) -> Self {
        Self { min_ratio, pair: None, palette: [(0, 0, 0); 32], background: None }
    }

    #[inline]
    pub(crate) fn adjust(&mut self, fg: u32, bg: u32, indexed: bool) -> u32 {
        if self.min_ratio <= 1.0 || fg == bg {
            return fg;
        }
        if let Some((previous_fg, previous_bg, adjusted)) = self.pair {
            if previous_fg == fg && previous_bg == bg {
                return adjusted;
            }
        }
        // Gradients rarely repeat exact color pairs. Only index palette
        // colors, retaining the previous-pair shortcut for all color modes.
        let index = ((fg ^ bg.rotate_left(11)).wrapping_mul(0x9e3779b9) >> 27) as usize;
        if indexed {
            let (old_fg, old_bg, adjusted) = self.palette[index];
            if old_fg == fg && old_bg == bg {
                self.pair = Some((fg, bg, adjusted));
                return adjusted;
            }
        }
        let bg_lum = match self.background {
            Some((previous, luminance)) if previous == bg => luminance,
            _ => {
                let luminance = relative_luminance(bg);
                self.background = Some((bg, luminance));
                luminance
            }
        };
        let adjusted = adjust_foreground(fg, bg_lum, self.min_ratio);
        if indexed { self.palette[index] = (fg, bg, adjusted); }
        self.pair = Some((fg, bg, adjusted));
        adjusted
    }
}

pub fn ensure_min_contrast(fg: u32, bg: u32, min_ratio: f32) -> u32 {
    if min_ratio <= 1.0 || fg == bg {
        return fg;
    }
    adjust_foreground(fg, relative_luminance(bg), min_ratio)
}

fn adjust_foreground(fg: u32, bg_lum: f32, min_ratio: f32) -> u32 {
    if contrast_ratio(relative_luminance(fg), bg_lum) >= min_ratio {
        return fg;
    }
    let lighten = bg_lum < 0.5;
    let (mut r, mut g, mut b) = (
        ((fg >> 16) & 0xFF) as f32,
        ((fg >> 8) & 0xFF) as f32,
        (fg & 0xFF) as f32,
    );
    for _ in 0..8 {
        if lighten {
            r += (255.0 - r) * 0.28;
            g += (255.0 - g) * 0.28;
            b += (255.0 - b) * 0.28;
        } else {
            r *= 0.72;
            g *= 0.72;
            b *= 0.72;
        }
        let candidate = 0xFF00_0000
            | ((r.round().clamp(0.0, 255.0) as u32) << 16)
            | ((g.round().clamp(0.0, 255.0) as u32) << 8)
            | (b.round().clamp(0.0, 255.0) as u32);
        if contrast_ratio(relative_luminance(candidate), bg_lum) >= min_ratio {
            return candidate;
        }
    }
    if lighten {
        0xFFF5F1E6
    } else {
        0xFF080B0A
    }
}

fn relative_luminance(argb: u32) -> f32 {
    static LINEAR: std::sync::LazyLock<[f32; 256]> = std::sync::LazyLock::new(|| {
        std::array::from_fn(|c| {
            let s = c as f32 / 255.0;
            if s <= 0.03928 { s / 12.92 } else { ((s + 0.055) / 1.055).powf(2.4) }
        })
    });
    let linear = &*LINEAR;
    0.2126 * linear[((argb >> 16) & 255) as usize]
        + 0.7152 * linear[((argb >> 8) & 255) as usize]
        + 0.0722 * linear[(argb & 255) as usize]
}

fn contrast_ratio(la: f32, lb: f32) -> f32 {
    let (hi, lo) = if la >= lb { (la, lb) } else { (lb, la) };
    (hi + 0.05) / (lo + 0.05)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lookup_and_background_cache_preserve_contrast_colors() {
        let linear = |channel: u32| {
            let s = channel as f32 / 255.0;
            if s <= 0.03928 { s / 12.92 } else { ((s + 0.055) / 1.055).powf(2.4) }
        };
        for ratio in [1.0, 4.5, 7.0, 21.0] {
            let mut cache = ContrastCache::new(ratio);
            for i in 0..=255 {
                let (r, g, b) = (i, 255 - i, (i * 13) % 256);
                let fg = 0xff000000 | r << 16 | g << 8 | b;
                assert_eq!(relative_luminance(fg), 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b));
                for bg in [0xffeeeeee, 0xffeeeeee, fg, 0xff101010] {
                    assert_eq!(cache.adjust(fg, bg, i % 2 == 0), ensure_min_contrast(fg, bg, ratio));
                }
            }
        }
    }
}

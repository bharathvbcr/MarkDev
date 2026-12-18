//! Composable bitflags for non-CommonMark Markdown syntax extensions.
//!
//! MarkDev's default dialect enables every extension (see
//! [`SyntaxExtensions::obsidian_vault`]). Embedders that render strict
//! CommonMark 0.31.2 can select [`SyntaxExtensions::commonmark`]; embedders
//! that render portable GitHub Flavored Markdown such as Git repository
//! READMEs or commit messages can select [`SyntaxExtensions::strict_gfm`] or
//! compose individual extensions with bitwise operators (e.g.
//! `SyntaxExtensions::strict_gfm() | SyntaxExtensions::HIGHLIGHTS | SyntaxExtensions::TAGS`).

use std::ops::{
    BitAnd, BitAndAssign, BitOr, BitOrAssign, BitXor, BitXorAssign, Not, Sub, SubAssign,
};

use serde::{Deserialize, Serialize};

/// Bitflags selecting which non-CommonMark Markdown syntax extensions are active.
///
/// With zero bits set ([`SyntaxExtensions::commonmark`]), MarkDev parses pure
/// CommonMark 0.31.2. Individual GFM, math, footnote, metadata, media-embed,
/// and Obsidian extensions are toggled independently via bitwise operators.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct SyntaxExtensions(u32);

impl SyntaxExtensions {
    /// `[[wikilink]]`, `[[note|alias]]`, and `![[embed]]` syntax.
    pub const WIKILINKS: Self = Self(1 << 0);
    /// Obsidian `%%comment%%` spans (hidden in the editor, stripped in HTML).
    pub const COMMENTS: Self = Self(1 << 1);
    /// Trailing `^block-id` anchors on lines and headings.
    pub const BLOCK_IDS: Self = Self(1 << 2);
    /// Inline footnotes written as `^[text]`.
    pub const INLINE_FOOTNOTES: Self = Self(1 << 3);
    /// Inline `#tag` and `#nested/tag` pills.
    pub const TAGS: Self = Self(1 << 4);
    /// Inline and cross-run `==highlight==` spans.
    pub const HIGHLIGHTS: Self = Self(1 << 5);
    /// Non-standard single-character task statuses such as `- [/]` or `- [-]`.
    pub const CUSTOM_TASKS: Self = Self(1 << 6);
    /// Obsidian image display size suffixes (`![alt|300](img.png)`, `![[img.png|300x200]]`).
    pub const IMAGE_SIZE_SYNTAX: Self = Self(1 << 7);
    /// Extended Obsidian callouts (extra types, custom titles, and `+`/`-` folding).
    pub const OBSIDIAN_CALLOUTS: Self = Self(1 << 8);
    /// GFM pipe tables.
    pub const TABLES: Self = Self(1 << 9);
    /// GFM `~strikethrough~` / `~~strikethrough~~` spans.
    pub const STRIKETHROUGH: Self = Self(1 << 10);
    /// GFM `- [ ]` / `- [x]` task list checkboxes.
    pub const TASKLISTS: Self = Self(1 << 11);
    /// Standard GitHub alerts (`> [!NOTE]`, `> [!TIP]`, `> [!IMPORTANT]`,
    /// `> [!WARNING]`, `> [!CAUTION]`).
    pub const GFM_ALERTS: Self = Self(1 << 12);
    /// `$...$` / `$$...$$`, `\(...\)` / `\[...\]`, and fenced ```` ```math ```` blocks.
    pub const MATH: Self = Self(1 << 13);
    /// Footnote references (`[^label]`) and definitions (`[^label]: ...`).
    ///
    /// [`Self::INLINE_FOOTNOTES`] turns footnote parsing on as well, since an
    /// inline footnote is exported as one.
    pub const FOOTNOTES: Self = Self(1 << 14);
    /// Pandoc/PHP Markdown Extra definition lists (`term\n: definition`).
    pub const DEFINITION_LISTS: Self = Self(1 << 15);
    /// Leading YAML (`---`) and TOML (`+++`) metadata frontmatter blocks.
    pub const FRONTMATTER: Self = Self(1 << 16);
    /// Rewriting `.mp3`/audio, `.mp4`/video, and `.pdf` image syntax into rich media embeds.
    pub const MEDIA_EMBEDS: Self = Self(1 << 17);
    /// GFM §6.9 extended autolinks for bare `www.`, `http://`, `https://`, and email addresses.
    pub const GFM_AUTOLINKS: Self = Self(1 << 18);

    const ALL_BITS: u32 = Self::WIKILINKS.0
        | Self::COMMENTS.0
        | Self::BLOCK_IDS.0
        | Self::INLINE_FOOTNOTES.0
        | Self::TAGS.0
        | Self::HIGHLIGHTS.0
        | Self::CUSTOM_TASKS.0
        | Self::IMAGE_SIZE_SYNTAX.0
        | Self::OBSIDIAN_CALLOUTS.0
        | Self::TABLES.0
        | Self::STRIKETHROUGH.0
        | Self::TASKLISTS.0
        | Self::GFM_ALERTS.0
        | Self::MATH.0
        | Self::FOOTNOTES.0
        | Self::DEFINITION_LISTS.0
        | Self::FRONTMATTER.0
        | Self::MEDIA_EMBEDS.0
        | Self::GFM_AUTOLINKS.0;

    /// Returns an empty flag set with all extensions disabled (pure CommonMark 0.31.2).
    #[inline]
    pub const fn empty() -> Self {
        Self(0)
    }

    /// Returns a flag set with every MarkDev extension enabled.
    #[inline]
    pub const fn all() -> Self {
        Self(Self::ALL_BITS)
    }

    /// Preset for pure CommonMark 0.31.2 with zero syntax extensions enabled.
    #[inline]
    pub const fn commonmark() -> Self {
        Self::empty()
    }

    /// Preset for portable GitHub Flavored Markdown: tables, strikethrough,
    /// task lists, standard GFM alerts, footnotes and YAML/TOML frontmatter,
    /// with no Obsidian, definition-list, or media-embed rewrites.
    ///
    /// Math is off: portable changelogs and shell prose are full of `$`, and
    /// a README is not where a formula is expected. Opt in with
    /// `SyntaxExtensions::strict_gfm() | SyntaxExtensions::MATH`.
    #[inline]
    pub const fn strict_gfm() -> Self {
        Self(
            Self::TABLES.0
                | Self::STRIKETHROUGH.0
                | Self::TASKLISTS.0
                | Self::GFM_ALERTS.0
                | Self::FOOTNOTES.0
                | Self::FRONTMATTER.0
                | Self::GFM_AUTOLINKS.0,
        )
    }

    /// Preset for MarkDev's full Obsidian-compatible vault dialect.
    #[inline]
    pub const fn obsidian_vault() -> Self {
        Self::all()
    }

    /// Returns the underlying bit representation.
    #[inline]
    pub const fn bits(self) -> u32 {
        self.0
    }

    /// Constructs flags from raw bits, ignoring any unknown high bits.
    #[inline]
    pub const fn from_bits_truncate(bits: u32) -> Self {
        Self(bits & Self::ALL_BITS)
    }

    /// Returns `true` if no extension flags are set.
    #[inline]
    pub const fn is_empty(self) -> bool {
        self.0 == 0
    }

    /// Returns `true` if every flag in `other` is set in `self`.
    #[inline]
    pub const fn contains(self, other: Self) -> bool {
        (self.0 & other.0) == other.0
    }

    /// Returns `true` if any flag in `other` is set in `self`.
    #[inline]
    pub const fn intersects(self, other: Self) -> bool {
        (self.0 & other.0) != 0
    }

    /// Returns the union of `self` and `other`.
    #[inline]
    pub const fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    /// Returns the intersection of `self` and `other`.
    #[inline]
    pub const fn intersection(self, other: Self) -> Self {
        Self(self.0 & other.0)
    }

    /// Returns the flags in `self` that are not in `other`.
    #[inline]
    pub const fn difference(self, other: Self) -> Self {
        Self(self.0 & !other.0)
    }

    /// Enables all flags in `other`.
    #[inline]
    pub fn insert(&mut self, other: Self) {
        self.0 |= other.0;
    }

    /// Disables all flags in `other`.
    #[inline]
    pub fn remove(&mut self, other: Self) {
        self.0 &= !other.0;
    }

    /// Sets or clears all flags in `other` according to `enabled`.
    #[inline]
    pub fn set(&mut self, other: Self, enabled: bool) {
        if enabled {
            self.insert(other);
        } else {
            self.remove(other);
        }
    }
}

impl Default for SyntaxExtensions {
    fn default() -> Self {
        Self::obsidian_vault()
    }
}

impl BitOr for SyntaxExtensions {
    type Output = Self;

    #[inline]
    fn bitor(self, rhs: Self) -> Self {
        Self(self.0 | rhs.0)
    }
}

impl BitOrAssign for SyntaxExtensions {
    #[inline]
    fn bitor_assign(&mut self, rhs: Self) {
        self.0 |= rhs.0;
    }
}

impl BitAnd for SyntaxExtensions {
    type Output = Self;

    #[inline]
    fn bitand(self, rhs: Self) -> Self {
        Self(self.0 & rhs.0)
    }
}

impl BitAndAssign for SyntaxExtensions {
    #[inline]
    fn bitand_assign(&mut self, rhs: Self) {
        self.0 &= rhs.0;
    }
}

impl BitXor for SyntaxExtensions {
    type Output = Self;

    #[inline]
    fn bitxor(self, rhs: Self) -> Self {
        Self(self.0 ^ rhs.0)
    }
}

impl BitXorAssign for SyntaxExtensions {
    #[inline]
    fn bitxor_assign(&mut self, rhs: Self) {
        self.0 ^= rhs.0;
    }
}

impl Sub for SyntaxExtensions {
    type Output = Self;

    #[inline]
    fn sub(self, rhs: Self) -> Self {
        Self(self.0 & !rhs.0)
    }
}

impl SubAssign for SyntaxExtensions {
    #[inline]
    fn sub_assign(&mut self, rhs: Self) {
        self.0 &= !rhs.0;
    }
}

impl Not for SyntaxExtensions {
    type Output = Self;

    #[inline]
    fn not(self) -> Self {
        Self(!self.0 & Self::ALL_BITS)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn presets_and_default_match_contract() {
        assert_eq!(
            SyntaxExtensions::default(),
            SyntaxExtensions::obsidian_vault()
        );
        assert!(SyntaxExtensions::commonmark().is_empty());
        assert_eq!(SyntaxExtensions::commonmark(), SyntaxExtensions::empty());
        assert_eq!(
            SyntaxExtensions::strict_gfm(),
            SyntaxExtensions::TABLES
                | SyntaxExtensions::STRIKETHROUGH
                | SyntaxExtensions::TASKLISTS
                | SyntaxExtensions::GFM_ALERTS
                | SyntaxExtensions::FOOTNOTES
                | SyntaxExtensions::FRONTMATTER
                | SyntaxExtensions::GFM_AUTOLINKS
        );
        assert!(!SyntaxExtensions::strict_gfm().intersects(
            SyntaxExtensions::MATH
                | SyntaxExtensions::DEFINITION_LISTS
                | SyntaxExtensions::MEDIA_EMBEDS
                | SyntaxExtensions::WIKILINKS
                | SyntaxExtensions::COMMENTS
                | SyntaxExtensions::BLOCK_IDS
                | SyntaxExtensions::INLINE_FOOTNOTES
                | SyntaxExtensions::TAGS
                | SyntaxExtensions::HIGHLIGHTS
                | SyntaxExtensions::CUSTOM_TASKS
                | SyntaxExtensions::IMAGE_SIZE_SYNTAX
                | SyntaxExtensions::OBSIDIAN_CALLOUTS
        ));
        assert_eq!(SyntaxExtensions::obsidian_vault(), SyntaxExtensions::all());
        assert_eq!(
            !SyntaxExtensions::commonmark(),
            SyntaxExtensions::obsidian_vault()
        );
    }

    #[test]
    fn bitwise_composition_works() {
        let mut custom =
            SyntaxExtensions::strict_gfm() | SyntaxExtensions::HIGHLIGHTS | SyntaxExtensions::TAGS;
        assert!(custom.contains(SyntaxExtensions::HIGHLIGHTS));
        assert!(custom.contains(SyntaxExtensions::TAGS));
        assert!(!custom.contains(SyntaxExtensions::COMMENTS));
        assert!(!custom.contains(SyntaxExtensions::WIKILINKS));

        custom |= SyntaxExtensions::COMMENTS;
        assert!(custom.contains(SyntaxExtensions::COMMENTS));

        custom -= SyntaxExtensions::TAGS;
        assert!(!custom.contains(SyntaxExtensions::TAGS));

        let removed = SyntaxExtensions::obsidian_vault() - SyntaxExtensions::COMMENTS;
        assert!(!removed.contains(SyntaxExtensions::COMMENTS));
        assert!(removed.contains(SyntaxExtensions::HIGHLIGHTS));
    }
}

// GENERATED FILE — DO NOT EDIT DIRECTLY.
// Source: contracts/theme/semantic_palette.json
// Generator: python3 tools/theme/generate_palette.py --generate

/// Standalone Mermaid SVG color palette generated from the shared semantic manifest.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct StandalonePalette {
    pub canvas: &'static str,
    pub node_bg: &'static str,
    pub node_stroke: &'static str,
    pub accent_stroke: &'static str,
    pub muted_stroke: &'static str,
    pub border: &'static str,
    pub subtle: &'static str,
    pub text: &'static str,
    pub muted: &'static str,
    pub edge: &'static str,
    pub edge_accent: &'static str,
    pub note_bg: &'static str,
    pub gantt_bg: &'static str,
    pub gantt_done: &'static str,
    pub gantt_active: &'static str,
    pub gantt_crit: &'static str,
}

pub(crate) const LIGHT: StandalonePalette = StandalonePalette {
    canvas: "#FAFBFC",
    node_bg: "#FFFFFF",
    node_stroke: "#0957C3",
    accent_stroke: "#0A6662",
    muted_stroke: "#57606A",
    border: "#6E7781",
    subtle: "#F3F4F6",
    text: "#1F2328",
    muted: "#525A65",
    edge: "#0957C3",
    edge_accent: "#116B30",
    note_bg: "#FFF8C5",
    gantt_bg: "#F6F8FA",
    gantt_done: "#116B30",
    gantt_active: "#0957C3",
    gantt_crit: "#B42318",
};

pub(crate) const DARK: StandalonePalette = StandalonePalette {
    canvas: "#18181B",
    node_bg: "#27272A",
    node_stroke: "#60C5FF",
    accent_stroke: "#4ADEAA",
    muted_stroke: "#A1A1AA",
    border: "#9CA3AF",
    subtle: "#202024",
    text: "#F4F4F5",
    muted: "#B8B8C2",
    edge: "#60C5FF",
    edge_accent: "#4ADEAA",
    note_bg: "#332E1C",
    gantt_bg: "#202024",
    gantt_done: "#4ADEAA",
    gantt_active: "#60C5FF",
    gantt_crit: "#FF8378",
};

pub(crate) const HIGH_CONTRAST_LIGHT: StandalonePalette = StandalonePalette {
    canvas: "#FFFFFF",
    node_bg: "#FFFFFF",
    node_stroke: "#003D99",
    accent_stroke: "#004D4A",
    muted_stroke: "#333338",
    border: "#333338",
    subtle: "#F0F2F5",
    text: "#000000",
    muted: "#2E343D",
    edge: "#003D99",
    edge_accent: "#085222",
    note_bg: "#FFF3A8",
    gantt_bg: "#F4F6F8",
    gantt_done: "#085222",
    gantt_active: "#003D99",
    gantt_crit: "#94140C",
};

pub(crate) const HIGH_CONTRAST_DARK: StandalonePalette = StandalonePalette {
    canvas: "#000000",
    node_bg: "#141418",
    node_stroke: "#8FD0FF",
    accent_stroke: "#72F0C2",
    muted_stroke: "#D4D4DC",
    border: "#D4D4DC",
    subtle: "#121216",
    text: "#FFFFFF",
    muted: "#DCDCE4",
    edge: "#8FD0FF",
    edge_accent: "#72F0C2",
    note_bg: "#2A240E",
    gantt_bg: "#121216",
    gantt_done: "#72F0C2",
    gantt_active: "#8FD0FF",
    gantt_crit: "#FFA299",
};

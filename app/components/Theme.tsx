import { Storage, signal } from "nsh";

// The app's accent themes. The violet is the built-in default (nsh.json's
// theme); the others rewrite the same hue the glass language is drawn in.
// Every surface reads `palette()` during render, so a change recolours the
// app on the next frame; the choice persists in the app's storage.

export type AccentName = "violet" | "teal" | "amber" | "rose";

export interface Palette {
  label: string;
  hex: string;
  /** Opaque fill for white text; hex remains the decorative accent. */
  solid: string;
  /** The hue as [r, g, b], for the alpha variants below. */
  rgb: [number, number, number];
  /** Light accent text, for the step badge on its soft fill. */
  badgeText: string;
  /** Light tint of the hue (the badge text's rgb), for highlights. */
  light: [number, number, number];
  /** The build progress fill's gradient ends. */
  fillFrom: string;
  fillTo: string;
}

export const PALETTES: Record<AccentName, Palette> = {
  violet: { label: "Violet", hex: "#8B5CF6", solid: "#7040DB", rgb: [139, 92, 246], badgeText: "#C4B5FD", light: [196, 181, 253], fillFrom: "#7C4DF0", fillTo: "#A78BFA" },
  teal: { label: "Teal", hex: "#14B8A6", solid: "#08776C", rgb: [20, 184, 166], badgeText: "#99F6E4", light: [153, 246, 228], fillFrom: "#0D9488", fillTo: "#2DD4BF" },
  amber: { label: "Amber", hex: "#D97706", solid: "#A25004", rgb: [217, 119, 6], badgeText: "#FDE68A", light: [253, 230, 138], fillFrom: "#B45309", fillTo: "#F59E0B" },
  rose: { label: "Rose", hex: "#F43F5E", solid: "#C32346", rgb: [244, 63, 94], badgeText: "#FDA4AF", light: [253, 164, 175], fillFrom: "#E11D48", fillTo: "#FB7185" },
};

export const ACCENT_NAMES = Object.keys(PALETTES) as AccentName[];

const KEY = "noitaforge.accent";
const accent = signal<AccentName>("violet");

void Storage.getItem(KEY).then((saved) => {
  if (saved && ACCENT_NAMES.includes(saved as AccentName)) accent.set(saved as AccentName);
});

export const accentName = () => accent();

export function setAccent(name: AccentName) {
  accent.set(name);
  void Storage.setItem(KEY, name);
}

/** The current palette with its derived colours. Read during render (the
 *  accessors it closes over subscribe), so glass, pills, glows and the
 *  progress rail follow a theme change. */
export function palette() {
  const p = PALETTES[accent()];
  const rgba = (a: number) => `rgba(${p.rgb[0]},${p.rgb[1]},${p.rgb[2]},${a})`;
  return {
    accent: p.hex,
    solid: p.solid,
    /** The hue as `r,g,b`, for alpha variants callers build themselves. */
    hue: `${p.rgb[0]},${p.rgb[1]},${p.rgb[2]}`,
    /** The soft fill behind badges and selected surfaces. */
    soft: rgba(0.16),
    badgeText: p.badgeText,
    badgeBorder: rgba(0.35),
    /** The accented glass panel's border. */
    panelBorder: rgba(0.7),
    /** The sliding light over the wizard's progress rail. */
    sheen: `rgba(${p.light[0]},${p.light[1]},${p.light[2]},0.34)`,
    /** The build bar's indeterminate light. */
    shimmer: `rgba(${p.light[0]},${p.light[1]},${p.light[2]},0.5)`,
    /** Glows: the current step's halo, the build fill's bloom. */
    glow: rgba(0.45),
    fillFrom: p.fillFrom,
    fillTo: p.fillTo,
    /** The aurora glow in the shell's backdrop. */
    aurora: p.hex,
  };
}

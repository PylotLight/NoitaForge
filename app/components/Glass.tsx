import { Text, View } from "nsh";
import type { JSX } from "nsh/jsx-runtime";

// The app's visual language: Liquid Glass over a luminous backdrop, on the
// theme tokens in nsh.json. Every surface composes these rather than
// restating glass, so the look stays coherent as surfaces are added.

export const ACCENT = "#8B5CF6";

/** The soft glows behind the glass, so Liquid Glass has light to refract.
 *  Absolutely positioned; the parent clips it. */
export function Aurora() {
  return (
    <View
      style={{
        position: "absolute", top: 0, right: 0, bottom: 0, left: 0, overflow: "hidden",
      }}
    >
      <View
        style={{
          position: "absolute", top: -70, left: -50, width: 280, height: 280,
          borderRadius: 999, backgroundColor: "#8B5CF6", opacity: 0.3, filter: "blur(64px)",
        }}
      />
      <View
        style={{
          position: "absolute", top: 140, right: -80, width: 300, height: 300,
          borderRadius: 999, backgroundColor: "#E8842C", opacity: 0.16, filter: "blur(72px)",
        }}
      />
      <View
        style={{
          position: "absolute", bottom: -100, left: 40, width: 280, height: 280,
          borderRadius: 999, backgroundColor: "#38BDF8", opacity: 0.12, filter: "blur(72px)",
        }}
      />
    </View>
  );
}

/** A sheet of Liquid Glass — the app's card / panel surface. */
export function GlassPanel(props: { accent?: boolean; class?: string; children?: JSX.Element }) {
  return (
    <View
      class={props.class}
      style={{
        glassEffect: "regular",
        glassTintColor: "rgba(255,255,255,0.05)",
        borderWidth: 1,
        borderColor: props.accent ? ACCENT : "rgba(255,255,255,0.16)",
        boxShadow: [{ x: 0, y: 8, blur: 24, color: "rgba(0,0,0,0.35)" }],
      }}
    >
      {props.children}
    </View>
  );
}

/** The app's button: a solid accent primary, or a glass secondary. */
export function GlassButton(props: {
  title: string;
  onPress?: () => void;
  primary?: boolean;
  disabled?: boolean;
}) {
  const off = props.disabled === true;
  return (
    <View
      onPress={off ? undefined : props.onPress}
      role="button"
      accessibilityLabel={props.title}
      class={off ? "self-start px-4 py-2 opacity-40" : "self-start px-4 py-2 active:opacity-80"}
      style={
        props.primary
          ? { backgroundColor: ACCENT, borderRadius: 14 }
          : {
              glassEffect: "regular",
              glassTintColor: "rgba(255,255,255,0.06)",
              borderWidth: 1,
              borderColor: "rgba(255,255,255,0.18)",
              borderRadius: 14,
            }
      }
    >
      <Text style={{ fontSize: 13, fontWeight: "600", color: props.primary ? "#FFFFFF" : "#EFEDF5" }}>
        {props.title}
      </Text>
    </View>
  );
}

/** The small accent eyebrow above a section title. */
export function Eyebrow(props: { text: string }) {
  return (
    <View class="flex-row items-center gap-2">
      <View class="h-4 w-1 rounded-full bg-primary" />
      <Text class="text-[11px] font-semibold text-muted-foreground">{props.text}</Text>
    </View>
  );
}
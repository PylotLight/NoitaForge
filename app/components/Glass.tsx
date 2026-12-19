import { LayoutAnimation, Text, View } from "nsh";
import type { JSX } from "nsh/jsx-runtime";
import type { ViewStyle } from "nsh";
import { palette } from "./Theme";

/** Spring + opacity transition for switching tabs or wizard steps. */
export function animateSwap() {
  LayoutAnimation.configureNext({
    duration: 220,
    create: { type: "easeOut", property: "opacity", duration: 200 },
    update: { type: "spring", stiffness: 360, damping: 32 },
    delete: { type: "easeIn", property: "opacity", duration: 120 },
  });
}

/** Crisp spring transition for collapsing/expanding cards and sections. */
export function animateCollapse() {
  LayoutAnimation.configureNext({
    duration: 200,
    create: { type: "easeOut", property: "opacity", duration: 180 },
    update: { type: "spring", stiffness: 400, damping: 34 },
    delete: { type: "easeIn", property: "opacity", duration: 110 },
  });
}

// The app's visual language: Liquid Glass over a luminous backdrop, on the
// theme tokens in nsh.json. Every surface composes these rather than
// restating glass, so the look stays coherent as surfaces are added.

export const DESTRUCTIVE = "#C13339";
export const WARNING = "#F59E0B";
export const SUCCESS = "#22C55E";
/** Body copy: between the muted label grey and full foreground, so
 *  paragraphs stay readable on the glass without shouting. */
export const BODY_TEXT = "#E0DCE9";

/** The soft glows behind the glass, so Liquid Glass has light to refract.
 *  Absolutely positioned; the parent clips it. */
export function Aurora() {
  return (
    <View
      style={{
        pointerEvents: "none",
        position: "absolute",
        top: 0,
        right: 0,
        bottom: 0,
        left: 0,
        overflow: "hidden",
      }}
    >
      <View
        style={{
          position: "absolute",
          top: -80,
          left: -60,
          width: 300,
          height: 300,
          borderRadius: 999,
          backgroundColor: palette().aurora,
          opacity: 0.28,
          filter: "blur(72px)",
        }}
      />
      <View
        style={{
          position: "absolute",
          top: 120,
          right: -90,
          width: 300,
          height: 300,
          borderRadius: 999,
          backgroundColor: "#E8842C",
          opacity: 0.14,
          filter: "blur(80px)",
        }}
      />
      <View
        style={{
          position: "absolute",
          bottom: -110,
          left: 60,
          width: 300,
          height: 300,
          borderRadius: 999,
          backgroundColor: "#38BDF8",
          opacity: 0.11,
          filter: "blur(80px)",
        }}
      />
    </View>
  );
}

/** A sheet of Liquid Glass — the app's card / panel surface. */
export function GlassPanel(props: {
  accent?: boolean;
  class?: string;
  /** The sheet's own extra styles (a width, an inset), merged after the
   *  glass's look so a sheet can size itself without a wrapper view. */
  style?: ViewStyle;
  children?: JSX.Element;
}) {
  return (
    <View
      class={props.class}
      style={{
        glassEffect: "regular",
        glassTintColor: "rgba(15,13,24,0.85)",
        backgroundColor: "rgba(15,13,24,0.88)",
        borderRadius: 16,
        borderCurve: "continuous",
        borderWidth: 1,
        borderColor: props.accent ? palette().panelBorder : "rgba(255,255,255,0.14)",
        boxShadow: [{ x: 0, y: 8, blur: 24, color: "rgba(0,0,0,0.32)" }],
        ...props.style,
      }}
    >
      {props.children}
    </View>
  );
}

/** The app's button: solid accent primary, destructive red, or glass secondary. */
export function GlassButton(props: {
  title: string;
  onPress?: () => void;
  primary?: boolean;
  destructive?: boolean;
  disabled?: boolean;
  size?: "sm" | "md";
}) {
  return (
    <View
      onPress={() => {
        if (props.disabled) return;
        props.onPress?.();
      }}
      role="button"
      accessibilityLabel={props.title}
      accessibilityState={{ disabled: props.disabled === true }}
      class={`self-start ${props.size === "sm" ? "px-3 py-1.5" : "px-4 py-2"} ${props.disabled ? "opacity-70" : "active:opacity-80"}`}
      style={
        props.primary
          ? {
              backgroundColor: palette().solid,
              borderRadius: 12,
              borderCurve: "continuous",
              borderWidth: 1,
              borderColor: "rgba(255,255,255,0.22)",
              cursor: props.disabled ? "default" : "pointer",
              transitionProperty: "opacity, background-color, border-color, transform",
              transitionDuration: "150ms",
              transitionTimingFunction: "ease-out",
            }
          : props.destructive
            ? {
                backgroundColor: DESTRUCTIVE,
                borderRadius: 12,
                borderCurve: "continuous",
                borderWidth: 1,
                borderColor: "rgba(255,255,255,0.18)",
                cursor: props.disabled ? "default" : "pointer",
                transitionProperty: "opacity, background-color, border-color, transform",
                transitionDuration: "150ms",
                transitionTimingFunction: "ease-out",
              }
            : {
                glassEffect: "regular interactive",
                glassTintColor: "rgba(15,13,24,0.75)",
                backgroundColor: "rgba(15,13,24,0.65)",
                borderWidth: 1,
                borderColor: "rgba(255,255,255,0.16)",
                borderRadius: 12,
                borderCurve: "continuous",
                cursor: props.disabled ? "default" : "pointer",
                transitionProperty: "opacity, background-color, border-color, transform",
                transitionDuration: "150ms",
                transitionTimingFunction: "ease-out",
              }
      }
    >
      <Text
        style={{
          fontSize: props.size === "sm" ? 12 : 13,
          fontWeight: "600",
          color: props.primary || props.destructive ? "#FFFFFF" : "#EFEDF5",
        }}
      >
        {props.title}
      </Text>
    </View>
  );
}

/** A compact subtle text action link for card headers and toolbars. */
export function SubtleAction(props: { title: string; onPress: () => void }) {
  return (
    <View
      role="button"
      accessibilityLabel={props.title}
      onPress={props.onPress}
      class="px-2 py-1 active:opacity-75"
      style={{
        borderRadius: 8,
        backgroundColor: "rgba(255,255,255,0.05)",
        borderWidth: 1,
        borderColor: "rgba(255,255,255,0.10)",
        cursor: "pointer",
        transitionProperty: "opacity, background-color, border-color",
        transitionDuration: "150ms",
        transitionTimingFunction: "ease-out",
      }}
    >
      <Text class="text-[12px] font-medium" style={{ color: "#E0DCE9" }}>{props.title}</Text>
    </View>
  );
}

/** Subtle horizontal rule inside glass cards. */
export function GlassDivider() {
  return (
    <View
      style={{
        height: 1,
        backgroundColor: "rgba(255,255,255,0.09)",
      }}
    />
  );
}

/** Small status pill with colored dot + concise text. */
export function StatusPill(props: {
  text: string;
  tone?: "ok" | "warn" | "muted" | "accent";
}) {
  return (
    <View
      class="flex-row items-center gap-1.5 px-2 py-0.5"
      style={{
        borderRadius: 999,
        backgroundColor: "rgba(255,255,255,0.06)",
        borderWidth: 1,
        borderColor: "rgba(255,255,255,0.09)",
      }}
    >
      <View
        class="h-1.5 w-1.5 rounded-full"
        style={{
          backgroundColor:
            props.tone === "ok"
              ? SUCCESS
              : props.tone === "warn"
                ? WARNING
                : props.tone === "accent"
                  ? palette().accent
                  : "#C8C2D4",
        }}
      />
      <Text class="text-[12px] text-muted-foreground">{props.text}</Text>
    </View>
  );
}

/** The small accent eyebrow above a section title. */
export function Eyebrow(props: { text: string }) {
  return (
    <View class="flex-row items-center gap-2">
      <View class="h-3.5 w-1 rounded-full" style={{ backgroundColor: palette().accent }} />
      <Text class="text-[12px] font-semibold" style={{ color: "#E0DCE9" }}>{props.text}</Text>
    </View>
  );
}

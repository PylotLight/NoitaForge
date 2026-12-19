import { Text, View } from "nsh";
import { palette } from "./Theme";

// Surface navigation: a unified segmented glass rail over the surfaces.
// The shell owns which surface is active; this renders the rail and reports
// the choice. Reads `props.active()` inside JSX expressions so NSH
// updates the active highlight reactively on tab switches.

export type SurfaceId =
  | "wizard"
  | "saves"
  | "backends"
  | "bench";

export const SURFACES: { id: SurfaceId; label: string }[] = [
  { id: "wizard", label: "Setup" },
  { id: "saves", label: "Save Manager" },
  { id: "backends", label: "Backends" },
  { id: "bench", label: "Bench" },
];

export function SurfaceNav(props: {
  active: () => SurfaceId;
  onSelect: (id: SurfaceId) => void;
}) {
  return (
    <View
      role="tablist"
      class="flex-row items-center justify-between p-1"
      style={{
        glassEffect: "regular",
        glassTintColor: "rgba(15,13,24,0.75)",
        backgroundColor: "rgba(15,13,24,0.75)",
        borderRadius: 14,
        borderCurve: "continuous",
        borderWidth: 1,
        borderColor: "rgba(255,255,255,0.12)",
      }}
    >
      <Each of={SURFACES}>
        {(s) => (
          <View
            onPress={() => props.onSelect(s().id)}
            role="tab"
            accessibilityLabel={s().label}
            accessibilityState={{ selected: props.active() === s().id }}
            class="px-2.5 py-1.5 active:opacity-80"
            style={{
              backgroundColor: props.active() === s().id ? palette().solid : "transparent",
              borderRadius: 10,
              borderCurve: "continuous",
              cursor: "pointer",
              transitionProperty: "background-color, opacity",
              transitionDuration: "180ms",
              transitionTimingFunction: "ease-out",
            }}
          >
            <Text
              style={{
                fontSize: 12,
                fontWeight: props.active() === s().id ? "600" : "500",
                color: props.active() === s().id ? "#FFFFFF" : "#E0DCE9",
              }}
            >
              {s().label}
            </Text>
          </View>
        )}
      </Each>
    </View>
  );
}

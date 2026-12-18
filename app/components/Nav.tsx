import { Text, View } from "nsh";
import type { JSX } from "nsh/jsx-runtime";
import { ACCENT } from "./Glass";

// Surface navigation: a segmented rail of glass pills. The shell owns which
// surface is active; this just renders the rail and reports the choice.

export type SurfaceId =
  | "wizard"
  | "saves"
  | "steamImport"
  | "steamCloud"
  | "backends"
  | "bench";

export const SURFACES: { id: SurfaceId; label: string }[] = [
  { id: "wizard", label: "Setup" },
  { id: "saves", label: "Saves" },
  { id: "steamImport", label: "Windows saves" },
  { id: "steamCloud", label: "Steam Cloud" },
  { id: "backends", label: "Backends" },
  { id: "bench", label: "Bench" },
];

export function SurfaceNav(props: {
  active: SurfaceId;
  onSelect: (id: SurfaceId) => void;
}) {
  const pills: JSX.Element[] = [];
  for (const s of SURFACES) {
    const on = props.active === s.id;
    pills.push(
      <View
        onPress={() => props.onSelect(s.id)}
        role="button"
        accessibilityLabel={s.label}
        class="px-3 py-1.5"
        style={
          on
            ? { backgroundColor: ACCENT, borderRadius: 12 }
            : {
                glassEffect: "regular",
                glassTintColor: "rgba(255,255,255,0.05)",
                borderWidth: 1,
                borderColor: "rgba(255,255,255,0.14)",
                borderRadius: 12,
              }
        }
      >
        <Text
          style={{
            fontSize: 12,
            fontWeight: "600",
            color: on ? "#FFFFFF" : "#EFEDF5",
          }}
        >
          {s.label}
        </Text>
      </View>,
    );
  }
  return <View class="flex-row gap-2">{pills}</View>;
}
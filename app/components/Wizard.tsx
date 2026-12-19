import { Easing, Text, View, createMotion, effect } from "nsh";
import type { JSX } from "nsh/jsx-runtime";
import { BODY_TEXT, GlassPanel } from "./Glass";
import { palette } from "./Theme";

/** A wizard progress rail: one segment per step; reached steps accented,
 *  and clickable if `onSelectStep` is provided. Reads `props.step` via
 *  accessor so NSH updates segments reactively. The current step's bar
 *  glows and shimmers with a light of its own, so progress reads as moving. */
export function WizardProgress(props: {
  step: () => number;
  total: number;
  labels?: string[];
  onSelectStep?: (index: number) => void;
}) {
  const indices = Array.from({ length: props.total }, (_, i) => i);
  // The shimmer's travel and the current step's glow: both loop for as
  // long as the rail is on screen.
  const sheen = createMotion({ initial: { opacity: 0 } });
  const glow = createMotion();
  effect(() => {
    void sheen.play({
      keyframes: [
        { translateX: -44, opacity: 0 },
        { offset: 0.18, opacity: 1 },
        { offset: 0.72, opacity: 1 },
        { translateX: 130, opacity: 0 },
      ],
      duration: 1500,
      delay: 300,
      iterations: "infinite",
      easing: Easing.inOut(Easing.quad),
    });
    void glow.play({
      keyframes: [
        { opacity: 0.5 },
        { opacity: 0.26 },
        { opacity: 0.5 },
      ],
      duration: 2000,
      iterations: "infinite",
      easing: Easing.inOut(Easing.quad),
    });
    return () => {
      sheen.stop();
      glow.stop();
    };
  });
  return (
    <View class="flex-row gap-2" style={{ position: "relative", overflow: "hidden" }}>
      <Each of={indices}>
        {(i) => (
          <View
            onPress={props.onSelectStep ? () => props.onSelectStep?.(i()) : undefined}
            role={props.onSelectStep ? "button" : undefined}
            accessibilityLabel={props.labels?.[i()] ?? `Step ${i() + 1}`}
            accessibilityState={{ current: i() === props.step() }}
            class="flex-1 gap-1 py-1"
            style={{ cursor: props.onSelectStep ? "pointer" : "default" }}
          >
            <View style={{ position: "relative" }}>
              <If when={i() === props.step()}>
                <View
                  style={{
                    position: "absolute",
                    top: -2,
                    bottom: -2,
                    left: -1,
                    right: -1,
                    borderRadius: 999,
                    backgroundColor: palette().accent,
                    filter: "blur(5px)",
                    ...glow.style,
                  }}
                />
              </If>
              <View
                testID="progress-seg"
                class="h-1.5 rounded-full"
                style={{
                  backgroundColor: i() <= props.step() ? palette().accent : "rgba(255,255,255,0.12)",
                  opacity: i() === props.step() ? 1 : i() < props.step() ? 0.65 : 1,
                  boxShadow:
                    i() === props.step()
                      ? [{ x: 0, y: 0, blur: 6, color: palette().glow }]
                      : undefined,
                  overflow: "hidden",
                  transitionProperty: "background-color, opacity",
                  transitionDuration: "220ms",
                  transitionTimingFunction: "ease-out",
                }}
              >
                {/* The shimmer lives inside the active bar: clipped to it,
                    crossing the segment and out of sight. */}
                <If when={i() === props.step()}>
                  <View
                    style={{
                      position: "absolute",
                      top: 0,
                      bottom: 0,
                      width: 36,
                      borderRadius: 999,
                      backgroundImage:
                        `linear-gradient(90deg, rgba(255,255,255,0) 0%, ${palette().sheen} 50%, rgba(255,255,255,0) 100%)`,
                      filter: "blur(2px)",
                      ...sheen.style,
                    }}
                  />
                </If>
              </View>
            </View>
            {props.labels?.[i()] ? (
              <Text
                class="text-[11px]"
                style={{
                  fontWeight: i() === props.step() ? "600" : "400",
                  color: i() === props.step() ? "#EFEDF5" : "#C8C2D4",
                }}
              >
                {props.labels[i()]}
              </Text>
            ) : null}
          </View>
        )}
      </Each>
    </View>
  );
}

/** The build step's own progress bar, while setup runs: determinate on
 *  the engine's percentage, a sliding light while there is none yet
 *  (checking files, installing). Separate from the step rail above. */
export function BuildProgress(props: { pct: () => number | null }) {
  const shimmer = createMotion();
  effect(() => {
    void shimmer.play({
      keyframes: [
        { translateX: -180, opacity: 0 },
        { offset: 0.2, opacity: 1 },
        { offset: 0.8, opacity: 1 },
        { translateX: 500, opacity: 0 },
      ],
      duration: 1500,
      iterations: "infinite",
      easing: Easing.inOut(Easing.quad),
    });
    return () => shimmer.stop();
  });
  return (
    <View
      role="progressbar"
      accessibilityLabel="Setup progress"
      accessibilityValue={{ min: 0, max: 100, now: props.pct() ?? undefined }}
      style={{
        height: 8,
        borderRadius: 999,
        backgroundColor: "rgba(255,255,255,0.08)",
        overflow: "hidden",
        position: "relative",
      }}
    >
      <If when={props.pct() !== null}>
        <View
          style={{
            position: "absolute",
            top: 0,
            bottom: 0,
            left: 0,
            width: `${props.pct() ?? 0}%`,
            minWidth: 10,
            borderRadius: 999,
            backgroundImage: `linear-gradient(90deg, ${palette().fillFrom} 0%, ${palette().fillTo} 100%)`,
            boxShadow: [{ x: 0, y: 0, blur: 10, color: palette().glow }],
          }}
        />
      </If>
      <If when={props.pct() === null}>
        <View
          style={{
            position: "absolute",
            top: 0,
            bottom: 0,
            width: 160,
            borderRadius: 999,
            backgroundImage:
              `linear-gradient(90deg, rgba(${palette().hue},0) 0%, ${palette().shimmer} 50%, rgba(${palette().hue},0) 100%)`,
            ...shimmer.style,
          }}
        />
      </If>
    </View>
  );
}

/** One wizard step: a glass panel with a step badge, title, body and inline content. */
export function WizardStepCard(props: {
  stepIndex: number;
  totalSteps: number;
  title: string;
  body?: string;
  children?: JSX.Element;
}) {
  return (
    <GlassPanel class="p-4 gap-3">
      <View class="flex-row items-center gap-2.5">
        <View
          testID="step-badge"
          class="px-2 py-0.5"
          style={{
            borderRadius: 999,
            backgroundColor: palette().soft,
            borderWidth: 1,
            borderColor: palette().badgeBorder,
          }}
        >
          <Text style={{ fontSize: 12, fontWeight: "600", color: palette().badgeText }}>
            {`Step ${props.stepIndex + 1} of ${props.totalSteps}`}
          </Text>
        </View>
        <Text class="text-[17px] font-semibold text-card-foreground">{props.title}</Text>
      </View>
      {props.body ? (
        <Text class="text-[13px]" style={{ lineHeight: 19, color: BODY_TEXT }}>
          {props.body}
        </Text>
      ) : null}
      {props.children}
    </GlassPanel>
  );
}

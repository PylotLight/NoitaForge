import { Text, View } from "nsh";
import type { JSX } from "nsh/jsx-runtime";
import { GlassPanel } from "./Glass";

/** A wizard progress rail: one segment per step; reached steps accented. */
export function WizardProgress(props: { step: number; total: number }) {
  const segs: JSX.Element[] = [];
  for (let i = 0; i < props.total; i++) {
    segs.push(
      <View
        class={
          i <= props.step ? "h-1 flex-1 rounded-full bg-primary" : "h-1 flex-1 rounded-full bg-border"
        }
      />,
    );
  }
  return <View class="flex-row gap-2">{segs}</View>;
}

/** One wizard step: a glass panel with a title, an optional body and children. */
export function WizardStepCard(props: {
  title: string;
  body?: string;
  children?: JSX.Element;
}) {
  return (
    <GlassPanel class="p-4 gap-3">
      <Text class="text-[17px] font-semibold text-card-foreground">{props.title}</Text>
      {props.body ? <Text class="text-[13px] text-muted-foreground">{props.body}</Text> : null}
      {props.children}
    </GlassPanel>
  );
}
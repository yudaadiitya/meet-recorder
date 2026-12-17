export type OrbState = "idle" | "thinking" | "listening" | "done";

export function AiOrb({ state = "idle", size = 76 }: { state?: OrbState; size?: number }) {
  return (
    <div
      className={`ai-orb ${state}`}
      style={{ width: size, height: size }}
      aria-hidden="true"
    />
  );
}

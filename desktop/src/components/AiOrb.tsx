export type OrbState = "idle" | "thinking" | "listening" | "done";

export function AiOrb({
  state = "idle",
  size = 76,
  level = 0,
}: {
  state?: OrbState;
  size?: number;
  level?: number;
}) {
  const boost = state === "listening" ? Math.min(1, Math.max(0, level * 2.5)) : 0;
  const scale = state === "listening" ? 1 + boost * 0.1 : 1;
  return (
    <div
      className={`ai-orb ${state}`}
      style={{
        width: size,
        height: size,
        transform: state === "listening" ? `scale(${scale.toFixed(3)})` : undefined,
        boxShadow:
          state === "listening"
            ? `0 8px ${(24 + boost * 18).toFixed(0)}px rgba(244, 63, 94, ${(0.28 + boost * 0.35).toFixed(2)}), inset 0 2px 6px rgba(255, 255, 255, 0.65)`
            : undefined,
      }}
      aria-hidden="true"
    />
  );
}

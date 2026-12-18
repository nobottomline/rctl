/** The avatar button's look, shared by the stand-in and the real menu trigger. */
export const AVATAR_BUTTON =
  "relative grid size-10 place-items-center rounded-full outline-none transition-shadow focus-visible:ring-3 focus-visible:ring-ring/40 md:size-9 data-popup-open:ring-3 data-popup-open:ring-foreground/10"

/** The admin's avatar, with a dot when a relay update waits. */
export function Avatar({ dot }: { dot: boolean }) {
  return (
    <>
      <span
        aria-hidden
        className="grid size-8 place-items-center rounded-full text-[13px] font-semibold text-white select-none"
        style={{ background: "linear-gradient(140deg, oklch(0.68 0.13 45), oklch(0.5 0.13 70))" }}
      >
        A
      </span>
      {dot && <span aria-hidden className="absolute top-0.5 right-0.5 size-2.5 rounded-full bg-brand ring-2 ring-popover" />}
    </>
  )
}

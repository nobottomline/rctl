import { useSyncExternalStore, type ReactNode } from "react"
import type { ExternalToast } from "sonner"

/**
 * Sonner's `toast`, with the app's rules applied in one place:
 *
 * - The same message never stacks. A toast of the same kind and title
 *   replaces the one on screen (and its timer starts again) instead of
 *   piling a copy on top; pass `id` to group differently worded messages.
 * - How long one stays depends on what it asks of the person: a
 *   confirmation goes quickly, an error stays long enough to read, and an
 *   error that asks for a step (Reload) stays until it is taken or closed.
 *   An explicit `duration` wins.
 *
 * Every toast can be closed by the person (see `components/ui/sonner`).
 *
 * Sonner and its toaster load with the first toast, not with the page: a
 * calm session never shows one. Calls made while it loads are shown once
 * the toaster is up, in order.
 */
type Message = ReactNode
type Kind = "default" | "success" | "info" | "warning" | "error"

const DURATION: Record<Kind, number> = {
  success: 4_000,
  default: 6_000,
  info: 6_000,
  warning: 8_000,
  error: 8_000,
}

function withRules(kind: Kind, message: Message, data: ExternalToast = {}): ExternalToast {
  return {
    ...data,
    id: data.id ?? (typeof message === "string" ? `${kind}:${message}` : undefined),
    duration: data.duration ?? (kind === "error" && data.action ? Infinity : DURATION[kind]),
  }
}

type Sonner = typeof import("sonner")

// The toaster mounts on demand (see LazyToaster in main.tsx) and reports
// back once it listens; only then are queued toasts sent.
let wanted = false
let ready: () => void = () => {}
const mounted = new Promise<void>((resolve) => (ready = resolve))
const listeners = new Set<() => void>()
let loading: Promise<Sonner> | null = null

function sonner(): Promise<Sonner> {
  if (!loading) {
    wanted = true
    for (const l of listeners) l()
    loading = Promise.all([import("sonner"), mounted]).then(([m]) => m)
  }
  return loading
}

/** Whether the toaster should be on the page; read by main.tsx. */
export function useToasterWanted(): boolean {
  return useSyncExternalStore(
    (l) => {
      listeners.add(l)
      return () => listeners.delete(l)
    },
    () => wanted
  )
}

/** Called by the toaster once it is mounted and listening. */
export function toasterMounted() {
  ready()
}

const show = (kind: Kind) => (message: Message, data?: ExternalToast) => {
  void sonner().then(({ toast: t }) => {
    const options = withRules(kind, message, data)
    if (kind === "default") t(message, options)
    else t[kind](message, options)
  })
}

export const toast = Object.assign(show("default"), {
  success: show("success"),
  info: show("info"),
  warning: show("warning"),
  error: show("error"),
  dismiss: (id?: string | number) => {
    if (loading) void loading.then(({ toast: t }) => t.dismiss(id))
  },
})

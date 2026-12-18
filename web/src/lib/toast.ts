import { toast as sonner, type ExternalToast } from "sonner"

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
 */
type Message = Parameters<typeof sonner>[0]
type Kind = "default" | "success" | "info" | "warning" | "error"

const DURATION: Record<Kind, number> = {
  success: 4_000,
  default: 6_000,
  info: 6_000,
  warning: 8_000,
  error: 8_000,
}

function withRules(
  kind: Kind,
  message: Message,
  data: ExternalToast = {}
): ExternalToast {
  return {
    ...data,
    id:
      data.id ??
      (typeof message === "string" ? `${kind}:${message}` : undefined),
    duration:
      data.duration ??
      (kind === "error" && data.action ? Infinity : DURATION[kind]),
  }
}

export const toast = Object.assign(
  (message: Message, data?: ExternalToast) =>
    sonner(message, withRules("default", message, data)),
  {
    success: (message: Message, data?: ExternalToast) =>
      sonner.success(message, withRules("success", message, data)),
    info: (message: Message, data?: ExternalToast) =>
      sonner.info(message, withRules("info", message, data)),
    warning: (message: Message, data?: ExternalToast) =>
      sonner.warning(message, withRules("warning", message, data)),
    error: (message: Message, data?: ExternalToast) =>
      sonner.error(message, withRules("error", message, data)),
    dismiss: sonner.dismiss,
  }
)

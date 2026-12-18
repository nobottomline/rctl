import { useEffect, useSyncExternalStore } from "react"
import { api } from "@/lib/api"
import type { Device } from "@/types"

/*
 * What a device physically looks like, so rows and the inspector can draw
 * it at true relative scale (an iPad Pro dwarfs an iPhone mini). The relay's
 * device list carries no model, so the shape comes from the device itself
 * (/v1/deviceinfo, only while it is online and approved), is remembered in
 * this browser per device, and until then is guessed from the name the
 * owner gave it.
 */

export type DeviceShape = {
  /** Marketing name, when known. */
  model: string
  family: "phone" | "pad"
  /** Body in millimetres, portrait. */
  w: number
  h: number
  /** Body corner radius, millimetres. */
  radius: number
  /** Bezel on the long sides and on the short sides, millimetres. */
  side: number
  end: number
  /** Screen corner radius, millimetres. */
  screenRadius: number
  homeButton: boolean
  orientation: "portrait" | "landscape"
  /** True when the shape came from the device rather than from its name. */
  reported: boolean
}

type Spec = Omit<DeviceShape, "model" | "orientation" | "reported">

// Physical sizes from the manufacturer's published dimensions.
const PHONE_HOME: Spec = { family: "phone", w: 67.3, h: 138.4, radius: 9, side: 4.4, end: 19, screenRadius: 0.6, homeButton: true }
const PHONE_MINI: Spec = { family: "phone", w: 64.2, h: 131.5, radius: 10, side: 3.2, end: 3.2, screenRadius: 7.4, homeButton: false }
const PHONE_MODERN: Spec = { family: "phone", w: 71.5, h: 146.7, radius: 11, side: 3.2, end: 3.2, screenRadius: 8.4, homeButton: false }
const PAD_PRO_11: Spec = { family: "pad", w: 178.5, h: 247.6, radius: 11, side: 7.4, end: 7.4, screenRadius: 5.6, homeButton: false }
const PAD_PRO_129: Spec = { family: "pad", w: 214.9, h: 280.6, radius: 11, side: 10, end: 17, screenRadius: 0.8, homeButton: true }
const PAD_97: Spec = { family: "pad", w: 169.5, h: 240, radius: 11, side: 9, end: 20, screenRadius: 0.8, homeButton: true }
const PAD_AIR_105: Spec = { family: "pad", w: 174.1, h: 250.6, radius: 11, side: 8, end: 17, screenRadius: 0.8, homeButton: true }
const PAD_MINI: Spec = { family: "pad", w: 134.8, h: 203.2, radius: 10, side: 7.5, end: 17.5, screenRadius: 0.8, homeButton: true }

/** Hardware identifiers first, they are exact; then marketing names. */
const BY_ID: [RegExp, Spec][] = [
  [/^iPhone13,1$/, PHONE_MINI],
  [/^iPhone14,4$/, PHONE_MINI],
  [/^iPhone(8,4|12,8|14,6)$/, PHONE_HOME],
  [/^iPhone(9|10),[1-5]$/, PHONE_HOME],
  [/^iPhone(8|9|10),/, PHONE_HOME],
  [/^iPhone/, PHONE_MODERN],
  [/^iPad(6,[78]|7,[12])$/, PAD_PRO_129],
  [/^iPad(8,[1-4]|13,[4-7])$/, PAD_PRO_11],
  [/^iPad11,[12]$/, PAD_MINI],
  [/^iPad11,[34]$/, PAD_AIR_105],
  [/^iPad(6,1[12]|7,[56])$/, PAD_97],
  [/^iPad/, PAD_PRO_11],
]

const BY_NAME: [RegExp, Spec][] = [
  [/iphone\s*(se|[678])\b/i, PHONE_HOME],
  [/iphone\s*1[23]\s*mini/i, PHONE_MINI],
  [/iphone/i, PHONE_MODERN],
  [/ipad\s*mini/i, PAD_MINI],
  [/ipad\s*pro.*12\.9/i, PAD_PRO_129],
  [/ipad\s*pro/i, PAD_PRO_11],
  [/ipad\s*air/i, PAD_AIR_105],
  [/ipad\s*\(\s*[5-9]th/i, PAD_97],
  [/ipad|display|tablet/i, PAD_PRO_11],
]

function match(table: [RegExp, Spec][], value?: string): Spec | null {
  if (!value) return null
  for (const [pattern, spec] of table) if (pattern.test(value)) return spec
  return null
}

export type Reported = { model?: string; model_id?: string; orientation?: string }

/** A shape from what the device reported, else from its name. */
export function shapeOf(device: Device, reported?: Reported | null): DeviceShape {
  const exact = match(BY_ID, reported?.model_id) ?? match(BY_NAME, reported?.model)
  const spec = exact ?? match(BY_NAME, device.name) ?? PHONE_MODERN
  const told = reported?.orientation
  // Without a report, a tablet is drawn as it usually lives (on a stand,
  // sideways) and a phone upright.
  const orientation =
    told === "landscape" || told === "portrait"
      ? told
      : spec.family === "pad"
        ? "landscape"
        : "portrait"
  return {
    ...spec,
    model: reported?.model ?? (spec.family === "pad" ? "iPad" : "iPhone"),
    orientation,
    reported: !!exact,
  }
}

/** The drawn box in millimetres, orientation applied. */
export function boxOf(shape: DeviceShape) {
  return shape.orientation === "landscape" ? { w: shape.h, h: shape.w } : { w: shape.w, h: shape.h }
}

const STORE_KEY = "rctl.device.shapes"

function readStore(): Record<string, Reported> {
  try {
    const raw = localStorage.getItem(STORE_KEY)
    const parsed: unknown = raw ? JSON.parse(raw) : {}
    return parsed && typeof parsed === "object" ? (parsed as Record<string, Reported>) : {}
  } catch {
    return {}
  }
}

function writeStore(value: Record<string, Reported>) {
  try {
    localStorage.setItem(STORE_KEY, JSON.stringify(value))
  } catch {
    /* a private window: shapes are guessed again next time */
  }
}

// One store for the page: every row and inspector reads the same answers,
// and each device is asked at most once per page load.
let known: Record<string, Reported> = readStore()
const asked = new Set<string>()
const listeners = new Set<() => void>()
// Moves on when the store is forgotten, so an answer asked for before then
// is not written back.
let generation = 0

function changed() {
  for (const listener of listeners) listener()
}

/**
 * Forgets every remembered shape, in this page and in the browser: they
 * name the relay's devices, which belong to the signed-in session.
 */
export function forgetDeviceShapes() {
  generation++
  asked.clear()
  try {
    localStorage.removeItem(STORE_KEY)
  } catch {
    /* nothing stored */
  }
  if (!Object.keys(known).length) return
  known = {}
  changed()
}

/** Drops remembered shapes of devices the relay no longer has. */
export function pruneDeviceShapes(ids: readonly string[]) {
  const keep = new Set(ids)
  const gone = Object.keys(known).filter((id) => !keep.has(id))
  if (!gone.length) return
  const next = { ...known }
  for (const id of gone) delete next[id]
  known = next
  writeStore(known)
  changed()
}

function subscribe(listener: () => void) {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

function ask(id: string) {
  if (asked.has(id)) return
  asked.add(id)
  const asking = generation
  api.deviceInfo(id).then(
    (info) => {
      if (asking !== generation) return
      const next: Reported = { model: info.model, model_id: info.model_id }
      const orientation = (info as { orientation?: unknown }).orientation
      if (orientation === "landscape" || orientation === "portrait") next.orientation = orientation
      const prev = known[id]
      if (prev && prev.model_id === next.model_id && prev.model === next.model && prev.orientation === next.orientation)
        return
      known = { ...known, [id]: next }
      writeStore(known)
      changed()
    },
    () => {
      if (asking === generation) asked.delete(id)
    }
  )
}

/**
 * Reported model facts per device id. Remembered ones are there on the first
 * frame; reachable devices not yet known are asked once per page load, so
 * the 10 s poll never refetches.
 */
export function useReportedModels(devices: Device[]): Record<string, Reported> {
  const reachable = devices
    .filter((d) => d.online && d.status === "approved" && !known[d.id])
    .map((d) => d.id)
    .join(",")
  useEffect(() => {
    if (reachable) for (const id of reachable.split(",")) ask(id)
  }, [reachable])
  return useSyncExternalStore(subscribe, () => known)
}

/** The shape of one device, reported or guessed. */
export function useDeviceShape(device: Device): DeviceShape {
  const models = useReportedModels([device])
  return shapeOf(device, models[device.id])
}

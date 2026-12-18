import { lazy } from "react"
import type { InspectorContent, InspectorKind } from "@/components/app/inspector"
import type { Page } from "@/lib/router"

/*
 * What the inspector draws for each kind of record. Each feature owns its
 * file and default-exports a component taking InspectorContentProps; the
 * code loads the first time a record of that kind opens (or when its page
 * is shown, see preloadInspector).
 */

const loaders = {
  device: () => import("@/features/devices/device-inspector"),
  controller: () => import("@/features/controllers/controller-inspector"),
  guest: () => import("@/features/guests/guest-inspector"),
  activity: () => import("@/features/activity/activity-inspector"),
} satisfies Record<InspectorKind, () => Promise<{ default: InspectorContent }>>

const INSPECTORS: Record<InspectorKind, InspectorContent> = {
  device: lazy(loaders.device),
  controller: lazy(loaders.controller),
  guest: lazy(loaders.guest),
  activity: lazy(loaders.activity),
}

/** Which kind of record a page's `id` names. The overview opens devices. */
export const PAGE_INSPECTOR: Record<Page, InspectorKind> = {
  overview: "device",
  devices: "device",
  controllers: "controller",
  guests: "guest",
  activity: "activity",
}

/** Each page's inspector content, for the InspectorHost. */
export const PAGE_CONTENT: Record<Page, InspectorContent> = {
  overview: INSPECTORS.device,
  devices: INSPECTORS.device,
  controllers: INSPECTORS.controller,
  guests: INSPECTORS.guest,
  activity: INSPECTORS.activity,
}

/** Fetches a kind's code ahead of its first opening. */
export function preloadInspector(kind: InspectorKind) {
  void loaders[kind]()
}

// Thin client over the relay admin API. Cookies carry the session, so every
// request is credentialed same-origin. A 401 means "not signed in".

import type {
  HostUpdateStatus,
  AuditResponse,
  CreateEnrollmentOptions,
  CreateDevicePackageOptions,
  ControllerPairing,
  ControllerScope,
  ControllersResponse,
  DeviceInfo,
  DevicesResponse,
  DiagnosticsResponse,
  Enrollment,
  EnrollmentSummary,
  LocalAccessStatus,
  RelayStatus,
  RevokeResult,
  SessionsResponse,
  UpdateStatus,
} from '../types'
import type { DisconnectResult } from './disconnect'

interface EnrollmentsResponse {
  enrollments: EnrollmentSummary[]
}

export class ApiError extends Error {
  status: number
  /** The relay's error code (`device_offline`), also kept as `message`. */
  code: string
  constructor(message: string, status: number) {
    super(message)
    this.name = 'ApiError'
    this.status = status
    this.code = message
  }
}

const DEFAULT_TIMEOUT_MS = 30_000
const DOWNLOAD_TIMEOUT_MS = 120_000
const TOUCH_HEADER = String((typeof navigator !== 'undefined' && navigator.maxTouchPoints) || 0)

interface InFlightEntry {
  gen: number
  promise: Promise<unknown>
  subscribers: number
  abort: () => void
}

let mutationGen = 0
const inFlightGets = new Map<string, InFlightEntry>()

function invalidateInFlightGets() {
  mutationGen++
  inFlightGets.clear()
}

function setHeaderCaseInsensitive(headers: Record<string, string>, name: string, value: string) {
  const lower = name.toLowerCase()
  for (const key of Object.keys(headers)) {
    if (key.toLowerCase() === lower && key !== name) delete headers[key]
  }
  headers[name] = value
}

function mergeHeaders(base: Record<string, string>, extra?: HeadersInit): Record<string, string> {
  if (!extra) return base
  if (extra instanceof Headers) {
    extra.forEach((value, key) => {
      setHeaderCaseInsensitive(base, key, value)
    })
    return base
  }
  if (Array.isArray(extra)) {
    for (let i = 0; i < extra.length; i++) {
      setHeaderCaseInsensitive(base, extra[i][0], extra[i][1])
    }
    return base
  }
  for (const [key, value] of Object.entries(extra)) {
    if (value !== undefined) setHeaderCaseInsensitive(base, key, value)
  }
  return base
}

function hasHeader(headers: Record<string, string>, name: string): boolean {
  const lower = name.toLowerCase()
  for (const key of Object.keys(headers)) {
    if (key.toLowerCase() === lower) return true
  }
  return false
}

function abortReason(signal: AbortSignal): unknown {
  return signal.reason ?? new DOMException('The operation was aborted.', 'AbortError')
}

function createTimedSignal(timeoutMs: number, external?: AbortSignal | null) {
  const controller = new AbortController()
  const timer = setTimeout(() => {
    controller.abort(new DOMException('Request timed out', 'TimeoutError'))
  }, timeoutMs)
  const onExternalAbort = () => controller.abort(abortReason(external!))
  if (external) {
    if (external.aborted) {
      clearTimeout(timer)
      controller.abort(abortReason(external))
    } else {
      external.addEventListener('abort', onExternalAbort, { once: true })
    }
  }
  return {
    controller,
    cleanup() {
      clearTimeout(timer)
      external?.removeEventListener('abort', onExternalAbort)
    },
  }
}

async function parseJsonResponse<T>(res: Response): Promise<T> {
  let body: unknown = {}
  if (res.status !== 204 && res.headers?.get('Content-Length') !== '0') {
    try {
      body = await res.json()
    } catch {
      /* empty or non-JSON body falls back to {} */
    }
  }
  if (!res.ok) {
    const message = (body as { error?: string } | null)?.error || res.statusText
    throw new ApiError(message, res.status)
  }
  return body as T
}

function subscribeInFlight<T>(entry: InFlightEntry, signal?: AbortSignal | null): Promise<T> {
  if (!signal) {
    entry.subscribers++
    return entry.promise.finally(() => {
      entry.subscribers--
    }) as Promise<T>
  }
  if (signal.aborted) return Promise.reject(abortReason(signal))
  entry.subscribers++
  return new Promise<T>((resolve, reject) => {
    let settled = false
    const onAbort = () => {
      if (settled) return
      settled = true
      entry.subscribers--
      if (entry.subscribers <= 0) entry.abort()
      reject(abortReason(signal))
    }
    signal.addEventListener('abort', onAbort, { once: true })
    entry.promise.then(
      (value) => {
        if (settled) return
        settled = true
        entry.subscribers--
        signal.removeEventListener('abort', onAbort)
        resolve(value as T)
      },
      (error) => {
        if (settled) return
        settled = true
        entry.subscribers--
        signal.removeEventListener('abort', onAbort)
        reject(error)
      },
    )
  })
}

export async function request<T>(path: string, options: RequestInit = {}): Promise<T> {
  const method = (options.method || 'GET').toUpperCase()
  const isMutation = method !== 'GET' && method !== 'HEAD'
  if (isMutation) invalidateInFlightGets()

  // Deduplicate simultaneous identical GET requests while preserving strict
  // freshness across mutations (invalidated before and after any non-GET call).
  if (
    method === 'GET' &&
    options.body === undefined &&
    !options.headers &&
    !options.cache &&
    !options.credentials &&
    !options.mode &&
    !options.redirect &&
    !options.referrer &&
    !options.integrity
  ) {
    const existing = inFlightGets.get(path)
    if (existing && existing.gen === mutationGen) {
      return subscribeInFlight<T>(existing, options.signal)
    }
    if (options.signal?.aborted) throw abortReason(options.signal)

    const gen = mutationGen
    const { controller, cleanup } = createTimedSignal(DEFAULT_TIMEOUT_MS)
    const entry: InFlightEntry = {
      gen,
      subscribers: 0,
      abort: () => {
        cleanup()
        if (inFlightGets.get(path) === entry) inFlightGets.delete(path)
        controller.abort()
      },
      promise: Promise.resolve(),
    }
    let fetchPromise: Promise<Response>
    try {
      fetchPromise = fetch(path, {
        credentials: 'same-origin',
        ...options,
        signal: controller.signal,
        headers: {
          // iPadOS Safari masquerades as macOS in its User-Agent; send the touch-point
          // count so the relay can tell an iPad from a Mac in the sessions list.
          'X-RCTL-Touch': TOUCH_HEADER,
        },
      })
    } catch (error) {
      cleanup()
      throw error
    }
    entry.promise = fetchPromise
      .then((res) => parseJsonResponse<T>(res))
      .finally(() => {
        cleanup()
        if (inFlightGets.get(path) === entry) inFlightGets.delete(path)
      })
    // Prevent unhandled rejection if every subscriber aborted before settlement.
    entry.promise.catch(() => {})
    inFlightGets.set(path, entry)
    return subscribeInFlight<T>(entry, options.signal)
  }

  const headers = mergeHeaders(
    {
      'X-RCTL-Touch': TOUCH_HEADER,
    },
    options.headers,
  )
  // Keep Content-Type: application/json on all mutations (including body-less
  // POSTs such as /api/admin/updates/check, where the relay requires JSON).
  if ((isMutation || options.body !== undefined) && !hasHeader(headers, 'Content-Type')) {
    headers['Content-Type'] = 'application/json'
  }
  const { controller, cleanup } = createTimedSignal(DEFAULT_TIMEOUT_MS, options.signal)
  try {
    const res = await fetch(path, {
      credentials: 'same-origin',
      ...options,
      signal: controller.signal,
      headers,
    })
    return await parseJsonResponse<T>(res)
  } finally {
    cleanup()
    if (isMutation) invalidateInFlightGets()
  }
}

async function requestDownload(path: string, body: unknown): Promise<{ blob: Blob; filename: string }> {
  invalidateInFlightGets()
  const { controller, cleanup } = createTimedSignal(DOWNLOAD_TIMEOUT_MS)
  try {
    const res = await fetch(path, {
      method: 'POST',
      credentials: 'same-origin',
      signal: controller.signal,
      headers: {
        'Content-Type': 'application/json',
        'X-RCTL-Touch': TOUCH_HEADER,
      },
      body: JSON.stringify(body),
    })
    if (!res.ok) {
      let message = res.statusText
      try {
        message = ((await res.json()) as { error?: string }).error || message
      } catch {
        /* non-JSON proxy errors retain their HTTP status text */
      }
      throw new ApiError(message, res.status)
    }
    const disposition = res.headers.get('Content-Disposition') || ''
    const match = disposition.match(/filename=(?:"([^"]+)"|([^;\s]+))/)
    return { blob: await res.blob(), filename: match?.[1] || match?.[2] || 'rctl-relay-device.deb' }
  } finally {
    cleanup()
    invalidateInFlightGets()
  }
}

function saveDownload(blob: Blob, filename: string) {
  const url = URL.createObjectURL(blob)
  const anchor = document.createElement('a')
  anchor.href = url
  anchor.download = filename
  anchor.style.display = 'none'
  document.body.appendChild(anchor)
  anchor.click()
  anchor.remove()
  window.setTimeout(() => URL.revokeObjectURL(url), 30_000)
}

interface Ok {
  ok: boolean
}

async function respringDevice(id: string): Promise<unknown> {
  const base = `/proxy/devices/${encodeURIComponent(id)}`
  const confirmation = await request<{ token: string }>(`${base}/v1/confirmation`, {
    method: 'POST',
    body: JSON.stringify({ action: 'respring', target: 'SpringBoard' }),
  })
  return request<unknown>(`${base}/v1/respring`, {
    method: 'POST',
    body: JSON.stringify({ token: confirmation.token }),
  })
}

async function setLocalAccess(id: string, enabled: boolean): Promise<LocalAccessStatus> {
  const base = `/proxy/devices/${encodeURIComponent(id)}`
  const target = enabled ? 'lan' : 'relay-only'
  const confirmation = await request<{ token: string }>(`${base}/v1/confirmation`, {
    method: 'POST',
    body: JSON.stringify({ action: 'local_access', target }),
  })
  return request<LocalAccessStatus>(`${base}/v1/local_access`, {
    method: 'POST',
    body: JSON.stringify({ enabled, token: confirmation.token }),
  })
}

const controllerPairingRevokeUrl = (id: string) =>
  `/api/admin/controller-pairings/${encodeURIComponent(id)}/revoke`

export const api = {
  hostUpdates: () => request<HostUpdateStatus>('/api/admin/updates'),
  hostUpdateAction: (action: 'check' | 'install' | 'policy', body?: unknown) =>
    request<HostUpdateStatus>(`/api/admin/updates/${action}`, {
      method: 'POST', body: body === undefined ? undefined : JSON.stringify(body),
    }),
  login: (secret: string) =>
    request<Ok>('/api/admin/login', { method: 'POST', body: JSON.stringify({ secret }) }),
  logout: () => request<Ok>('/api/admin/logout', { method: 'POST' }),

  devices: () => request<DevicesResponse>('/api/admin/devices'),
  deviceInfo: (id: string) =>
    request<DeviceInfo>(`/proxy/devices/${encodeURIComponent(id)}/v1/deviceinfo`),
  diagnostics: (id: string) =>
    request<DiagnosticsResponse>(`/proxy/devices/${encodeURIComponent(id)}/v1/diagnostics`),
  localAccess: (id: string) =>
    request<LocalAccessStatus>(`/proxy/devices/${encodeURIComponent(id)}/v1/local_access`),
  setLocalAccess,
  respringDevice,
  updateDevice: (id: string) =>
    request<{ accepted: boolean; job_id: string }>(`/api/admin/devices/${encodeURIComponent(id)}/update`, {
      method: 'POST',
    }),
  updateStatus: (id: string) =>
    request<UpdateStatus>(`/proxy/devices/${encodeURIComponent(id)}/v1/update_status`),

  status: () => request<RelayStatus>('/api/admin/status'),
  audit: (limit = 100) => request<AuditResponse>(`/api/admin/audit?limit=${limit}`),
  /** Rows older than `beforeId`; a relay without paging ignores it and answers the newest. */
  auditBefore: (beforeId: number, limit: number) =>
    request<AuditResponse>(`/api/admin/audit?before_id=${beforeId}&limit=${limit}`),

  enrollments: () => request<EnrollmentsResponse>('/api/admin/enrollments'),
  createEnrollment: (opts: CreateEnrollmentOptions = {}) =>
    request<Enrollment>('/api/admin/enrollments', {
      method: 'POST',
      body: JSON.stringify(opts),
    }),
  createDevicePackage: async (opts: CreateDevicePackageOptions) => {
    const download = await requestDownload('/api/admin/device-package', opts)
    saveDownload(download.blob, download.filename)
    return download.filename
  },
  revokeEnrollment: (id: string) =>
    request<{ ok: boolean }>(`/api/admin/enrollments/${encodeURIComponent(id)}/revoke`, {
      method: 'POST',
    }),
  deleteEnrollment: (id: string) =>
    request<{ ok: boolean }>(`/api/admin/enrollments/${encodeURIComponent(id)}/delete`, {
      method: 'POST',
    }),
  clearEnrollmentHistory: () =>
    request<Ok & { deleted: number }>('/api/admin/enrollments/clear-history', { method: 'POST' }),
  approveDevice: (id: string) =>
    request<Ok>(`/api/admin/devices/${encodeURIComponent(id)}/approve`, { method: 'POST' }),
  revokeDevice: (id: string) =>
    request<Ok>(`/api/admin/devices/${encodeURIComponent(id)}/revoke`, { method: 'POST' }),
  deleteDevice: (id: string) =>
    request<Ok>(`/api/admin/devices/${encodeURIComponent(id)}/delete`, { method: 'POST' }),

  sessions: () => request<SessionsResponse>('/api/admin/sessions'),
  revokeSession: (id: string) =>
    request<RevokeResult>(`/api/admin/sessions/${encodeURIComponent(id)}/revoke`, {
      method: 'POST',
    }),
  revokeOtherSessions: () =>
    request<RevokeResult>('/api/admin/sessions/revoke-others', { method: 'POST' }),
  revokeAllSessions: () =>
    request<RevokeResult>('/api/admin/sessions/revoke-all', { method: 'POST' }),

  controllers: () => request<ControllersResponse>('/api/admin/controllers'),
  createControllerPairing: (options: { name: string; scopes: ControllerScope[]; ttl_seconds: number }) =>
    request<{ pairing: ControllerPairing }>('/api/admin/controller-pairings', {
      method: 'POST',
      body: JSON.stringify(options),
    }),
  revokeControllerPairing: (id: string) =>
    request<Ok>(controllerPairingRevokeUrl(id), {
      method: 'POST',
    }),
  /** For a keepalive revoke as the page goes away, which cannot use request(). */
  controllerPairingRevokeUrl,
  renameController: (id: string, name: string) =>
    request<Ok & { name: string }>(`/api/admin/controllers/${encodeURIComponent(id)}/rename`, {
      method: 'POST',
      body: JSON.stringify({ name }),
    }),
  revokeController: (id: string) =>
    request<Ok & DisconnectResult>(`/api/admin/controllers/${encodeURIComponent(id)}/revoke`, {
      method: 'POST',
    }),
  updateControllerPermissions: (id: string, scopes: ControllerScope[], expectedRevision: number) =>
    request<Ok & DisconnectResult & { scopes: ControllerScope[]; authorization_revision: number; changed: boolean }>(`/api/admin/controllers/${encodeURIComponent(id)}/permissions`, {
      method: 'POST',
      body: JSON.stringify({ scopes, expected_revision: expectedRevision }),
    }),
  deleteController: (id: string) =>
    request<Ok>(`/api/admin/controllers/${encodeURIComponent(id)}/delete`, {
      method: 'POST',
    }),
  clearControllerHistory: () =>
    request<Ok & { deleted: number }>('/api/admin/controllers/clear-history', { method: 'POST' }),
}

export const controlURL = (id: string): string =>
  `/control/devices/${encodeURIComponent(id)}`

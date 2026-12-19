import { request } from './api'
import type { DisconnectResult } from './disconnect'
import type { GuestPermission } from './guestPermissions.generated'

/*
 * Guest links on the relay (/api/admin/guest-grants). The invitation URL
 * comes back once, from create; the relay keeps only its hash.
 */

export interface GuestGrant {
  id: string
  device_id: string
  device_name: string
  label: string
  permissions: GuestPermission[]
  /** Bumped by every permission change and by revoke. */
  authorization_revision: number
  expires_at: number
  created_at: number
  /** An unopened link stops working at this moment. */
  claim_deadline: number
  status: 'invited' | 'active' | 'expired' | 'ended' | 'revoked'
  /** Guest browsers connected right now. */
  connections: number
  allow_direct: boolean
}

export interface GuestInvitation {
  id: string
  invitation_url: string
  expires_at: number
  claim_deadline: number
}

/**
 * Whether the device confirmed that the guest's session is gone. When it
 * did not answer in time, access is still blocked at the relay and the
 * device's own lease ends it within about 20 seconds.
 */
export interface GuestDisconnectResult extends DisconnectResult {
  ok: boolean
}

export interface NewGuestGrant {
  device_id: string
  label: string
  permissions: GuestPermission[]
  ttl_seconds: number
  allow_direct: boolean
}

const grantPath = (id: string, action: string) =>
  `/api/admin/guest-grants/${encodeURIComponent(id)}/${action}`

export const guestAPI = {
  list: () => request<{ grants: GuestGrant[] }>('/api/admin/guest-grants'),
  create: (body: NewGuestGrant) =>
    request<GuestInvitation>('/api/admin/guest-grants', { method: 'POST', body: JSON.stringify(body) }),
  /**
   * Replaces the permissions if the grant is still at `expectedRevision`;
   * otherwise the relay answers 409 `guest_permissions_changed`.
   */
  permissions: (id: string, permissions: GuestPermission[], expectedRevision: number) =>
    request<GuestDisconnectResult & { changed: boolean; authorization_revision: number }>(grantPath(id, 'permissions'), {
      method: 'POST',
      body: JSON.stringify({ permissions, expected_revision: expectedRevision }),
    }),
  revoke: (id: string) => request<GuestDisconnectResult>(grantPath(id, 'revoke'), { method: 'POST', body: '{}' }),
  revokeAll: () =>
    request<GuestDisconnectResult>('/api/admin/guest-grants/revoke-all', { method: 'POST', body: '{}' }),
  remove: (id: string) => request<{ ok: boolean }>(grantPath(id, 'delete'), { method: 'POST', body: '{}' }),
}

import { useState } from "react"
import { SessionsPanel } from "@/components/SessionsPanel"
import { EmbeddedPanel } from "@/components/legacy/Panel"
import { useAdminData } from "@/lib/admin-data"

/** Admin sessions, shown as a section of Settings. */
export function SessionsSection() {
  const { sessions, audit, revokeSession, revokeOtherSessions } = useAdminData()
  const [busyId, setBusyId] = useState("")
  return (
    <EmbeddedPanel>
      <SessionsPanel
        sessions={sessions}
        busyId={busyId}
        audit={audit}
        onRevoke={async (id) => {
          setBusyId(id)
          try {
            await revokeSession(id)
          } finally {
            setBusyId("")
          }
        }}
        onRevokeOthers={revokeOtherSessions}
      />
    </EmbeddedPanel>
  )
}

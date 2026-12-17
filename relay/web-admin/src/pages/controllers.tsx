import { PageHeader } from "@/components/app/page"
import { ControllersPanel } from "@/components/ControllersPanel"
import { EmbeddedPanel } from "@/components/legacy/Panel"
import { useAdminData } from "@/lib/admin-data"

export function ControllersPage() {
  const { controllers, audit, status, reload, reloadAudit } = useAdminData()
  const active = controllers.filter((c) => c.status === "active")
  const online = active.filter((c) => c.presence === "online").length
  return (
    <div className="flex flex-col">
      <PageHeader title="Controllers" subtitle={`${active.length} authorized · ${online} online`} />
      <EmbeddedPanel>
        <ControllersPanel
          controllers={controllers}
          audit={audit}
          retentionSeconds={status?.history_retention_seconds ?? 0}
          onChanged={() => {
            void reload({ silent: true })
            reloadAudit()
          }}
        />
      </EmbeddedPanel>
    </div>
  )
}

import { PageHeader } from "@/components/app/page"
import { ActivityPanel } from "@/components/ActivityPanel"
import { EmbeddedPanel } from "@/components/legacy/Panel"
import { useAdminData } from "@/lib/admin-data"

export function ActivityPage() {
  const { audit, sessions, controllers } = useAdminData()
  return (
    <div className="flex flex-col">
      <PageHeader title="Activity" subtitle="Who did what on the relay, and when." />
      <EmbeddedPanel>
        <ActivityPanel entries={audit} sessions={sessions} controllers={controllers} />
      </EmbeddedPanel>
    </div>
  )
}

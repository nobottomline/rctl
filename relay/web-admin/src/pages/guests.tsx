import { PageHeader } from "@/components/app/page"
import { GuestAccessPanel } from "@/components/GuestAccessPanel"
import { EmbeddedPanel } from "@/components/legacy/Panel"
import { useAdminData } from "@/lib/admin-data"

export function GuestsPage() {
  const { devices, reload } = useAdminData()
  return (
    <div className="flex flex-col">
      <PageHeader
        title="Guest access"
        subtitle="One-time browser links to a single device, for a limited time."
      />
      <EmbeddedPanel>
        <GuestAccessPanel devices={devices} onChanged={() => void reload({ silent: true })} />
      </EmbeddedPanel>
    </div>
  )
}

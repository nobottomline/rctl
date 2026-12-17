import { PageHeader } from "@/components/app/page"
import { DevicesPanel } from "@/components/DevicesPanel"
import { EmbeddedPanel } from "@/components/legacy/Panel"
import { useDeviceActions } from "@/features/devices/device-actions"
import { useAdminData } from "@/lib/admin-data"

export function DevicesPage() {
  const { devices, loading, audit, status } = useAdminData()
  const { run, busyId } = useDeviceActions()
  const online = devices.filter((d) => d.online).length
  return (
    <div className="flex flex-col">
      <PageHeader
        title="Devices"
        subtitle={`${devices.length} enrolled · ${online} online`}
      />
      <EmbeddedPanel>
        <DevicesPanel
          devices={devices}
          loading={loading}
          busyId={busyId}
          audit={audit}
          updateConfigured={status?.update_configured ?? false}
          updateTargetVersion={status?.update_target_version}
          rootlessUpdateConfigured={status?.rootless_update_configured ?? false}
          rootlessUpdateTargetVersion={status?.rootless_update_target_version}
          onAction={(key, device) => {
            if (key !== "copy" && key !== "details") run(key, device)
          }}
        />
      </EmbeddedPanel>
    </div>
  )
}

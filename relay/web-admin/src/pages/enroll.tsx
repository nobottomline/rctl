import { PageHeader } from "@/components/app/page"
import { EnrollPanel } from "@/components/EnrollPanel"
import { EmbeddedPanel } from "@/components/legacy/Panel"
import { useAdminData } from "@/lib/admin-data"

export function EnrollPage() {
  const { enrollments, status, reload, reloadAudit } = useAdminData()
  return (
    <div className="flex flex-col">
      <PageHeader
        title="Add device"
        subtitle="Create an enrollment token, or a package that enrolls the device by itself."
      />
      <EmbeddedPanel>
        <EnrollPanel
          enrollments={enrollments}
          packageAvailable={status?.device_package_available ?? false}
          packageVersion={status?.device_package_version}
          packages={status?.device_packages}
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

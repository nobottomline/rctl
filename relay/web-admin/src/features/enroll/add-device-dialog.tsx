import { ResponsiveDialog } from "@/components/app/responsive-dialog"
import { EmbeddedPanel } from "@/components/legacy/Panel"
import { EnrollPanel } from "@/components/EnrollPanel"
import { useAdminData } from "@/lib/admin-data"

/*
 * Add device, from the bar, N, the overview's first run or search. A dialog
 * over whatever page is open (a drawer on a phone).
 *
 * Interim: it hosts the older enrollment panel. The Guests + Add device
 * owner replaces the body with the QR + one-time token flow (secret shown
 * once, not dismissible while it shows) and the token list with revoke;
 * keep this component's props.
 */
export function AddDeviceDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { enrollments, status, reload, reloadAudit } = useAdminData()
  return (
    <ResponsiveDialog
      open={open}
      onOpenChange={(next) => !next && onClose()}
      title="Add device"
      description="Create a one-time enrollment token, or a package that enrolls the device by itself."
      className="sm:max-w-2xl"
    >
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
    </ResponsiveDialog>
  )
}

import { Row, Rows } from "@/components/app/settings-rows"
import { ContentSkeleton } from "@/components/app/page"
import { useAdminData } from "@/lib/admin-data"
import { fmtAbs, fmtBytes, fmtDurationLong, fmtUptime } from "@/lib/format"

/** What the relay is running and how it is configured. */
export function RelayStatusSection() {
  const { status } = useAdminData()
  if (!status) return <ContentSkeleton rows={4} />
  const packages = status.device_packages ?? []
  return (
    <div className="flex flex-col gap-6">
      <Rows>
        <Row label="Version" hint={`Built with ${status.go_version}`}>
          <span className="font-figure text-[14px]">{status.version}</span>
        </Row>
        <Row label="Protocol" hint="Devices and controllers must speak the same major version.">
          <span className="font-figure text-[14px]">
            {status.protocol_major}.{status.protocol_minor}
          </span>
        </Row>
        <Row label="Running for" hint={`Since ${fmtAbs(status.started_at)}`}>
          <span className="font-figure text-[14px]">{fmtUptime(status.uptime_seconds)}</span>
        </Row>
        <Row label="Memory" hint={`${status.goroutines} goroutines`}>
          <span className="font-figure text-[14px]">
            {fmtBytes(status.mem_alloc_bytes)} of {fmtBytes(status.mem_sys_bytes)}
          </span>
        </Row>
      </Rows>
      <Rows>
        <Row
          label="Device updates"
          hint={
            status.update_configured || status.rootless_update_configured
              ? "Approved devices can be updated from their menu."
              : "No update catalog is configured, so devices update by hand."
          }
        >
          <div className="flex flex-col items-start gap-0.5 text-[13px] @lg:items-end">
            <span>
              Rootful{" "}
              <span className="font-figure text-text-2">
                {status.update_configured ? status.update_target_version || "custom catalog" : "off"}
              </span>
            </span>
            <span>
              Rootless{" "}
              <span className="font-figure text-text-2">
                {status.rootless_update_configured
                  ? status.rootless_update_target_version || "custom catalog"
                  : "off"}
              </span>
            </span>
          </div>
        </Row>
        <Row
          label="Device packages"
          hint={
            status.device_package_available
              ? "Personalized packages can be built from the public release."
              : "No public package is loaded, so devices enroll with a token."
          }
        >
          <div className="flex flex-wrap gap-1.5">
            {packages.length ? (
              packages.map((p) => (
                <span key={p.architecture} className="rounded-full bg-wash px-2.5 py-1 font-figure text-[12px]">
                  {p.architecture} · {p.version}
                </span>
              ))
            ) : (
              <span className="text-[13px] text-muted-foreground">None</span>
            )}
          </div>
        </Row>
        <Row
          label="History"
          hint="Revoked controllers and used enrollment tokens are cleared after this long."
        >
          <span className="text-[14px]">
            {status.history_retention_seconds
              ? fmtDurationLong(status.history_retention_seconds)
              : "Kept"}
          </span>
        </Row>
      </Rows>
      <div>
        <h3 className="mb-2 text-[12px] font-medium text-muted-foreground">Features</h3>
        <div className="flex flex-wrap gap-1.5">
          {status.features.map((f) => (
            <span key={f} className="rounded-full bg-wash px-2.5 py-1 font-mono text-[11.5px] text-text-2">
              {f}
            </span>
          ))}
        </div>
      </div>
    </div>
  )
}

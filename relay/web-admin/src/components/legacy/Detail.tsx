import type { ComponentType, ReactNode } from 'react'
import type { LucideProps } from 'lucide-react'

// Building blocks of the older detail dialogs. New inspectors use
// DetailSheet, DetailGroup and DetailRow from components/app/detail.

export function DetailSection({ title, action, children }: { title: string; action?: ReactNode; children: ReactNode }) {
  return (
    <section className="rounded-2xl card-surface p-4">
      <div className="mb-3 flex min-h-6 items-center justify-between gap-3">
        <h3 className="text-[12px] font-medium text-muted-foreground">{title}</h3>
        {action}
      </div>
      {children}
    </section>
  )
}

export function DetailField({ icon: Icon, label, value }: { icon?: ComponentType<LucideProps>; label: string; value?: string }) {
  return (
    <div className="min-w-0">
      <div className="flex items-center gap-1.5 text-xs text-muted-foreground">
        {Icon && <Icon className="size-3" />}
        {label}
      </div>
      <div className="mt-0.5 truncate text-[13.5px]" title={value || undefined}>
        {value || '—'}
      </div>
    </div>
  )
}

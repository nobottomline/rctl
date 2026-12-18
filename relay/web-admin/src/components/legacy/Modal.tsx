import type { ReactNode } from 'react'
import { ResponsiveDialog } from '@/components/app/responsive-dialog'
import { DialogFooter } from '@/components/ui/dialog'

// The older panels' dialog, drawn with ResponsiveDialog (a centred glass
// panel on desktop, a bottom drawer on a phone). Use ResponsiveDialog,
// ConfirmDialog or the inspector in new code.

export type ModalProps = {
  open: boolean
  onOpenChange: (open: boolean) => void
  title?: string
  description?: string
  children?: ReactNode
  className?: string
  /** Kept for the older call sites; focus always opens on the first field. */
  autoFocusContent?: boolean
  footer?: ReactNode
}

export function Modal({ open, onOpenChange, title, description, children, className, footer }: ModalProps) {
  // A width the caller asks for applies to the desktop panel.
  const width = className?.split(/\s+/).map((c) => (c.startsWith('max-w-') ? `sm:${c}` : c)).join(' ')
  return (
    <ResponsiveDialog open={open} onOpenChange={onOpenChange} title={title ?? ''} description={description} className={width}>
      {children}
      {footer && <DialogFooter className="block">{footer}</DialogFooter>}
    </ResponsiveDialog>
  )
}

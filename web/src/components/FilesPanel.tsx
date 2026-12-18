import { useEffect, useRef, useState, type ReactNode } from 'react'
import { ChevronRight, Download, File as FileIcon, Folder, RefreshCw, Trash2, Upload } from 'lucide-react'
import { api, apiJSON, destructivePost, downloadFile } from '../lib/rctl'
import { fmtSize, type FileTransfer, type TransferStatus } from '../lib/files'
import { Sheet, ConfirmDialog } from './Sheet'
import { cn } from '../lib/cn'
import { Button } from './ui/button'
import { IconButton } from './ui/icon-button'

// Filesystem browser backed by rctld (root): /v1/ls to list, /v1/rm to delete,
// bounded HTTP streaming for downloads, and the P2P "files" DataChannel for
// uploads. Presented as a Sheet (modal/bottom-sheet), themed.
type Entry = { name: string; dir: boolean; size: number }

const enc = encodeURIComponent
const join = (d: string, n: string) => (d.endsWith('/') ? d : d + '/') + n

export default function FilesPanel({ transfer, onClose }: { transfer: FileTransfer; onClose: () => void }) {
  const [path, setPath] = useState('/')
  const [entries, setEntries] = useState<Entry[] | null>(null)
  const [busy, setBusy] = useState(false)
  const [status, setStatus] = useState<TransferStatus>({ text: '', kind: 'idle' })
  const [loadError, setLoadError] = useState(false)
  const [failedPath, setFailedPath] = useState('/') // the listing Retry should re-request
  const [deleteTarget, setDeleteTarget] = useState<string | null>(null)
  const [deleting, setDeleting] = useState(false)
  const [deleteError, setDeleteError] = useState('')
  const fileInput = useRef<HTMLInputElement>(null)
  const loadSequence = useRef(0)
  // The folder the user last asked for, plus the busy mirror and a pending
  // flag for background refreshes that must not outrun a navigation.
  const viewedRef = useRef('/')
  const busyRef = useRef(false)
  const pendingRefresh = useRef(false)

  // A background refresh (transfer completion, finished delete or upload)
  // must never outrun the user's navigation: while a listing is in flight the
  // request is queued behind it and re-targets the folder being viewed then.
  const refreshInBackground = () => {
    if (busyRef.current) pendingRefresh.current = true
    else void load(viewedRef.current)
  }

  const load = async (dir: string) => {
    const request = ++loadSequence.current
    viewedRef.current = dir
    busyRef.current = true
    setBusy(true)
    const j = await apiJSON<{ path?: string; entries?: Entry[]; error?: string }>(`/v1/ls?path=${enc(dir)}`)
    if (request !== loadSequence.current) return // a newer listing superseded this one
    busyRef.current = false
    setBusy(false)
    // A failed listing used to render as an empty folder; say so and offer a
    // retry of the exact folder that failed (path only advances on success).
    if (!j || j.error) {
      setLoadError(true)
      setFailedPath(dir)
      setEntries([])
    } else {
      setLoadError(false)
      const resolved = j.path || dir
      setPath(resolved)
      setEntries(j.entries || [])
    }
    // A file transfer finished while this listing ran: refresh the folder the
    // user is viewing now, never the one the transfer happened to target.
    if (pendingRefresh.current) {
      pendingRefresh.current = false
      void load(viewedRef.current)
    }
  }

  useEffect(() => {
    transfer.onStatus = setStatus
    transfer.onDone = refreshInBackground
    load('/')
    return () => {
      transfer.onStatus = () => {}
      transfer.onDone = () => {}
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [])

  const download = (e: Entry) => downloadFile(join(path, e.name), e.name)

  const del = async () => {
    if (!deleteTarget) return
    setDeleting(true)
    setDeleteError('')
    try {
      await destructivePost<{ ok?: boolean }>('/v1/rm', 'file_delete', deleteTarget, { path: deleteTarget })
      setDeleteTarget(null)
      refreshInBackground()
    } catch (error) {
      setDeleteError(error instanceof Error ? error.message : 'delete_failed')
    } finally {
      setDeleting(false)
    }
  }

  const onPick = async () => {
    const f = fileInput.current?.files?.[0]
    if (!f) return
    const dest = join(path, f.name)
    if (fileInput.current) fileInput.current.value = ''
    if (await transfer.upload(f, dest)) return // P2P; onDone reloads
    try {
      await api(`/v1/push?path=${enc(dest)}`, { method: 'POST', body: await f.arrayBuffer() })
    } catch {
      /* ignore */
    }
    // The upload target was captured at pick time; refresh whatever folder
    // the user is viewing now.
    refreshInBackground()
  }

  const sorted = entries
    ? [...entries].sort((a, b) => (a.dir !== b.dir ? (a.dir ? -1 : 1) : a.name.localeCompare(b.name)))
    : null

  const toolbar = (
    <div className="flex items-center gap-1.5">
      <Breadcrumb path={path} onNav={load} />
      <IconButton variant="secondary" label="Refresh" onClick={() => load(path)}>
        <RefreshCw className={cn(busy && 'animate-spin')} />
      </IconButton>
      <IconButton variant="secondary" label="Upload" onClick={() => fileInput.current?.click()}>
        <Upload />
      </IconButton>
      <input ref={fileInput} type="file" hidden onChange={onPick} />
    </div>
  )

  return (
    <Sheet title="Files" onClose={onClose} toolbar={toolbar}>
      {status.text && (
        <div
          role="status"
          className={cn(
            'glass-pin sticky top-0 z-10 border-b border-border px-4 py-2 font-figure text-[12px]',
            status.kind === 'err' ? 'text-destructive' : 'text-brand',
          )}
        >
          {status.text}
        </div>
      )}
      {loadError ? (
        <Note>
          <span>Couldn't load the folder.</span>
          <Button variant="secondary" size="sm" onClick={() => load(failedPath)}>Retry</Button>
        </Note>
      ) : sorted === null ? (
        <Note>Loading…</Note>
      ) : sorted.length === 0 ? (
        <Note>This folder is empty</Note>
      ) : (
        <div className="p-1.5">
          {sorted.map((e) => (
            <div key={e.name} className="flex min-h-11 items-center gap-1 rounded-lg pr-1 transition-colors hover:bg-wash">
              <button
                onClick={() => e.dir && load(join(path, e.name))}
                disabled={!e.dir}
                className="flex min-h-11 min-w-0 flex-1 items-center gap-3 rounded-lg pl-2.5 text-left outline-none focus-visible:ring-3 focus-visible:ring-ring/40"
              >
                {e.dir ? (
                  <Folder className="size-[18px] shrink-0 fill-brand/15 text-brand" />
                ) : (
                  <FileIcon className="size-[18px] shrink-0 text-muted-foreground" />
                )}
                <span className={cn('truncate text-[13.5px] text-foreground', e.dir && 'font-medium')}>{e.name}</span>
              </button>
              {!e.dir && <span className="shrink-0 pr-1 font-figure text-[11.5px] text-muted-foreground">{fmtSize(e.size)}</span>}
              {!e.dir && (
                <IconButton label="Download" size="icon-sm" className="text-muted-foreground hover:text-foreground" onClick={() => download(e)}>
                  <Download />
                </IconButton>
              )}
              <IconButton
                label="Delete"
                size="icon-sm"
                className="text-muted-foreground hover:bg-destructive/10 hover:text-destructive"
                onClick={() => {
                  setDeleteError('')
                  setDeleteTarget(join(path, e.name))
                }}
              >
                <Trash2 />
              </IconButton>
            </div>
          ))}
        </div>
      )}
      {deleteTarget && (
        <DeleteDialog
          path={deleteTarget}
          busy={deleting}
          error={deleteError}
          onCancel={() => !deleting && setDeleteTarget(null)}
          onConfirm={del}
        />
      )}
    </Sheet>
  )
}

function DeleteDialog({
  path,
  busy,
  error,
  onCancel,
  onConfirm,
}: {
  path: string
  busy: boolean
  error: string
  onCancel: () => void
  onConfirm: () => void
}) {
  return (
    <ConfirmDialog
      aria-label="Delete confirmation"
      title="Delete this item?"
      icon={<Trash2 />}
      busy={busy}
      error={error}
      confirmLabel="Delete"
      busyLabel="Deleting…"
      onCancel={onCancel}
      onConfirm={onConfirm}
    >
      <p>This permanently removes the selected item from the device.</p>
      <code className="mt-3 block max-h-28 overflow-auto rounded-lg bg-wash px-2.5 py-2 font-figure text-[11.5px] leading-relaxed break-all text-text-2">
        {path}
      </code>
    </ConfirmDialog>
  )
}

function Breadcrumb({ path, onNav }: { path: string; onNav: (p: string) => void }) {
  const parts = path.split('/').filter(Boolean)
  const crumbs = [{ name: '/', full: '/' }, ...parts.map((name, i) => ({ name, full: '/' + parts.slice(0, i + 1).join('/') }))]
  return (
    <nav aria-label="Folder path" className="no-scrollbar flex min-w-0 flex-1 items-center overflow-x-auto">
      {crumbs.map((c, i) => (
        <div key={c.full} className="flex shrink-0 items-center">
          {i > 0 && <ChevronRight className="size-3 shrink-0 text-muted-foreground/70" />}
          <button
            onClick={() => onNav(c.full)}
            aria-current={i === crumbs.length - 1 ? 'location' : undefined}
            className={cn(
              'h-7 rounded-full px-2 text-[12.5px] outline-none transition-colors focus-visible:ring-3 focus-visible:ring-ring/40',
              i === crumbs.length - 1 ? 'font-semibold text-foreground hover:bg-wash' : 'text-muted-foreground hover:bg-wash hover:text-foreground',
            )}
          >
            {c.name}
          </button>
        </div>
      ))}
    </nav>
  )
}

function Note({ children }: { children: ReactNode }) {
  return <div className="flex min-h-40 flex-col items-center justify-center gap-3 px-4 py-8 text-center text-[13px] text-muted-foreground">{children}</div>
}

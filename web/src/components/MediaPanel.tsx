import { useEffect, useMemo, useRef, useState, type ReactNode } from 'react'
import {
  Copy,
  Download,
  Film,
  Image as ImageIcon,
  LoaderCircle,
  MoreVertical,
  Play,
  RefreshCw,
  Search,
  Share2,
  Trash2,
  X,
  type LucideIcon,
} from 'lucide-react'
import { apiJSON, downloadFile, rctlPath } from '../lib/rctl'
import { fmtSize, type FileTransfer } from '../lib/files'
import { cn } from '../lib/cn'
import { toast } from '../lib/toast'
import { Sheet, DialogOverlay, ConfirmDialog } from './Sheet'
import { Button } from './ui/button'
import { IconButton } from './ui/icon-button'
import { Input } from './ui/input'
import { Segmented } from './ui/segmented'
import { menuItem, menuSurface } from './ui/menu'

type Kind = 'all' | 'photo' | 'video'
type Asset = {
  id: string
  name: string
  path: string
  type: 'photo' | 'video'
  size: number
  created: number
  width?: number
  height?: number
  duration?: number
  animated?: boolean
  live?: boolean
  motion_path?: string
  motion_name?: string
  motion_size?: number
  deletable?: boolean
}
type Page = { items: Asset[]; total: number; next: number | null }
type Menu = { asset: Asset; x: number; y: number }

const PAGE_SIZE = 60
const MAX_VIDEO_PREVIEW = 250 * 1024 * 1024
const MAX_ANIMATED_PREVIEW = 50 * 1024 * 1024
const MAX_SHARE_SIZE = 100 * 1024 * 1024

const canCopyImage = () => window.isSecureContext && !!navigator.clipboard?.write && typeof ClipboardItem !== 'undefined'
const canShareFiles = () => window.isSecureContext && typeof navigator.share === 'function'

function fmtDuration(seconds = 0) {
  const value = Math.max(0, Math.round(seconds))
  const hours = Math.floor(value / 3600)
  const minutes = Math.floor((value % 3600) / 60)
  const tail = String(value % 60).padStart(2, '0')
  return hours ? `${hours}:${String(minutes).padStart(2, '0')}:${tail}` : `${minutes}:${tail}`
}

function mediaType(name: string) {
  const ext = name.split('.').pop()?.toLowerCase()
  if (ext === 'gif') return 'image/gif'
  if (ext === 'png') return 'image/png'
  if (ext === 'jpg' || ext === 'jpeg') return 'image/jpeg'
  if (ext === 'heic' || ext === 'heif') return 'image/heic'
  if (ext === 'mp4' || ext === 'm4v') return 'video/mp4'
  if (ext === 'mov') return 'video/quicktime'
  return 'application/octet-stream'
}

async function clipboardPNG(asset: Asset) {
  if (!window.isSecureContext || !navigator.clipboard?.write || typeof ClipboardItem === 'undefined')
    throw new Error('Copy image requires HTTPS. Use Download on a local HTTP connection.')
  const response = await fetch(rctlPath(`/v1/media_preview?id=${encodeURIComponent(asset.id)}`))
  if (!response.ok) throw new Error('Could not load the image preview.')
  const source = await response.blob()
  const url = URL.createObjectURL(source)
  try {
    const image = await new Promise<HTMLImageElement>((resolve, reject) => {
      const element = new Image()
      element.onload = () => resolve(element)
      element.onerror = () => reject(new Error('Could not decode the image preview.'))
      element.src = url
    })
    const canvas = document.createElement('canvas')
    canvas.width = image.naturalWidth
    canvas.height = image.naturalHeight
    const context = canvas.getContext('2d')
    if (!context) throw new Error('Image clipboard is unavailable in this browser.')
    context.drawImage(image, 0, 0)
    const png = await new Promise<Blob>((resolve, reject) =>
      canvas.toBlob((blob) => (blob ? resolve(blob) : reject(new Error('Could not encode the clipboard image.'))), 'image/png'),
    )
    await navigator.clipboard.write([new ClipboardItem({ 'image/png': png })])
  } finally {
    URL.revokeObjectURL(url)
  }
}

export default function MediaPanel({ transfer, onClose }: { transfer: FileTransfer; onClose: () => void }) {
  const [kind, setKind] = useState<Kind>('all')
  const [query, setQuery] = useState('')
  const [items, setItems] = useState<Asset[]>([])
  const [total, setTotal] = useState(0)
  // The cursor belongs to the (kind, query) pair that produced it: a Load
  // more click must never append a page fetched for an older filter onto the
  // current results.
  const [next, setNext] = useState<{ cursor: number; q: string; kind: Kind } | null>(null)
  const [busy, setBusy] = useState(false)
  const [loadError, setLoadError] = useState<{ cursor: number; refresh: boolean } | null>(null)
  const [selected, setSelected] = useState<Asset | null>(null)
  const [generation, setGeneration] = useState(0)
  const [menu, setMenu] = useState<Menu | null>(null)
  // Each confirmation opening gets a sequence number: the same Asset object
  // can be re-confirmed while an earlier delete request is still running, so
  // object identity alone cannot tell the stale completion from the new one.
  const [confirmDelete, setConfirmDelete] = useState<{ asset: Asset; seq: number } | null>(null)
  const [deleting, setDeleting] = useState(false)
  const requestSequence = useRef(0)
  const confirmSequence = useRef(0)
  const loadRef = useRef<(cursor?: number, refresh?: boolean) => Promise<void>>(async () => {})
  useEffect(() => { loadRef.current = load })

  // One note at a time: a newer message replaces the one on screen.
  const notify = (message: string) => toast(message, { id: 'media-note', duration: 2400 })
  const clearNote = () => toast.dismiss('media-note')

  const download = (asset: Asset) => {
    setMenu(null)
    downloadFile(asset.path, asset.name)
  }

  const copy = async (asset: Asset) => {
    setMenu(null)
    try {
      await clipboardPNG(asset)
      notify('Image copied')
    } catch (error) {
      notify(error instanceof Error ? error.message : 'Could not copy the image.')
    }
  }

  const share = async (asset: Asset) => {
    setMenu(null)
    if (!navigator.share) {
      notify('Sharing is unavailable in this browser.')
      return
    }
    if (asset.size > MAX_SHARE_SIZE) {
      notify(`Use Download for files larger than ${fmtSize(MAX_SHARE_SIZE)}.`)
      return
    }
    try {
      notify(`Preparing ${asset.name}…`)
      const source = await transfer.fetch(asset.path)
      const file = new File([source], asset.name, { type: mediaType(asset.name) })
      if (navigator.canShare && !navigator.canShare({ files: [file] }))
        throw new Error('This browser cannot share the original file type.')
      await navigator.share({ files: [file], title: asset.name })
      clearNote()
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') clearNote()
      else notify(error instanceof Error ? error.message : 'Could not share the original.')
    }
  }

  const openMenu = (asset: Asset, x: number, y: number) => setMenu({ asset, x, y })

  const askDelete = (asset: Asset) => {
    setMenu(null)
    if (asset.deletable) setConfirmDelete({ asset, seq: ++confirmSequence.current })
  }

  const remove = async () => {
    if (!confirmDelete || deleting) return
    const target = confirmDelete
    setDeleting(true)
    const id = encodeURIComponent(target.asset.id)
    const request = { method: 'POST', headers: { 'Content-Type': 'application/json' } }
    const authorization = await apiJSON<{ token: string }>(`/v1/media_delete_token?id=${id}`, {
      ...request,
      body: '{}',
    })
    const result = authorization?.token
      ? await apiJSON<{ ok: boolean }>(`/v1/media_delete?id=${id}`, {
          ...request,
          body: JSON.stringify({ token: authorization.token }),
        })
      : null
    setDeleting(false)
    if (!result?.ok) {
      notify('The item could not be moved to Recently Deleted.')
      return
    }
    const removedID = target.asset.id
    // Only dismiss the confirmation this request started for; a newer one —
    // even for the same asset object — carries a new sequence and stays open.
    setConfirmDelete((current) => current?.seq === target.seq ? null : current)
    // Functional update: the user may have opened a different preview while
    // the delete request ran.
    setSelected((current) => current?.id === removedID ? null : current)
    notify('Moved to Recently Deleted')
    // The latest loader: an old closure would refresh with a stale filter.
    await loadRef.current(0, true)
  }

  const load = async (cursor = 0, refresh = false) => {
    const request = ++requestSequence.current
    setBusy(true)
    setLoadError(null)
    const params = new URLSearchParams({ type: kind, cursor: String(cursor), limit: String(PAGE_SIZE) })
    if (query.trim()) params.set('q', query.trim())
    if (refresh) params.set('refresh', '1')
    const page = await apiJSON<Page>(`/v1/media?${params}`)
    if (request !== requestSequence.current) return
    if (page) {
      setLoadError(null)
      setItems((old) => (cursor ? [...old, ...page.items] : page.items))
      setTotal(page.total)
      setNext(page.next == null ? null : { cursor: page.next, q: query.trim(), kind })
      if (refresh) setGeneration((v) => v + 1)
    } else {
      setLoadError({ cursor, refresh })
      if (!cursor && !refresh) {
        setItems([])
        setTotal(0)
        setNext(null)
      }
    }
    setBusy(false)
  }

  useEffect(() => {
    const timer = window.setTimeout(() => load(0), query ? 250 : 0)
    return () => {
      clearTimeout(timer)
      requestSequence.current += 1
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [kind, query])

  const title = kind === 'all' ? 'Media' : kind === 'photo' ? 'Photos' : 'Videos'
  const emptyLabel = kind === 'photo' ? 'No photos found' : kind === 'video' ? 'No videos found' : 'No media found'

  const toolbar = (
    <div className="flex flex-wrap items-center gap-2">
      <Segmented<Kind>
        label="Show"
        value={kind}
        onChange={setKind}
        className="shrink-0"
        options={[{ value: 'all', label: 'All' }, { value: 'photo', label: 'Photos' }, { value: 'video', label: 'Videos' }]}
      />
      <div className="relative min-w-0 flex-1 basis-40">
        <Search className="pointer-events-none absolute top-1/2 left-2.5 size-3.5 -translate-y-1/2 text-muted-foreground" />
        <Input
          value={query}
          onChange={(event) => setQuery(event.target.value)}
          placeholder="Search"
          aria-label="Search media"
          className="h-8 rounded-full pl-8"
        />
      </div>
      <IconButton variant="secondary" label="Refresh library" onClick={() => load(0, true)}>
        <RefreshCw className={cn(busy && 'animate-spin')} />
      </IconButton>
    </div>
  )

  return (
    <>
      <Sheet title={<span>{title} <span className="ml-1 font-figure text-[12px] font-normal text-muted-foreground">{total}</span></span>} onClose={onClose} toolbar={toolbar}>
        {loadError && items.length > 0 && (
          <div role="alert" className="glass-pin sticky top-0 z-10 flex items-center justify-between gap-2 border-b border-border px-4 py-2 text-[12.5px] text-muted-foreground">
            <span>Couldn't load media.</span>
            <Button variant="secondary" size="xs" onClick={() => load(loadError.cursor, loadError.refresh)}>Retry</Button>
          </div>
        )}
        {busy && items.length === 0 ? (
          <Empty><LoaderCircle className="size-5 animate-spin" />Loading library</Empty>
        ) : loadError && items.length === 0 ? (
          <Empty>
            <ImageIcon className="size-5" />
            <span>Couldn't load media.</span>
            <Button variant="secondary" size="sm" onClick={() => load(loadError.cursor, loadError.refresh)}>Retry</Button>
          </Empty>
        ) : items.length === 0 ? (
          <Empty><ImageIcon className="size-5" />{emptyLabel}</Empty>
        ) : (
          <div className="grid grid-cols-3 gap-0.5 p-0.5 @lg:grid-cols-4 @xl:grid-cols-5 @3xl:grid-cols-6">
            {items.map((asset) => (
              <div
                key={asset.id}
                className="group relative aspect-square min-w-0 overflow-hidden rounded-[4px] bg-wash"
                onContextMenu={(event) => {
                  event.preventDefault()
                  openMenu(asset, event.clientX, event.clientY)
                }}
              >
                <button
                  onClick={() => setSelected(asset)}
                  className="absolute inset-0 size-full text-left"
                  aria-label={`Open ${asset.name}`}
                >
                  <MediaThumbnail
                    key={`${asset.id}:${generation}`}
                    src={rctlPath(`/v1/media_thumb?id=${encodeURIComponent(asset.id)}&v=${generation}`)}
                    video={asset.type === 'video'}
                    className="size-full object-cover transition-opacity duration-150 group-active:opacity-80"
                  />
                </button>
                <button
                  onClick={(event) => {
                    event.stopPropagation()
                    const rect = event.currentTarget.getBoundingClientRect()
                    openMenu(asset, rect.right, rect.bottom + 4)
                  }}
                  aria-label={`Actions for ${asset.name}`}
                  title="Actions"
                  className="stage-pin absolute top-1 right-1 z-10 grid size-7 place-items-center rounded-full opacity-100 transition-opacity pointer-fine:opacity-0 pointer-fine:group-hover:opacity-100 pointer-fine:focus-visible:opacity-100"
                >
                  <MoreVertical className="size-4" />
                </button>
                {asset.live && (
                  <span className="stage-pin pointer-events-none absolute bottom-1 left-1 rounded-full px-1.5 py-0.5 text-[10px] font-semibold tracking-wide">
                    LIVE
                  </span>
                )}
                {asset.type === 'video' && (
                  <span className="stage-pin pointer-events-none absolute right-1 bottom-1 flex h-5 items-center gap-1 rounded-full px-1.5 font-figure text-[10px]">
                    <Play className="size-2.5 fill-current" />
                    {asset.duration && asset.duration > 0 ? fmtDuration(asset.duration) : 'Video'}
                  </span>
                )}
              </div>
            ))}
          </div>
        )}
        {next !== null && (
          <div className="flex justify-center p-3">
            <Button
              variant="secondary"
              // A pending search debounce or kind switch keeps its old
              // cursor; the click must not fetch the old cursor under new
              // filters.
              disabled={busy || next.q !== query.trim() || next.kind !== kind}
              onClick={() => load(next.cursor)}
            >
              {busy ? 'Loading…' : `Load more · ${items.length} of ${total}`}
            </Button>
          </div>
        )}
      </Sheet>
      {menu && (
        <MediaMenu
          menu={menu}
          onClose={() => setMenu(null)}
          onDownload={download}
          onCopy={copy}
          onShare={share}
          onDelete={askDelete}
        />
      )}
      {selected && (
        <MediaViewer
          asset={selected}
          transfer={transfer}
          onClose={() => setSelected(null)}
          onDownload={download}
          onCopy={copy}
          onShare={share}
          onDelete={askDelete}
        />
      )}
      {confirmDelete && (
        <ConfirmMediaDelete
          asset={confirmDelete.asset}
          busy={deleting}
          onCancel={() => !deleting && setConfirmDelete(null)}
          onConfirm={remove}
        />
      )}
    </>
  )
}

function MediaThumbnail({ src, video, className }: { src: string; video: boolean; className: string }) {
  const [failed, setFailed] = useState(false)
  if (failed) {
    const Icon = video ? Film : ImageIcon
    return <span className="grid size-full place-items-center text-muted-foreground" title="Preview unavailable"><Icon className="size-7" /></span>
  }
  return <img src={src} alt="" loading="lazy" className={className} onError={() => setFailed(true)} />
}

function MediaMenu({
  menu,
  onClose,
  onDownload,
  onCopy,
  onShare,
  onDelete,
}: {
  menu: Menu
  onClose: () => void
  onDownload: (asset: Asset) => void
  onCopy: (asset: Asset) => void
  onShare: (asset: Asset) => void
  onDelete: (asset: Asset) => void
}) {
  const width = 216
  const left = Math.max(8, Math.min(menu.x - width, window.innerWidth - width - 8))
  const top = Math.max(8, Math.min(menu.y, window.innerHeight - 172))
  return (
    <DialogOverlay onClose={onClose} aria-label="Actions">
      <button tabIndex={-1} className="fixed inset-0 z-[55] cursor-default bg-transparent" aria-label="Close actions" onClick={onClose} />
      <div
        className={cn(menuSurface, 'animate-pop fixed z-[56] w-[13.5rem]')}
        style={{ left, top }}
      >
        <MediaMenuItem icon={Download} label="Download original" onClick={() => onDownload(menu.asset)} />
        {menu.asset.type === 'photo' && canCopyImage() && <MediaMenuItem icon={Copy} label="Copy image" onClick={() => onCopy(menu.asset)} />}
        {canShareFiles() && <MediaMenuItem icon={Share2} label="Share…" onClick={() => onShare(menu.asset)} />}
        {menu.asset.deletable && (
          <MediaMenuItem icon={Trash2} label="Delete…" danger onClick={() => onDelete(menu.asset)} />
        )}
      </div>
    </DialogOverlay>
  )
}

function MediaMenuItem({
  icon: Icon,
  label,
  onClick,
  danger = false,
}: {
  icon: LucideIcon
  label: string
  onClick: () => void
  danger?: boolean
}) {
  return (
    <button
      onClick={onClick}
      className={cn(menuItem, danger && 'text-destructive hover:bg-destructive/10 focus-visible:bg-destructive/10')}
    >
      <Icon />
      {label}
    </button>
  )
}

function MediaViewer({
  asset,
  transfer,
  onClose,
  onDownload,
  onCopy,
  onShare,
  onDelete,
}: {
  asset: Asset
  transfer: FileTransfer
  onClose: () => void
  onDownload: (asset: Asset) => void
  onCopy: (asset: Asset) => void
  onShare: (asset: Asset) => void
  onDelete: (asset: Asset) => void
}) {
  const [loaded, setLoaded] = useState<{ url: string; kind: 'image' | 'video' } | null>(null)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const date = useMemo(() => new Date(asset.created * 1000), [asset.created])
  const previewTooLarge = asset.type === 'video' && asset.size > MAX_VIDEO_PREVIEW
  const animationTooLarge = asset.animated && asset.size > MAX_ANIMATED_PREVIEW

  const loadResource = async (path: string, name: string, kind: 'image' | 'video') => {
    if (busy || loaded) return
    setBusy(true)
    setError('')
    try {
      const source = await transfer.fetch(path)
      const blob = new Blob([source], { type: mediaType(name) })
      setLoaded({ url: URL.createObjectURL(blob), kind })
    } catch {
      setError('The P2P file channel is unavailable or busy.')
    } finally {
      setBusy(false)
    }
  }

  useEffect(() => () => { if (loaded) URL.revokeObjectURL(loaded.url) }, [loaded])

  const preview = rctlPath(`/v1/media_preview?id=${encodeURIComponent(asset.id)}`)
  const thumb = rctlPath(`/v1/media_thumb?id=${encodeURIComponent(asset.id)}`)
  const playableLabel = asset.live ? 'Play Live Photo' : asset.animated ? 'Play GIF' : 'Play'
  const playableSize = asset.live ? asset.motion_size ?? 0 : asset.size
  const cannotLoad = previewTooLarge || animationTooLarge || (asset.live && playableSize > MAX_VIDEO_PREVIEW)

  return (
    <DialogOverlay onClose={onClose} className="fixed inset-0 z-50 flex flex-col bg-black text-white" aria-label={`Preview of ${asset.name}`}>
      <header className="flex h-13 shrink-0 items-center gap-1.5 border-b border-white/8 bg-[rgb(14_14_16)] pr-2.5 pl-4">
        <div className="min-w-0 flex-1">
          <div className="truncate text-[13.5px] font-medium">{asset.name}</div>
          <div className="truncate font-figure text-[10.5px] text-white/50">
            {date.toLocaleString()} · {fmtSize(asset.size)}{asset.live ? ' · Live Photo' : asset.animated ? ' · GIF' : ''}
          </div>
        </div>
        {asset.type === 'photo' && canCopyImage() && (
          <button onClick={() => onCopy(asset)} title="Copy image" aria-label="Copy image" className="grid size-8 place-items-center rounded-full text-white/80 outline-none transition-colors hover:bg-white/12 hover:text-white focus-visible:ring-2 focus-visible:ring-white/50 active:bg-white/20">
            <Copy className="size-4" />
          </button>
        )}
        {canShareFiles() && <button onClick={() => onShare(asset)} title="Share original" aria-label="Share original" className="grid size-8 place-items-center rounded-full text-white/80 outline-none transition-colors hover:bg-white/12 hover:text-white focus-visible:ring-2 focus-visible:ring-white/50 active:bg-white/20">
          <Share2 className="size-4" />
        </button>}
        <button onClick={() => onDownload(asset)} title="Download original" aria-label="Download original" className="grid size-8 place-items-center rounded-full text-white/80 outline-none transition-colors hover:bg-white/12 hover:text-white focus-visible:ring-2 focus-visible:ring-white/50 active:bg-white/20">
          <Download className="size-4" />
        </button>
        {asset.deletable && (
          <button onClick={() => onDelete(asset)} title="Delete" aria-label="Delete" className="grid size-8 place-items-center rounded-full text-[#ff8a80] outline-none transition-colors hover:bg-[#ff8a80]/15 focus-visible:ring-2 focus-visible:ring-white/50">
            <Trash2 className="size-4" />
          </button>
        )}
        <button onClick={onClose} aria-label="Close preview" className="grid size-8 place-items-center rounded-full text-white/80 outline-none transition-colors hover:bg-white/12 hover:text-white focus-visible:ring-2 focus-visible:ring-white/50 active:bg-white/20">
          <X className="size-4" />
        </button>
      </header>
      <div className="relative flex min-h-0 flex-1 items-center justify-center overflow-hidden bg-black">
        {loaded?.kind === 'image' && <img src={loaded.url} alt={asset.name} className="max-h-full max-w-full object-contain" />}
        {loaded?.kind === 'video' && (
          <video
            src={loaded.url}
            controls
            autoPlay
            playsInline
            className="max-h-full max-w-full"
            onError={() => setError('This browser cannot decode the original video codec. Download the original to keep it intact.')}
          />
        )}
        {!loaded && asset.type === 'photo' && (
          <img src={preview} alt={asset.name} className="max-h-full max-w-full object-contain" />
        )}
        {!loaded && asset.type === 'video' && (
          <MediaThumbnail key={asset.id} src={thumb} video className="size-full object-contain opacity-55" />
        )}
        {!loaded && (asset.type === 'video' || asset.animated || asset.live) && (
          <div className="absolute inset-0 grid place-items-center bg-black/25">
            {cannotLoad ? (
              <div className="stage-pin max-w-sm rounded-2xl px-4 py-3 text-center text-[12.5px] text-white/80">
                Download the {fmtSize(playableSize)} original to view it without exhausting browser memory.
              </div>
            ) : (
              <button
                onClick={() => {
                  if (asset.live && asset.motion_path)
                    loadResource(asset.motion_path, asset.motion_name || 'live.mov', 'video')
                  else loadResource(asset.path, asset.name, asset.animated ? 'image' : 'video')
                }}
                disabled={busy}
                className="flex h-10 items-center gap-2 rounded-full bg-white px-5 text-[13.5px] font-semibold text-black shadow-[0_8px_24px_-8px_rgb(0_0_0/0.6)] outline-none transition-[scale,opacity] focus-visible:ring-3 focus-visible:ring-white/50 active:scale-[0.97] disabled:opacity-60"
              >
                {busy ? <LoaderCircle className="size-4 animate-spin" /> : asset.animated ? <ImageIcon className="size-4" /> : <Film className="size-4" />}
                {busy ? 'Loading original…' : `${playableLabel} · ${fmtSize(playableSize)}`}
              </button>
            )}
          </div>
        )}
        {error && <div role="alert" className="stage-pin absolute bottom-5 mx-4 max-w-md rounded-2xl px-3.5 py-2.5 text-center text-[12.5px] text-[#ff8a80]">{error}</div>}
      </div>
    </DialogOverlay>
  )
}

function ConfirmMediaDelete({
  asset,
  busy,
  onCancel,
  onConfirm,
}: {
  asset: Asset
  busy: boolean
  onCancel: () => void
  onConfirm: () => void
}) {
  return (
    <ConfirmDialog
      aria-label="Delete confirmation"
      className="z-[65]"
      title={`Delete ${asset.name}?`}
      icon={<Trash2 />}
      busy={busy}
      confirmLabel="Delete"
      busyLabel="Deleting…"
      onCancel={onCancel}
      onConfirm={onConfirm}
    >
      This moves the {asset.live ? 'Live Photo and its motion resource' : asset.type === 'video' ? 'video' : 'photo'} to Recently Deleted on the device. It can be recovered there until Photos removes it permanently.
    </ConfirmDialog>
  )
}

function Empty({ children }: { children: ReactNode }) {
  return <div className="flex min-h-56 flex-col items-center justify-center gap-3 text-[13px] text-muted-foreground">{children}</div>
}

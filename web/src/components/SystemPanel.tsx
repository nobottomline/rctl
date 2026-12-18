import { useEffect, useMemo, useRef, useState, type ComponentType, type ReactNode } from 'react'
import {
  ChevronRight,
  Copy,
  Download,
  ExternalLink,
  FileText,
  Globe,
  Library,
  MoreVertical,
  Package,
  Power,
  Puzzle,
  RotateCw,
  Search,
  Trash2,
  TriangleAlert,
  type LucideProps,
} from 'lucide-react'
import { apiJSON, destructivePost, downloadFile } from '../lib/rctl'
import { Sheet, DialogOverlay, ConfirmDialog } from './Sheet'
import { cn } from '../lib/cn'
import { toast } from '../lib/toast'
import { OptionMenu } from './OptionMenu'
import { Badge } from './ui/badge'
import { Button } from './ui/button'
import { IconButton } from './ui/icon-button'
import { Input } from './ui/input'
import { menuItem, menuSurface } from './ui/menu'
import { Tabs, TabsList, TabsTrigger } from './ui/tabs'

// System Inspector + manager: browse dpkg packages, MobileSubstrate tweaks (with
// the bundles/processes they hook), and the dylibs mapped into rctld -- and act on
// them. A per-row ⋯ menu can toggle a tweak on/off, download a dylib, copy paths,
// uninstall the owning package (dpkg -r, behind a confirm) and list a package's
// files. Tweak toggles and removals take effect on the next respring, offered via
// a banner. Reads are pure; writes are explicit and confirmed.

type Tab = 'packages' | 'tweaks' | 'dylibs'
type PkgMode = 'user' | 'expert' | 'recent'
type DylibFilter = 'all' | 'injected' | 'system'
type Pkg = {
  id: string
  name: string
  version: string
  section: string
  author: string
  desc: string
  size: number
  role: string
  home: string
  depiction: string
  icon: string
  installed: number
}
// Richer per-package metadata pulled on demand from the repo (apt) lists.
type PkgMeta = {
  depiction?: string
  icon?: string
  home?: string
  desc?: string
  author?: string
  maintainer?: string
  section?: string
  version?: string
}
type Tweak = {
  name: string
  path: string
  bundles: string[]
  executables: string[]
  size: number
  present: boolean
  enabled: boolean
}
type Dylib = { name: string; path: string; size: number; injected: boolean }
type Item = Pkg | Tweak | Dylib
type Menu = { key: string; x: number; y: number; item: Item }

const enc = encodeURIComponent

const TABS: { id: Tab; label: string; icon: ComponentType<LucideProps> }[] = [
  { id: 'packages', label: 'Packages', icon: Package },
  { id: 'tweaks', label: 'Tweaks', icon: Puzzle },
  { id: 'dylibs', label: 'Dylibs', icon: Library },
]

function fmtSize(b: number) {
  if (!b) return ''
  if (b < 1024) return `${b} B`
  if (b < 1048576) return `${Math.round(b / 1024)} KB`
  return `${(b / 1048576).toFixed(1)} MB`
}

function baseName(p: string) {
  return p.split('/').pop() || p
}

// Keep only http(s) URLs from untrusted repo metadata. Icons that are file://
// paths can't render; and a Depiction/Homepage of `javascript:`/`data:` would, if
// rendered as a link href, run code in this privileged control page when clicked.
function httpUrl(s?: string): string {
  return s && /^https?:\/\//i.test(s) ? s : ''
}
function hostOf(url?: string): string {
  if (!url) return ''
  try {
    return new URL(url).hostname.replace(/^www\./, '')
  } catch {
    return ''
  }
}
// "Name <mail@example>" → "Name": the name is what precedes the address.
function cleanAuthor(s?: string): string {
  const text = s || ''
  const at = text.indexOf('<')
  return (at >= 0 ? text.slice(0, at) : text).trim()
}
function fmtDate(unix: number): string {
  if (!unix) return ''
  try {
    return new Date(unix * 1000).toLocaleDateString(undefined, { year: 'numeric', month: 'short', day: 'numeric' })
  } catch {
    return ''
  }
}

// Clipboard over plain HTTP isn't a secure context, so navigator.clipboard may be
// absent -- fall back to a hidden textarea + execCommand.
function copyText(s: string) {
  if (navigator.clipboard?.writeText) {
    navigator.clipboard.writeText(s).catch(() => fallbackCopy(s))
    return
  }
  fallbackCopy(s)
}
function fallbackCopy(s: string) {
  const ta = document.createElement('textarea')
  ta.value = s
  ta.style.cssText = 'position:fixed;opacity:0'
  document.body.appendChild(ta)
  ta.focus()
  ta.select()
  try {
    document.execCommand('copy')
  } catch {
    /* ignore */
  }
  ta.remove()
}

export default function SystemPanel({ onClose }: { onClose: () => void }) {
  const [tab, setTab] = useState<Tab>('packages')
  const [q, setQ] = useState('')
  const [expanded, setExpanded] = useState<string | null>(null)
  // Per-tab busy: tabs load in parallel; a shared flag would end the
  // spinner when only one of the requests settles.
  const [busy, setBusy] = useState<Record<Tab, boolean>>({ packages: false, tweaks: false, dylibs: false })
  const [loadErrors, setLoadErrors] = useState<Record<Tab, boolean>>({ packages: false, tweaks: false, dylibs: false })
  // Per-tab sequence: tabs load in parallel after an uninstall, and a shared
  // counter would let the second call invalidate the first's response.
  const loadSequence = useRef<Record<Tab, number>>({ packages: 0, tweaks: 0, dylibs: 0 })
  const [pkgs, setPkgs] = useState<Pkg[] | null>(null)
  const [tweaks, setTweaks] = useState<Tweak[] | null>(null)
  const [dylibs, setDylibs] = useState<Dylib[] | null>(null)

  const [menu, setMenu] = useState<Menu | null>(null)
  const [confirm, setConfirm] = useState<{ id: string; name: string } | null>(null)
  const [removing, setRemoving] = useState(false)
  const [needRespring, setNeedRespring] = useState(false)
  const [filesFor, setFilesFor] = useState<{ id: string; name: string } | null>(null)
  // Status notes are toasts; one at a time, a newer one replaces the last.
  const setNote = (message: string | null, duration?: number) =>
    message ? toast(message, { id: 'system-note', duration: duration ?? Infinity }) : toast.dismiss('system-note')
  // A pending note ("Finding owning package…") leaves with the panel.
  useEffect(() => () => { toast.dismiss('system-note') }, [])
  const [pkgMode, setPkgMode] = useState<PkgMode>('user')
  const [dylibFilter, setDylibFilter] = useState<DylibFilter>('all')
  const [meta, setMeta] = useState<Record<string, PkgMeta>>({})

  const load = async (t: Tab, force = false) => {
    if (!force && ((t === 'packages' && pkgs) || (t === 'tweaks' && tweaks) || (t === 'dylibs' && dylibs))) return
    const request = ++loadSequence.current[t]
    setBusy((prev) => ({ ...prev, [t]: true }))
    // A failed fetch used to render as an empty list; track the failure on
    // its own tab so a slow success from another tab cannot mask it, and a
    // force-refresh failure stays visible above a cached list. A stale
    // response (an older request finishing late) never overrides newer state.
    const apply = (error: boolean) => {
      if (request !== loadSequence.current[t]) return
      setLoadErrors((prev) => ({ ...prev, [t]: error }))
      setBusy((prev) => ({ ...prev, [t]: false }))
    }
    if (t === 'packages') {
      const j = await apiJSON<{ packages: Pkg[] }>('/v1/packages')
      if (j && request === loadSequence.current[t]) setPkgs(j.packages ?? [])
      apply(!j)
    } else if (t === 'tweaks') {
      const j = await apiJSON<{ tweaks: Tweak[] }>('/v1/tweaks')
      if (j && request === loadSequence.current[t]) setTweaks(j.tweaks ?? [])
      apply(!j)
    } else {
      const j = await apiJSON<{ dylibs: Dylib[] }>('/v1/dylibs')
      if (j && request === loadSequence.current[t]) setDylibs(j.dylibs ?? [])
      apply(!j)
    }
  }

  useEffect(() => {
    load(tab)
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [tab])

  const data = tab === 'packages' ? pkgs : tab === 'tweaks' ? tweaks : dylibs
  const counts = { packages: pkgs?.length, tweaks: tweaks?.length, dylibs: dylibs?.length }

  const filtered = useMemo(() => {
    if (!data) return null
    let list = data as Item[]
    const needle = q.trim().toLowerCase()
    if (needle) list = list.filter((it) => haystack(tab, it).includes(needle))
    if (tab === 'packages') {
      // User hides the infrastructure dpkg tags Cydia hides; Recent sorts by install date.
      if (pkgMode === 'user') list = (list as Pkg[]).filter((p) => !['cydia', 'developer', 'hacker'].includes(p.role))
      else if (pkgMode === 'recent') list = [...(list as Pkg[])].sort((a, b) => (b.installed || 0) - (a.installed || 0))
    } else if (tab === 'dylibs') {
      if (dylibFilter === 'injected') list = (list as Dylib[]).filter((d) => d.injected)
      else if (dylibFilter === 'system') list = (list as Dylib[]).filter((d) => !d.injected)
    }
    return list
  }, [data, q, tab, pkgMode, dylibFilter])

  // Lazily pull rich repo metadata when a package row opens (cached per id).
  useEffect(() => {
    if (tab !== 'packages' || !expanded?.startsWith('p:')) return
    const id = expanded.slice(2)
    if (meta[id]) return
    apiJSON<PkgMeta>(`/v1/pkg_meta?id=${enc(id)}`).then((j) => {
      if (j) setMeta((prev) => ({ ...prev, [id]: j }))
    })
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [expanded, tab])

  // ---- actions ----
  const toggleTweak = async (t: Tweak) => {
    setMenu(null)
    await destructivePost('/v1/tweak_toggle', 'tweak_toggle', t.path, {
      path: t.path,
      enabled: !t.enabled,
    }).catch((error) => setNote(error instanceof Error ? error.message : 'Could not change tweak state', 8000))
    await load('tweaks', true)
    setNeedRespring(true)
  }
  const download = (path: string) => {
    setMenu(null)
    const name = baseName(path).trim() || 'file'
    downloadFile(path, name)
  }
  const copy = (text: string) => {
    setMenu(null)
    copyText(text)
    setNote('Copied', 1500)
  }
  const ownerSequence = useRef(0)
  const askUninstallTweak = async (t: Tweak) => {
    setMenu(null)
    const request = ++ownerSequence.current
    setNote('Finding owning package…')
    const j = await apiJSON<{ package: string }>(`/v1/owner?path=${enc(t.path)}`)
    if (request !== ownerSequence.current) return // a newer lookup superseded this one
    setNote(null)
    // Never replace an already-open confirmation (e.g. one opened from the
    // package list while this lookup was running).
    if (j?.package) setConfirm((current) => current ?? { id: j.package, name: j.package })
    else setNote(`No package owns ${t.name.trim()}`, 4000)
  }
  const doUninstall = async () => {
    if (!confirm) return
    setRemoving(true)
    let j: { ok: boolean; output: string } | null = null
    try {
      j = await destructivePost('/v1/pkg_remove', 'package_remove', confirm.id, { id: confirm.id })
    } catch (error) {
      j = { ok: false, output: error instanceof Error ? error.message : 'Package removal rejected' }
    }
    setRemoving(false)
    const target = confirm
    // Only dismiss the confirmation this request started for.
    setConfirm((current) => current === target ? null : current)
    await Promise.all([load('packages', true), load('tweaks', true)])
    if (j && !j.ok) setNote(j.output?.trim() || `Could not remove ${target.name}`, 8000)
    else setNeedRespring(true)
  }
  const doRespring = async () => {
    setNeedRespring(false)
    setNote('Respringing…')
    await destructivePost('/v1/respring', 'respring', 'SpringBoard').catch((error) =>
      setNote(error instanceof Error ? error.message : 'Respring rejected'),
    )
    window.setTimeout(() => setNote(null), 3000)
  }

  const openMenu = (e: React.MouseEvent, key: string, item: Item) => {
    e.stopPropagation()
    const r = (e.currentTarget as HTMLElement).getBoundingClientRect()
    setMenu({ key, x: r.right, y: r.bottom + 4, item })
  }

  const toolbar = (
    <div className="space-y-2">
      <Tabs
        value={tab}
        onValueChange={(next) => {
          setTab(next as Tab)
          setExpanded(null)
          setQ('')
        }}
      >
        <TabsList>
          {TABS.map((t) => (
            <TabsTrigger key={t.id} value={t.id}>
              <t.icon />
              {t.label}
              {counts[t.id] != null && <span className="font-figure text-[11px] text-muted-foreground">{counts[t.id]}</span>}
            </TabsTrigger>
          ))}
        </TabsList>
      </Tabs>
      <div className="flex items-center gap-2">
        <div className="relative min-w-0 flex-1">
          <Search className="pointer-events-none absolute top-1/2 left-2.5 size-3.5 -translate-y-1/2 text-muted-foreground" />
          <Input
            value={q}
            onChange={(e) => {
              setQ(e.target.value)
              setExpanded(null)
            }}
            placeholder={`Search ${tab}…`}
            aria-label={`Search ${tab}`}
            className="rounded-full pl-8"
          />
        </div>
        {tab === 'packages' && (
          <OptionMenu
            label="Package filter"
            className="w-auto shrink-0 rounded-full"
            value={pkgMode}
            onChange={(v) => {
              setPkgMode(v as PkgMode)
              setExpanded(null)
            }}
            options={[
              ['user', 'User'],
              ['expert', 'Expert'],
              ['recent', 'Recent'],
            ]}
          />
        )}
        {tab === 'dylibs' && (
          <OptionMenu
            label="Library filter"
            className="w-auto shrink-0 rounded-full"
            value={dylibFilter}
            onChange={(v) => {
              setDylibFilter(v as DylibFilter)
              setExpanded(null)
            }}
            options={[
              ['all', 'All'],
              ['injected', 'Injected'],
              ['system', 'System'],
            ]}
          />
        )}
        <IconButton variant="secondary" size="icon-lg" className="size-9" label="Refresh" onClick={() => load(tab, true)}>
          <RotateCw className={cn(busy[tab] && 'animate-spin')} />
        </IconButton>
      </div>
    </div>
  )

  return (
    <Sheet title="System" onClose={onClose} toolbar={toolbar}>
      {needRespring && (
        <div role="status" className="glass-pin sticky top-0 z-10 flex items-center gap-2.5 border-b border-border px-4 py-2">
          <TriangleAlert className="size-4 shrink-0 text-warning" />
          <span className="flex-1 text-[12.5px] text-text-2">Changes apply after a respring.</span>
          <Button size="xs" onClick={doRespring}>Respring</Button>
          <Button size="xs" variant="ghost" className="text-muted-foreground" onClick={() => setNeedRespring(false)}>Later</Button>
        </div>
      )}
      <div className="p-2">
        {loadErrors[tab] && (
          <Hint>
            <span>Couldn't load the list.</span>
            <Button variant="secondary" size="sm" onClick={() => load(tab, true)}>Retry</Button>
          </Hint>
        )}
        {filtered == null ? (
          busy[tab] && <Hint>Loading…</Hint>
        ) : filtered.length === 0 ? (
          !loadErrors[tab] && <Hint>{q ? 'No matches' : 'Nothing here'}</Hint>
        ) : (
          <ul className="space-y-1">
            {filtered.map((it) => {
              const k = rowKey(tab, it)
              return (
                <Row
                  key={k}
                  tab={tab}
                  item={it}
                  meta={tab === 'packages' ? meta[(it as Pkg).id] : undefined}
                  open={expanded === k}
                  onToggle={() => setExpanded(expanded === k ? null : k)}
                  onMenu={(e) => openMenu(e, k, it)}
                />
              )
            })}
          </ul>
        )}
      </div>

      {menu && (
        <RowMenu
          tab={tab}
          menu={menu}
          onClose={() => setMenu(null)}
          onToggleTweak={toggleTweak}
          onDownload={download}
          onCopy={copy}
          onUninstallPkg={(id, name) => {
            setMenu(null)
            setConfirm({ id, name })
          }}
          onUninstallTweak={askUninstallTweak}
          onShowFiles={(id, name) => {
            setMenu(null)
            setFilesFor({ id, name })
          }}
        />
      )}
      {confirm && (
        <ConfirmUninstall
          name={confirm.name}
          busy={removing}
          onCancel={() => !removing && setConfirm(null)}
          onConfirm={doUninstall}
        />
      )}
      {filesFor && <FilesOverlay pkg={filesFor} onClose={() => setFilesFor(null)} />}
    </Sheet>
  )
}

function haystack(tab: Tab, it: Item): string {
  if (tab === 'packages') {
    const p = it as Pkg
    return `${p.name} ${p.id} ${p.section} ${p.author} ${p.desc}`.toLowerCase()
  }
  if (tab === 'tweaks') {
    const t = it as Tweak
    return `${t.name} ${t.bundles.join(' ')} ${t.executables.join(' ')}`.toLowerCase()
  }
  const d = it as Dylib
  return `${d.name} ${d.path}`.toLowerCase()
}

function rowKey(tab: Tab, it: Item): string {
  if (tab === 'packages') return 'p:' + (it as Pkg).id
  if (tab === 'tweaks') return 't:' + (it as Tweak).path
  return 'd:' + (it as Dylib).path
}

function Row({
  tab,
  item,
  meta,
  open,
  onToggle,
  onMenu,
}: {
  tab: Tab
  item: Item
  meta?: PkgMeta
  open: boolean
  onToggle: () => void
  onMenu: (e: React.MouseEvent) => void
}) {
  const disabledTweak = tab === 'tweaks' && !(item as Tweak).enabled
  const title = (item as { name: string }).name
  const size = (item as { size: number }).size
  const sub =
    tab === 'packages'
      ? `${(item as Pkg).version}${(item as Pkg).section ? ' · ' + (item as Pkg).section : ''}`
      : tab === 'tweaks'
        ? targetSummary(item as Tweak)
        : (item as Dylib).path
  return (
    <li className={cn('card-surface overflow-hidden rounded-xl', disabledTweak && 'opacity-60')}>
      <div className="flex items-center transition-colors hover:bg-wash">
        <button onClick={onToggle} aria-expanded={open} className="flex min-h-12 min-w-0 flex-1 items-center gap-2.5 px-2.5 py-2 text-left outline-none focus-visible:ring-3 focus-visible:ring-ring/40 focus-visible:ring-inset">
          <ChevronRight className={cn('size-3.5 shrink-0 text-muted-foreground transition-transform duration-200', open && 'rotate-90')} />
          {tab === 'packages' && <RepoIcon icon={(item as Pkg).icon} />}
          <div className="min-w-0 flex-1">
            <div className="flex items-center gap-1.5">
              <span className="truncate text-[13.5px] font-medium text-foreground">{title.trim()}</span>
              {disabledTweak && <Badge variant="secondary" className="h-[18px] px-1.5 text-[10.5px] text-muted-foreground">Off</Badge>}
              {tab === 'dylibs' && (item as Dylib).injected && <Badge variant="outline" className="h-[18px] border-warning/40 px-1.5 text-[10.5px] text-warning">Injected</Badge>}
              {tab === 'tweaks' && !(item as Tweak).present && <Badge variant="secondary" className="h-[18px] px-1.5 text-[10.5px] text-muted-foreground">No dylib</Badge>}
            </div>
            <div className="truncate text-[12px] text-muted-foreground">{sub}</div>
          </div>
        </button>
        {size > 0 && <span className="shrink-0 font-figure text-[11.5px] text-muted-foreground">{fmtSize(size)}</span>}
        <Button variant="ghost" size="icon-sm" onClick={onMenu} aria-label="Actions" className="mr-1.5 ml-1 text-muted-foreground hover:text-foreground">
          <MoreVertical />
        </Button>
      </div>
      {open && <Detail tab={tab} item={item} meta={meta} />}
    </li>
  )
}

function RowMenu({
  tab,
  menu,
  onClose,
  onToggleTweak,
  onDownload,
  onCopy,
  onUninstallPkg,
  onUninstallTweak,
  onShowFiles,
}: {
  tab: Tab
  menu: Menu
  onClose: () => void
  onToggleTweak: (t: Tweak) => void
  onDownload: (path: string) => void
  onCopy: (text: string) => void
  onUninstallPkg: (id: string, name: string) => void
  onUninstallTweak: (t: Tweak) => void
  onShowFiles: (id: string, name: string) => void
}) {
  const W = 208
  const left = Math.max(8, Math.min(menu.x - W, window.innerWidth - W - 8))
  const top = Math.min(menu.y, window.innerHeight - 220)
  return (
    <DialogOverlay onClose={onClose} aria-label="Actions">
      <button tabIndex={-1} className="fixed inset-0 z-50 cursor-default" aria-label="Close menu" onClick={onClose} />
      <div
        className={cn(menuSurface, 'animate-pop fixed z-50 w-52')}
        style={{ left, top }}
      >
        {tab === 'tweaks' &&
          (() => {
            const t = menu.item as Tweak
            return (
              <>
                <MenuItem icon={Power} label={t.enabled ? 'Disable' : 'Enable'} onClick={() => onToggleTweak(t)} />
                {t.present && <MenuItem icon={Download} label="Download .dylib" onClick={() => onDownload(t.path)} />}
                <MenuItem icon={Copy} label="Copy path" onClick={() => onCopy(t.path)} />
                <MenuItem icon={Trash2} label="Uninstall package…" danger onClick={() => onUninstallTweak(t)} />
              </>
            )
          })()}
        {tab === 'packages' &&
          (() => {
            const p = menu.item as Pkg
            return (
              <>
                <MenuItem icon={FileText} label="Show files" onClick={() => onShowFiles(p.id, p.name)} />
                <MenuItem icon={Copy} label="Copy identifier" onClick={() => onCopy(p.id)} />
                <MenuItem icon={Trash2} label="Uninstall…" danger onClick={() => onUninstallPkg(p.id, p.name)} />
              </>
            )
          })()}
        {tab === 'dylibs' &&
          (() => {
            const d = menu.item as Dylib
            return (
              <>
                <MenuItem icon={Download} label="Download" onClick={() => onDownload(d.path)} />
                <MenuItem icon={Copy} label="Copy path" onClick={() => onCopy(d.path)} />
              </>
            )
          })()}
      </div>
    </DialogOverlay>
  )
}

function MenuItem({
  icon: Icon,
  label,
  onClick,
  danger,
}: {
  icon: ComponentType<LucideProps>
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

function ConfirmUninstall({
  name,
  busy,
  onCancel,
  onConfirm,
}: {
  name: string
  busy: boolean
  onCancel: () => void
  onConfirm: () => void
}) {
  return (
    <ConfirmDialog
      aria-label="Uninstall confirmation"
      className="z-[55]"
      title={`Uninstall ${name}?`}
      icon={<Trash2 />}
      busy={busy}
      confirmLabel="Uninstall"
      busyLabel="Removing…"
      onCancel={onCancel}
      onConfirm={onConfirm}
    >
      Runs <span className="font-figure text-text-2">dpkg -r {name}</span> on the device. This removes the package and
      takes effect after a respring. It can’t be undone from here.
    </ConfirmDialog>
  )
}

function FilesOverlay({ pkg, onClose }: { pkg: { id: string; name: string }; onClose: () => void }) {
  const [files, setFiles] = useState<string[] | null>(null)
  useEffect(() => {
    apiJSON<{ files: string[] }>(`/v1/pkg_files?id=${enc(pkg.id)}`).then((j) => setFiles(j?.files ?? []))
  }, [pkg.id])
  return (
    <DialogOverlay onClose={onClose} className="fixed inset-0 z-[55] flex items-center justify-center p-5" aria-label={`Files of ${pkg.name}`}>
      <button tabIndex={-1} className="animate-appear absolute inset-0 cursor-default bg-black/45" aria-label="Close" onClick={onClose} />
      <div className="glass-panel animate-pop relative z-10 flex max-h-[70dvh] w-full max-w-lg flex-col overflow-hidden rounded-3xl text-popover-foreground">
        <header className="flex h-13 items-center gap-2.5 border-b border-border px-4">
          <FileText className="size-4 shrink-0 text-muted-foreground" />
          <span className="mr-auto truncate text-[15px] font-semibold tracking-[-0.015em]">{pkg.name}</span>
          <span className="font-figure text-[12px] text-muted-foreground">{files?.length ?? ''}</span>
        </header>
        <div className="min-h-0 flex-1 overflow-y-auto overscroll-contain p-2">
          {files == null ? (
            <Hint>Loading…</Hint>
          ) : (
            <ul className="space-y-px font-figure text-[11.5px] text-text-2">
              {files.map((f) => (
                <li key={f} className="truncate rounded-md px-2 py-1 hover:bg-wash">
                  {f}
                </li>
              ))}
            </ul>
          )}
        </div>
      </div>
    </DialogOverlay>
  )
}

function targetSummary(t: Tweak): string {
  const n = t.bundles.length + t.executables.length
  if (n === 0) return 'global / no filter'
  if (t.bundles.length && !t.executables.length) return `${t.bundles.length} app${t.bundles.length > 1 ? 's' : ''}`
  return `${n} target${n > 1 ? 's' : ''}`
}

function Detail({ tab, item, meta }: { tab: Tab; item: Item; meta?: PkgMeta }) {
  return (
    <div className="border-t border-border bg-wash/50 px-3.5 py-3 text-[12.5px]">
      {tab === 'packages' && <PkgDetail p={item as Pkg} meta={meta} />}
      {tab === 'tweaks' && <TweakDetail t={item as Tweak} />}
      {tab === 'dylibs' && <KV label="Path" value={(item as Dylib).path} mono />}
    </div>
  )
}

// A native rich card (Sileo-style): the package's own metadata rendered by us,
// with the full repo depiction opened in a new, isolated tab (never embedded into
// this privileged control page).
function PkgDetail({ p, meta }: { p: Pkg; meta?: PkgMeta }) {
  const depiction = httpUrl(meta?.depiction || p.depiction)
  const home = httpUrl(meta?.home || p.home)
  const desc = meta?.desc || p.desc
  const author = cleanAuthor(meta?.author || p.author)
  const section = meta?.section || p.section
  const repo = hostOf(depiction) || hostOf(home)
  return (
    <div className="space-y-2.5">
      <div className="flex items-start gap-3">
        <RepoIcon icon={meta?.icon || p.icon} big />
        <div className="min-w-0 flex-1 space-y-0.5">
          <div className="truncate text-[14px] font-semibold text-foreground">{p.name.trim()}</div>
          <div className="truncate text-[12px] text-muted-foreground">
            {p.version}
            {author ? ` · ${author}` : ''}
          </div>
          {repo && <div className="truncate text-[12px] text-muted-foreground">{repo}</div>}
        </div>
      </div>
      {desc && <div className="leading-relaxed text-text-2">{desc}</div>}
      <div className="space-y-1">
        <KV label="Identifier" value={p.id} mono />
        {section && <KV label="Section" value={section} />}
        {p.installed > 0 && <KV label="Installed" value={fmtDate(p.installed)} />}
      </div>
      {(depiction || home) && (
        <div className="flex flex-wrap gap-1.5 pt-0.5">
          {depiction && <LinkBtn href={depiction} icon={ExternalLink} label="Depiction" />}
          {home && home !== depiction && <LinkBtn href={home} icon={Globe} label="Homepage" />}
        </div>
      )}
    </div>
  )
}

function LinkBtn({ href, icon: Icon, label }: { href: string; icon: ComponentType<LucideProps>; label: string }) {
  return (
    <a
      href={href}
      target="_blank"
      rel="noopener noreferrer"
      className="flex h-7 items-center gap-1.5 rounded-full bg-wash px-3 text-[12.5px] font-medium text-foreground outline-none transition-colors hover:bg-wash-strong focus-visible:ring-3 focus-visible:ring-ring/40"
    >
      <Icon className="size-3.5" />
      {label}
    </a>
  )
}

// A package's repo icon, with a neutral-glyph fallback when it's not an http(s)
// URL (most Icon fields are device file:// paths) or when the repo's image server
// refuses cross-origin loading (CORP) or 404s.
function RepoIcon({ icon, big }: { icon?: string; big?: boolean }) {
  const url = httpUrl(icon)
  const [failed, setFailed] = useState(false)
  const box = big ? 'size-12 rounded-xl' : 'size-7 rounded-lg'
  if (url && !failed)
    return (
      <img
        src={url}
        alt=""
        onError={() => setFailed(true)}
        className={cn('shrink-0 bg-wash object-cover ring-1 ring-foreground/8', box)}
      />
    )
  return (
    <div className={cn('grid shrink-0 place-items-center bg-wash ring-1 ring-foreground/8', box)}>
      <Package className={cn('text-muted-foreground', big ? 'size-5' : 'size-3.5')} />
    </div>
  )
}

function TweakDetail({ t }: { t: Tweak }) {
  return (
    <div className="space-y-2">
      <KV label="Path" value={t.path} mono />
      {t.bundles.length > 0 && <Chips label="Bundles" items={t.bundles} />}
      {t.executables.length > 0 && <Chips label="Executables" items={t.executables} />}
      {t.bundles.length === 0 && t.executables.length === 0 && (
        <div className="text-muted-foreground">No filter — loads into every process.</div>
      )}
    </div>
  )
}

function Chips({ label, items }: { label: string; items: string[] }) {
  return (
    <div>
      <div className="mb-1.5 text-[11px] font-medium text-muted-foreground">{label}</div>
      <div className="flex flex-wrap gap-1">
        {items.map((s) => (
          <span key={s} className="rounded-full bg-wash px-2 py-0.5 font-figure text-[11px] text-text-2">
            {s}
          </span>
        ))}
      </div>
    </div>
  )
}

function KV({ label, value, mono }: { label: string; value: string; mono?: boolean }) {
  return (
    <div className="flex gap-2">
      <span className="w-20 shrink-0 text-[12px] text-muted-foreground">
        {label}
      </span>
      <span className={cn('min-w-0 flex-1 break-words text-text-2', mono && 'font-figure text-[11.5px] leading-5')}>{value}</span>
    </div>
  )
}

function Hint({ children }: { children: ReactNode }) {
  return <div className="flex min-h-32 flex-col items-center justify-center gap-3 text-[13px] text-muted-foreground">{children}</div>
}

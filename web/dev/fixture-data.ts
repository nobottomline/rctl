// Invented, in-memory device state for `npm run dev:fixtures`. Nothing here is
// a real device, person, package or file; names are made up and stay generic.
// The fixture API mutates these objects, and a dev-server restart resets them.

export type FileNode = { name: string; dir: boolean; size: number; children?: FileNode[] }

const file = (name: string, size: number): FileNode => ({ name, dir: false, size })
const dir = (name: string, children: FileNode[]): FileNode => ({ name, dir: true, size: 0, children })

export function fileTree(): FileNode {
  return dir('/', [
    dir('Applications', [dir('Atlas.app', [file('Info.plist', 2_140), file('Atlas', 4_812_330)])]),
    dir('Library', [
      dir('MobileSubstrate', [
        dir('DynamicLibraries', [
          file('Quietude.dylib', 182_400),
          file('Quietude.plist', 214),
          file('Margins.dylib', 96_512),
          file('Margins.plist', 188),
        ]),
      ]),
      dir('Preferences', []),
    ]),
    dir('private', [dir('var', [dir('tmp', [file('session.log', 18_221)])])]),
    dir('tmp', [file('rctl_cam.jpg', 412_800)]),
    dir('usr', [dir('bin', [file('rctl-updater', 1_284_112)]), dir('lib', [])]),
    dir('var', [
      dir('mobile', [
        dir('Documents', [
          file('field-notes.txt', 3_412),
          file('floor-plan.pdf', 1_942_018),
          file('palette.json', 1_206),
          dir('Exports', [file('march-review.key', 8_402_112), file('summary.csv', 22_480)]),
        ]),
        dir('Downloads', [file('install-guide.pdf', 640_221), file('wallpaper-dune.png', 2_311_904)]),
        dir('Media', [
          dir('DCIM', []),
          dir('rctl-exchange', [
            file('readme.txt', 412),
            file('sketch-02.png', 884_120),
            dir('Shared', [file('budget-draft.numbers', 312_004)]),
          ]),
        ]),
        dir('rctl', [file('mic-recording.m4a', 1_128_448)]),
      ]),
    ]),
  ])
}

export type Asset = {
  id: string; name: string; path: string; type: 'photo' | 'video'; size: number; created: number
  width?: number; height?: number; duration?: number; animated?: boolean; live?: boolean
  motion_path?: string; motion_name?: string; motion_size?: number; deletable?: boolean
}

export function mediaLibrary(now: number): Asset[] {
  const items: Asset[] = []
  for (let i = 0; i < 84; i++) {
    const n = 4210 - i
    const kind = i % 9 === 3 ? 'video' : 'photo'
    const live = kind === 'photo' && i % 7 === 2
    const animated = kind === 'photo' && i % 23 === 11
    const name = animated ? `IMG_${n}.GIF` : kind === 'video' ? `IMG_${n}.MOV` : `IMG_${n}.HEIC`
    const created = Math.floor(now / 1000) - i * 3600 * 17
    items.push({
      id: `asset-${String(i + 1).padStart(3, '0')}`,
      name,
      path: `/var/mobile/Media/DCIM/104APPLE/${name}`,
      type: kind,
      size: kind === 'video' ? 18_000_000 + (i * 1_730_221) % 90_000_000 : 1_400_000 + (i * 312_211) % 3_200_000,
      created,
      width: i % 4 === 1 ? 3024 : 4032,
      height: i % 4 === 1 ? 4032 : 3024,
      duration: kind === 'video' ? 6 + (i * 13) % 140 : undefined,
      live,
      animated,
      motion_path: live ? `/var/mobile/Media/DCIM/104APPLE/IMG_${n}.MOV` : undefined,
      motion_name: live ? `IMG_${n}.MOV` : undefined,
      motion_size: live ? 2_800_000 : undefined,
      deletable: i % 11 !== 5,
    })
  }
  return items
}

export type Pkg = {
  id: string; name: string; version: string; section: string; author: string; desc: string
  size: number; role: string; home: string; depiction: string; icon: string; installed: number
}

export function packages(now: number): Pkg[] {
  const day = 86_400
  const t = Math.floor(now / 1000)
  const p = (id: string, name: string, version: string, section: string, author: string, desc: string, size: number, role: string, ageDays: number): Pkg =>
    ({ id, name, version, section, author, desc, size, role, home: '', depiction: '', icon: '', installed: t - ageDays * day })
  return [
    p('dev.fixture.quietude', 'Quietude', '1.4.2', 'Tweaks', 'North Pier Labs', 'Mutes notification banners while a full-screen app is in front.', 412_000, '', 3),
    p('dev.fixture.margins', 'Margins', '0.9.0', 'Tweaks', 'Ostrander', 'Adjustable safe-area padding for apps that crowd the screen edges.', 188_000, '', 12),
    p('dev.fixture.lanternkit', 'LanternKit', '2.1.0', 'Development', 'Lantern Collective', 'Shared runtime used by several tweaks.', 1_204_000, 'developer', 40),
    p('com.greatlove.rctl', 'rctl', '0.4.5', 'Utilities', 'rctl', 'Remote control daemon and web client.', 6_480_000, '', 1),
    p('dev.fixture.tidepool', 'Tidepool', '3.0.1', 'Themes', 'Hollis & Vane', 'A calm icon theme with rounded glyphs.', 8_920_000, '', 21),
    p('dev.fixture.shellkit', 'Shell Utilities', '1.2', 'Terminal Support', 'Fixture Maintainers', 'Common command-line tools.', 2_310_000, 'hacker', 90),
    p('dev.fixture.coreutils', 'Core Utilities', '9.1', 'Terminal Support', 'Fixture Maintainers', 'Basic file, shell and text utilities.', 3_001_000, 'cydia', 120),
    p('dev.fixture.batterylens', 'Battery Lens', '1.0.4', 'Utilities', 'Small Hours', 'Detailed battery health and charge history.', 264_000, '', 7),
    p('dev.fixture.keyflow', 'Keyflow', '0.6.3', 'Keyboards', 'Marrow Studio', 'Hardware keyboard shortcuts for common system actions.', 152_000, '', 30),
  ]
}

export type Tweak = { name: string; path: string; bundles: string[]; executables: string[]; size: number; present: boolean; enabled: boolean }

export function tweaks(): Tweak[] {
  const base = '/Library/MobileSubstrate/DynamicLibraries/'
  return [
    { name: 'Quietude', path: base + 'Quietude.dylib', bundles: ['com.apple.springboard'], executables: [], size: 182_400, present: true, enabled: true },
    { name: 'Margins', path: base + 'Margins.dylib', bundles: ['dev.fixture.atlas', 'dev.fixture.ledger', 'dev.fixture.field'], executables: [], size: 96_512, present: true, enabled: false },
    { name: 'Keyflow', path: base + 'Keyflow.dylib', bundles: [], executables: ['backboardd', 'SpringBoard'], size: 71_200, present: true, enabled: true },
    { name: 'LanternKit', path: base + 'LanternKit.dylib', bundles: [], executables: [], size: 0, present: false, enabled: true },
  ]
}

export type Dylib = { name: string; path: string; size: number; injected: boolean }

export function dylibs(): Dylib[] {
  return [
    { name: 'rctlsbcap.dylib', path: '/Library/MobileSubstrate/DynamicLibraries/rctlsbcap.dylib', size: 912_400, injected: true },
    { name: 'Quietude.dylib', path: '/Library/MobileSubstrate/DynamicLibraries/Quietude.dylib', size: 182_400, injected: true },
    { name: 'libsubstitute.dylib', path: '/usr/lib/libsubstitute.dylib', size: 214_880, injected: true },
    { name: 'libSystem.B.dylib', path: '/usr/lib/libSystem.B.dylib', size: 0, injected: false },
    { name: 'libc++.1.dylib', path: '/usr/lib/libc++.1.dylib', size: 0, injected: false },
    { name: 'libobjc.A.dylib', path: '/usr/lib/libobjc.A.dylib', size: 0, injected: false },
    { name: 'libz.1.dylib', path: '/usr/lib/libz.1.dylib', size: 0, injected: false },
  ]
}

export const apps = [
  { name: 'Atlas', id: 'dev.fixture.atlas' },
  { name: 'Ledger', id: 'dev.fixture.ledger' },
  { name: 'Field', id: 'dev.fixture.field' },
  { name: 'Pulse', id: 'dev.fixture.pulse' },
  { name: 'Studio', id: 'dev.fixture.studio' },
  { name: 'Tides', id: 'dev.fixture.tides' },
  { name: 'Courier', id: 'dev.fixture.courier' },
  { name: 'Garden', id: 'dev.fixture.garden' },
]

export function deviceInfo(kind: 'ipad' | 'iphone', brightness: number) {
  const pad = kind === 'ipad'
  return {
    name: pad ? 'Studio Tablet' : 'Field Phone',
    model: pad ? 'iPad Pro (11-inch)' : 'iPhone 12',
    model_id: pad ? 'iPad8,1' : 'iPhone13,2',
    ios: pad ? '15.5' : '14.4',
    build: pad ? '19F77' : '18D52',
    battery: '84%',
    battery_state: 'charging',
    brightness,
    cpu: pad ? '8 cores' : '6 cores',
    memory: pad ? '4.0 GB' : '4.0 GB',
    storage: '38.2 GB free of 64 GB',
    uptime: '3 d 4 h',
    udid: '00008027-000F1XTURE0000A',
    serial: 'FXTR0000000A',
  }
}

export const diagnostics = {
  categories: [
    { title: 'Jailbreak', fields: [
      { label: 'Bootstrap', value: 'rootless' }, { label: 'Injection', value: 'ElleKit 1.1' }, { label: 'Package manager', value: 'Sileo' },
    ] },
    { title: 'Performance', fields: [
      { label: 'CPU load', value: '14%' }, { label: 'Thermal', value: 'nominal' }, { label: 'Memory pressure', value: 'normal' },
    ] },
    { title: 'Storage', fields: [
      { label: 'Free', value: '38.2 GB' }, { label: 'System', value: '11.6 GB' }, { label: 'rctl data', value: '214 MB' },
    ] },
    { title: 'Network', fields: [
      { label: 'Interface', value: 'Wi-Fi' }, { label: 'Address', value: '192.0.2.24' }, { label: 'Relay', value: 'connected' },
    ] },
  ],
}

export const pkgFiles = (id: string) => [
  '/.', `/Library/MobileSubstrate/DynamicLibraries/${id.split('.').pop()}.dylib`,
  `/Library/MobileSubstrate/DynamicLibraries/${id.split('.').pop()}.plist`,
  `/Library/PreferenceBundles/${id.split('.').pop()}.bundle/Info.plist`,
  `/usr/share/doc/${id}/copyright`,
]

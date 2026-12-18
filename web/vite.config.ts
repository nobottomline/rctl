import { defineConfig } from 'vite'
import { readFileSync } from 'node:fs'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'
import { viteSingleFile } from 'vite-plugin-singlefile'

// The control page must be ONE self-contained file: the device serves it from
// /var/mobile/rctl/index.html (HttpStreamServer) and the relay from WebDir, and
// neither serves separate JS/CSS assets. viteSingleFile inlines everything.

// Rewrite `import { ... } from 'lucide-react'` to direct per-icon ESM imports so
// Rollup only transforms the ~40 icons actually used instead of all 1,500+ barrel
// re-exports (cutting Vite module transforms and build time substantially).
function directLucideImports() {
  const iconMap = new Map<string, string>()
  try {
    const barrel = readFileSync(new URL('./node_modules/lucide-react/dist/esm/lucide-react.js', import.meta.url), 'utf8')
    const index = readFileSync(new URL('./node_modules/lucide-react/dist/esm/icons/index.js', import.meta.url), 'utf8')
    const parseExports = (src: string, prefix: string) => {
      for (const m of src.matchAll(/export\s*\{([^}]+)\}\s*from\s*'([^']+)'/g)) {
        const target = m[2].replace(/^\.\//, prefix)
        for (const spec of m[1].split(',')) {
          const alias = spec.match(/default\s+as\s+(\w+)/)
          if (alias) iconMap.set(alias[1], `lucide-react/dist/esm/${target}`)
        }
      }
    }
    parseExports(index, 'icons/')
    parseExports(barrel, '')
  } catch {
    return { name: 'direct-lucide-imports' }
  }

  return {
    name: 'direct-lucide-imports',
    transform(code: string, id: string) {
      if (id.includes('node_modules') || !code.includes('lucide-react')) return null
      const out = code.replace(
        /^([ \t]*)import\s*\{([^}]+)\}\s*from\s*['"]lucide-react['"];?/gm,
        (full, indent: string, specList: string) => {
          const specs = specList
            .split(',')
            .map((s) => s.trim())
            .filter(Boolean)
          const lines: string[] = []
          for (const spec of specs) {
            if (spec.startsWith('type ')) continue
            const m = spec.match(/^(\w+)(?:\s+as\s+(\w+))?$/)
            if (!m) return full
            const target = iconMap.get(m[1])
            if (!target) return full
            lines.push(`${indent}import ${m[2] || m[1]} from '${target}';`)
          }
          return lines.length ? lines.join('\n') : full
        },
      )
      return out !== code ? { code: out, map: null } : null
    },
  }
}

// opus-decoder embeds its WASM as String.raw`dynEncode...` literals full of raw
// high/control/NUL bytes. They build fine normally but corrupt the single-file HTML
// (UTF-8 reparse + the device's byte-length serving). We never decode them: the WASM
// is supplied separately as compressed base64 and injected via OpusDecoder.module (see
// lib/audio.ts), so we strip the literals at build time for a clean ASCII bundle.
function stripOpusDynEncode() {
  return {
    name: 'strip-opus-dynencode',
    enforce: 'pre' as const,
    transform(code: string, id: string) {
      if (
        id.includes('opus-decoder/src/EmscriptenWasm') ||
        id.includes('common/src/WASMAudioDecoderCommon')
      ) {
        const out = code.replace(/String\.raw`dynEncode[^`]*`/g, '""')
        if (out !== code) return { code: out, map: null }
      }
      return null
    },
  }
}

const control = readFileSync(new URL('../control', import.meta.url), 'utf8')
const productVersion = control.match(/^Version:\s*(\S+)/m)?.[1] || 'dev'
const protocolVersion = JSON.parse(
  readFileSync(new URL('../protocol/version.json', import.meta.url), 'utf8'),
) as { major: number; minor: number }

if (
  !Number.isInteger(protocolVersion.major) ||
  protocolVersion.major < 1 ||
  !Number.isInteger(protocolVersion.minor) ||
  protocolVersion.minor < 0
) {
  throw new Error('invalid protocol/version.json')
}

// `--mode fixtures` (npm run dev:fixtures) adds the dev-only device stand-in
// from dev/; it is imported lazily so a production build never loads it.
export default defineConfig(async ({ mode }) => ({
  base: './',
  plugins: [
    stripOpusDynEncode(),
    react(),
    directLucideImports(),
    tailwindcss(),
    viteSingleFile(),
    ...(mode === 'fixtures' ? [(await import('./dev/fixture-plugin')).default()] : []),
  ],
  server: mode === 'fixtures' ? { host: '0.0.0.0', port: Number(process.env.RCTL_WEB_DEV_PORT) || 5185, strictPort: true } : undefined,
  build: {
    outDir: 'dist',
    emptyOutDir: true,
    assetsInlineLimit: 100000000,
    cssCodeSplit: false,
  },
  // Force ASCII output so no stray non-ASCII byte can corrupt the inlined HTML.
  esbuild: { charset: 'ascii' as const, legalComments: 'none' as const },
  define: {
    __RCTL_BROWSER_VERSION__: JSON.stringify(productVersion),
    __RCTL_PROTOCOL_MAJOR__: String(protocolVersion.major),
    __RCTL_PROTOCOL_MINOR__: String(protocolVersion.minor),
  },
}))

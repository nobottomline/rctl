import { fileURLToPath } from 'node:url'
import { defineConfig, type PluginOption } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'

// The admin SPA is served by the Go relay under /admin/ and embedded into the
// binary via go:embed; the production build is written straight into the Go
// package (internal/relay/webdist) so a single binary ships the whole UI.
export default defineConfig(async ({ command, mode }) => {
  // `npm run dev:fixtures` serves the API from invented in-memory state
  // instead of proxying to a relay. The module is loaded only for that dev
  // server, so a production build never imports it.
  const fixtures = command === 'serve' && mode === 'fixtures'
  const plugins: PluginOption[] = [react(), tailwindcss()]
  if (fixtures) {
    const { fixtureApi } = await import('./dev/fixture-api')
    plugins.push(fixtureApi())
  }
  const port = Number(process.env.ADMIN_DEV_PORT) || undefined

  return {
    base: '/admin/',
    plugins,
    resolve: { alias: { '@': fileURLToPath(new URL('./src', import.meta.url)) } },
    build: {
      outDir: '../internal/relay/webdist',
      emptyOutDir: true,
      chunkSizeWarningLimit: 1400,
    },
    server: {
      port,
      proxy: fixtures
        ? undefined
        : {
            // `npm run dev`: forward API + tunnel routes to a locally running relay.
            '/api': 'http://127.0.0.1:8081',
            '/proxy': 'http://127.0.0.1:8081',
            '/control': 'http://127.0.0.1:8081',
            '/healthz': 'http://127.0.0.1:8081',
          },
    },
  }
})

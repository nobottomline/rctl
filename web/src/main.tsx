import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import App from './App'
import GuestControl from './GuestControl'
import { GUEST_ACCESS } from './lib/rctl'
import { initTheme } from './lib/theme/store'

// Before the first render. The page itself is the black video stage, so a
// first paint before this runs shows black, never the wrong theme.
initTheme()

const root = document.getElementById('root')
if (!root) throw new Error('#root not found')
createRoot(root).render(
  <StrictMode>
    {GUEST_ACCESS ? <GuestControl /> : <App />}
  </StrictMode>,
)

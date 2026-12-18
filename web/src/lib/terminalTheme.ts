import type { ITheme } from '@xterm/xterm'
import type { ResolvedTheme } from './theme/theme'

// xterm colors for the active app theme. The surface, text, cursor and
// selection come from the theme; the sixteen ANSI colors are one fixed set
// per kind, each at least 4.5:1 against the light surfaces and the dark
// backgrounds of the built-in themes (ANSI black on dark stays dimmer on
// purpose: programs use it for de-emphasis).
const DARK = {
  black: '#6b6b76', red: '#ff7b72', green: '#5fd38d', yellow: '#e8c35a', blue: '#6cb6ff', magenta: '#d2a8ff', cyan: '#56d4dd', white: '#d2d2d8',
  brightBlack: '#8b8b96', brightRed: '#ffa198', brightGreen: '#86e3a9', brightYellow: '#f5d98a', brightBlue: '#96ccff', brightMagenta: '#e2c5ff', brightCyan: '#8ce6ec', brightWhite: '#f3f3f5',
}
const LIGHT = {
  black: '#3d3d44', red: '#b42318', green: '#1a7f37', yellow: '#8a5a00', blue: '#0b5cc4', magenta: '#8a3fb8', cyan: '#0e7490', white: '#66666e',
  brightBlack: '#57575f', brightRed: '#c42b2b', brightGreen: '#1d7a4c', brightYellow: '#985a00', brightBlue: '#175fcf', brightMagenta: '#9a4fc4', brightCyan: '#0f7d8c', brightWhite: '#17171a',
}

export function terminalTheme(theme: ResolvedTheme): ITheme {
  const { tokens, kind } = theme
  const background = kind === 'dark' ? tokens.background : tokens.surface
  return {
    ...(kind === 'dark' ? DARK : LIGHT),
    background,
    foreground: tokens.text,
    cursor: tokens.accent,
    cursorAccent: background,
    selectionBackground: `${tokens.accent}55`,
  }
}

/** The terminal's text face: system monospace, so cell metrics are known before any webfont loads. */
export const TERMINAL_FONT = 'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace'

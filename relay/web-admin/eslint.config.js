import js from '@eslint/js'
import globals from 'globals'
import reactHooks from 'eslint-plugin-react-hooks'
import reactRefresh from 'eslint-plugin-react-refresh'
import tseslint from 'typescript-eslint'
import { defineConfig, globalIgnores } from 'eslint/config'

// Safari before 16.4 (iPadOS 15) rejects a whole module over one regex
// lookbehind, so the page it belongs to cannot open.
const LOOKBEHIND = {
  selector: 'Literal[regex.pattern=/\\(\\?<[=!]/]',
  message: 'Safari before 16.4 has no regex lookbehind; match the character instead.',
}

export default defineConfig([
  globalIgnores(['dist']),
  {
    files: ['**/*.{ts,tsx}'],
    extends: [js.configs.recommended, tseslint.configs.recommended],
    rules: {
      '@typescript-eslint/no-unused-vars': [
        'error',
        { argsIgnorePattern: '^_', varsIgnorePattern: '^_', ignoreRestSiblings: true },
      ],
    },
  },
  {
    files: ['src/**/*.{ts,tsx}'],
    extends: [reactHooks.configs.flat.recommended, reactRefresh.configs.vite],
    languageOptions: { globals: globals.browser },
    rules: {
      'react-refresh/only-export-components': 'off',
      'no-restricted-syntax': ['error', LOOKBEHIND],
    },
  },
  {
    files: ['*.ts', 'dev/**/*.{ts,mjs,js}'],
    languageOptions: { globals: globals.node },
  },
  {
    files: ['public/*.js'],
    extends: [js.configs.recommended],
    languageOptions: { sourceType: 'script', globals: globals.browser },
    rules: {
      'no-empty': ['error', { allowEmptyCatch: true }],
      'no-restricted-syntax': ['error', LOOKBEHIND],
    },
  },
])

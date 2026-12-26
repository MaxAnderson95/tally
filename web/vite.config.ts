import { loadEnv } from 'vite'
import { defineConfig } from 'vitest/config'

const { TALLY_URL = 'http://127.0.0.1:7484' } = loadEnv('', '.', 'TALLY_')

export default defineConfig({
  base: '/',
  server: { proxy: { '/api': TALLY_URL } },
  test: { include: ['test/**/*.test.ts'] },
})

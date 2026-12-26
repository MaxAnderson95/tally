import { loadEnv, type Plugin } from 'vite'
import { defineConfig } from 'vitest/config'

const { TALLY_URL = 'http://127.0.0.1:7484' } = loadEnv('', '.', 'TALLY_')

/**
 * Writes the web manifest with content hashes in its icons' addresses, which Vite does only for the page's own links,
 * and the icons at the addresses that some browsers ask for without reading the page.
 */
const icons: Plugin = {
  name: 'tally-icons',
  apply: 'build',
  async generateBundle() {
    const folder = 'src/icons/'
    const content: { icons: { src: string }[] } = JSON.parse(
      await this.fs.readFile(`${folder}tally.webmanifest`, { encoding: 'utf8' }),
    )
    for (const icon of content.icons) {
      const file = this.emitFile({ type: 'asset', name: icon.src, source: await this.fs.readFile(folder + icon.src) })
      icon.src = `/${this.getFileName(file)}`
    }
    this.emitFile({ type: 'asset', fileName: 'tally.webmanifest', source: JSON.stringify(content) })
    for (const fileName of ['favicon.ico', 'apple-touch-icon.png'])
      this.emitFile({ type: 'asset', fileName, source: await this.fs.readFile(folder + fileName) })
  },
}

export default defineConfig({
  base: '/',
  plugins: [icons],
  server: { proxy: { '/api': TALLY_URL } },
  test: { include: ['test/**/*.test.ts'] },
})

import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'

export default defineConfig({
  plugins: [react()],
  // vite's default. The static buildpack looks for dist/index.html, then
  // build/, then public/, then the repo root.
  build: { outDir: 'dist' },
})

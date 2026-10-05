import {copyFile} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import react from '@vitejs/plugin-react';
import {defineConfig} from 'vite';

const here = path.dirname(fileURLToPath(import.meta.url));

// One self-contained IIFE (React, Remotion player and both fonts inlined), plus the demo page.
export default defineConfig({
  plugins: [
    react(),
    {
      name: 'copy-demo',
      async closeBundle() {
        await copyFile(path.join(here, 'demo.html'), path.join(here, 'dist', 'demo.html'));
      },
    },
  ],
  publicDir: false,
  define: {'process.env.NODE_ENV': JSON.stringify('production')},
  build: {
    outDir: path.join(here, 'dist'),
    emptyOutDir: true,
    lib: {
      entry: path.join(here, 'embed.tsx'),
      name: 'HydrangeaExplainer',
      formats: ['iife'],
      fileName: () => 'hydrangea-explainer.js',
    },
  },
});

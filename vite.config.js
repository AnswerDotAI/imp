import {defineConfig} from 'vite-plus';
import {svelte} from '@sveltejs/vite-plugin-svelte';

export default defineConfig({
  base: './',
  publicDir: 'ui/public',
  plugins: [svelte({configFile: false})],
  build: {
    outDir: 'build/ui',
    emptyOutDir: true,
    cssCodeSplit: false,
    rollupOptions: {
      input: 'ui/main.js',
      output: {format: 'iife', entryFileNames: 'app.js', assetFileNames: 'app.[ext]'},
    },
  },
});

import { fileURLToPath, URL } from 'node:url';
import { defineConfig } from 'vite';
import vue from '@vitejs/plugin-vue';

// 多页：首页 index.html + 实时页 session.html。
// relay 把整个 dist 目录当 web 根，/ 和 /s/<id> 各自 ServeFile 一个 html。
export default defineConfig({
  base: '/',
  plugins: [vue()],
  build: {
    outDir: 'dist',
    emptyOutDir: true,
    rollupOptions: {
      input: {
        index: fileURLToPath(new URL('./index.html', import.meta.url)),
        session: fileURLToPath(new URL('./session.html', import.meta.url)),
      },
    },
  },
});

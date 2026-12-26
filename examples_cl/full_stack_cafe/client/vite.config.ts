import { defineConfig } from "vite";

export default defineConfig({
  build: {
    outDir: "../public/static",
    emptyOutDir: true,
    manifest: "manifest.json",
    rollupOptions: {
      input: {
        styles: "assets/styles/cafe.css",
        home: "assets/js/home.js",
        menu: "assets/js/menu.js",
        auth: "assets/js/auth.js",
        pickup: "assets/js/pickup.js",
        pickup_stream: "assets/js/pickup_stream.js",
        dashboard: "assets/js/dashboard.js",
        admin: "assets/js/admin.js",
      },
      output: {
        entryFileNames: "js/[name].[hash].js",
        chunkFileNames: "js/[name].[hash].js",
        assetFileNames: (assetInfo) => {
          if (assetInfo.name?.endsWith(".css")) {
            return "css/[name].[hash][extname]";
          }
          return "assets/[name].[hash][extname]";
        },
      },
    },
    sourcemap: false,
    minify: true,
  },
});

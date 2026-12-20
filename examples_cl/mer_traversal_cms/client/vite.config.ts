import { defineConfig } from "vite";

export default defineConfig({
  build: {
    outDir: "../public/static",
    emptyOutDir: true,
    manifest: "manifest.json",
    rollupOptions: {
      input: {
        styles: "assets/styles/cms.css",
        cms: "assets/js/cms.ts",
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

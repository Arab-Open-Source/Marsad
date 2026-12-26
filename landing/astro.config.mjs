import { defineConfig } from "astro/config";

// Published to GitHub Pages as a project site:
// https://arab-open-source.github.io/Marsad/
export default defineConfig({
  site: "https://arab-open-source.github.io",
  base: "/Marsad",
  trailingSlash: "always",
});

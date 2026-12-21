import type { ElectrobunConfig } from "electrobun";

export default {
  app: {
    name: "Tally · Rust",
    identifier: "dev.electrobun.mobile.rust",
    version: "0.0.1",
  },
  build: {
    mainProcess: "rust",
    mobile: { entrypoint: "src/main.rs", webview: "index.html" },
  },
} satisfies ElectrobunConfig;

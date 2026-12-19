import type { ElectrobunConfig } from "electrobun";

export default {
  app: { name: "Tea Timer", identifier: "dev.electrobun.spark.webview", version: "0.0.1" },
  build: { mainProcess: "spark", mobile: { webview: "index.html" }, spark: { entrypoint: "main.ts" } },
} satisfies ElectrobunConfig;

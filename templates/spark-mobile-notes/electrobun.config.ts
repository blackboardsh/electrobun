import type { ElectrobunConfig } from "electrobun";

export default {
  app: { name: "Pocket Notes", identifier: "dev.electrobun.spark.notes", version: "0.0.1" },
  build: { mainProcess: "spark", mobile: { icon: "icon.png" }, spark: { entrypoint: "main.ts" } },
} satisfies ElectrobunConfig;

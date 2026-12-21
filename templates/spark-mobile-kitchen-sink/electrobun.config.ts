import type { ElectrobunConfig } from "electrobun";

export default {
  app: { name: "Spark Lab", identifier: "dev.electrobun.spark.kitchensink", version: "0.0.1" },
  build: { mainProcess: "spark", spark: { entrypoint: "main.ts" } },
} satisfies ElectrobunConfig;

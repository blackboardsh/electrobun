import type { ElectrobunConfig } from "electrobun";

export default {
  app: { name: "Spark Mobile", identifier: "dev.electrobun.spark.mobile", version: "0.0.1" },
  build: { mainProcess: "spark", spark: { entrypoint: "main.ts" } },
} satisfies ElectrobunConfig;

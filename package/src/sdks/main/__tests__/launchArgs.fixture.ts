import { join } from "node:path";
import { startAppWorker } from "../../../launcher/appWorker";

startAppWorker(join(process.cwd(), "index.js"));

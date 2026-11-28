// @hutch cli=0.31.0-canary.3 cottontail=0.7.3
const version = process.env.ELECTROBUN_NATIVE_RPC_SDK_VERSION;
if (!version) throw new Error("ELECTROBUN_NATIVE_RPC_SDK_VERSION is required");
export default { electrobun: { version }, packageManager: "npm", scripts: {} };

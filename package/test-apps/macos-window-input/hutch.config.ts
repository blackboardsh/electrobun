// @hutch cli=0.31.0-canary.4 cottontail=0.7.3
const version = process.env.ELECTROBUN_WINDOW_INPUT_SDK_VERSION;
if (!version) throw new Error("ELECTROBUN_WINDOW_INPUT_SDK_VERSION is required");
export default { electrobun: { version } };

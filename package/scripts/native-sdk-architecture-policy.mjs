const sdkNames = Object.freeze({ zig: "Zig", rust: "Rust", go: "Go", odin: "Odin" });
const caseNames = Object.freeze([
  // Mixed integer/floating-point arguments and returned frame coordinates.
  "Window setFrame",
  // A real Core callback carrying the window ID and floating-point dimensions.
  "Window resize event",
  // A native string return is copied, checked, and released by each SDK.
  "clipboardWriteText and clipboardReadText",
]);
const targets = new Set([
  "darwin-x64", "darwin-arm64", "linux-x64", "linux-arm64", "win32-x64", "win32-arm64",
]);

export function createNativeSdkArchitecturePlan({ platform, arch } = {}) {
  if (!targets.has(`${platform}-${arch}`)) {
    throw new Error(`Unsupported native SDK architecture target: ${platform}-${arch}`);
  }
  return Object.entries(sdkNames).flatMap(([sdk, displayName]) => {
    // There is no Windows ARM64 Odin toolchain or supported Kitchen variant.
    if (platform === "win32" && arch === "arm64" && sdk === "odin") return [];
    return caseNames.map((name) => ({ sdk, name: `${name} (${displayName})` }));
  });
}

/** Validate one selected Kitchen invocation, not an aggregate/full-suite log.
 * The caller must also verify the architecture of the executable it launched.
 * These markers prove execution and outcome, not the binary's machine type.
 */
export function validateNativeSdkArchitectureOutput({
  sdk, name, output, exitCode, signal = null,
} = {}) {
  const displayName = Object.hasOwn(sdkNames, sdk) ? sdkNames[sdk] : undefined;
  if (!displayName || !caseNames.some((base) => name === `${base} (${displayName})`)) {
    throw new Error(`Unknown native SDK architecture case: ${sdk}: ${name}`);
  }
  if (exitCode !== 0 || signal !== null) {
    throw new Error(`${name}: native process did not exit successfully (${exitCode}, ${signal})`);
  }
  if (typeof output !== "string") throw new Error(`${name}: missing native output`);

  const expected = [
    `auto-running test: ${name}`,
    `running test: ${name}`,
    `completed test: ${name} -> passed`,
    "auto-run complete; exiting with code 0",
  ];
  const observed = [];
  for (const line of output.split(/\r?\n/)) {
    // Kitchen's matrix runner adds one variant prefix. Do not accept marker
    // text embedded in renderer messages or other arbitrary output.
    const match = /^(?:\[([a-z]+)-(native|cef)\] )?\[kitchen ([a-z]+)\] (.*)$/.exec(line);
    if (!match) {
      if (/\[kitchen (?:zig|rust|go|odin)\]/.test(line)) {
        throw new Error(`${name}: malformed native log prefix`);
      }
      continue;
    }
    const [, prefixSdk, , actualSdk, message] = match;
    if (actualSdk !== sdk || (prefixSdk && prefixSdk !== sdk)) {
      throw new Error(`${name}: unexpected SDK output from ${prefixSdk || actualSdk}`);
    }
    if (/\b(?:failed|failure|skipped|skip|error)\b/i.test(message)) {
      throw new Error(`${name}: native diagnostic reported failure or skip: ${message}`);
    }
    if (/^(?:auto-running|running test|completed test|auto-run complete)/.test(message)) {
      observed.push(message);
    }
  }
  if (observed.length !== expected.length || observed.some((message, index) => message !== expected[index])) {
    throw new Error(`${name}: expected exactly one ordered selected-test start, execution, pass, and successful exit`);
  }
  return { sdk, name, status: "passed" };
}

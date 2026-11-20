import type { ElectrobunConfig } from "../../package/src/config/ElectrobunConfig";

type WindowsBuild = NonNullable<NonNullable<ElectrobunConfig["build"]>["win"]>;

// Release CI opts in only after Azure identity validation and OIDC are configured.
// Local smoke builds can use the temporary certificate-store identity instead.
export function kitchenWindowsSigning(
	env: Record<string, string | undefined>,
): Pick<WindowsBuild, "codesign" | "signing"> {
	if (env.ELECTROBUN_WINDOWS_CODESIGN !== "1") return { codesign: false };
	if (env.ELECTROBUN_WINDOWS_CERTIFICATE_THUMBPRINT) {
		return {
			codesign: true,
			signing: {
				provider: "certificateStore",
				certificateThumbprint: env.ELECTROBUN_WINDOWS_CERTIFICATE_THUMBPRINT,
				...(env.ELECTROBUN_WINDOWS_TIMESTAMP_SERVER === "false"
					? { timestampServer: false }
					: env.ELECTROBUN_WINDOWS_TIMESTAMP_SERVER
						? { timestampServer: env.ELECTROBUN_WINDOWS_TIMESTAMP_SERVER }
						: {}),
			},
		};
	}
	return {
		codesign: true,
		signing: {
			provider: "azure",
			endpoint: env.ELECTROBUN_AZURE_SIGNING_ENDPOINT ?? "",
			accountName: env.ELECTROBUN_AZURE_SIGNING_ACCOUNT_NAME ?? "",
			certificateProfileName: env.ELECTROBUN_AZURE_SIGNING_CERTIFICATE_PROFILE_NAME ?? "",
		},
	};
}

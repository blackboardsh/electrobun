// Git Bash's tar (from MSYS2) misreads drive-letter paths like `C:\...` as
// `HOST:PATH` and fails with "Cannot connect to C: resolve failed". Windows
// 10 1803+ ships its own bsdtar in `%SystemRoot%\System32\tar.exe` that
// handles drive-letter paths natively. Some Windows images omit xz/bzip2
// support; allow a separately installed native tar while retaining absolute
// paths instead of relying on PATH resolution.
import { statSync } from "node:fs";
import { join, win32 } from "node:path";

export function systemTarBinary() {
  if (process.platform !== "win32") return "tar";
  const override = process.env.ELECTROBUN_WINDOWS_TAR_BINARY;
  if (override !== undefined) {
    // Root-relative paths (\tar.exe) still depend on the current drive.
    if (!win32.isAbsolute(override) || win32.parse(override).root.length <= 1 || !/\.exe$/i.test(override)) {
      throw new Error("ELECTROBUN_WINDOWS_TAR_BINARY must be an absolute Windows path to an .exe file");
    }
    try {
      if (statSync(override).isFile()) return override;
    } catch {}
    throw new Error("ELECTROBUN_WINDOWS_TAR_BINARY must point to an existing .exe file");
  }
  const systemRoot = process.env.SystemRoot ?? process.env.SYSTEMROOT ?? "C:\\Windows";
  return join(systemRoot, "System32", "tar.exe");
}

export default systemTarBinary;

# Firmware version for builds that aren't releases: "dev-<commit>" (plus "+" when the
# firmware files have uncommitted changes), so a test build says which code it runs
# (status, console "net"/boot line, Settings > Updates). A release sets FW_VERSION itself
# (PLATFORMIO_BUILD_FLAGS in release.yml), and then this script leaves it alone.
Import("env")
import os
import subprocess

flags = os.environ.get("PLATFORMIO_BUILD_FLAGS", "") + " " + " ".join(str(f) for f in env.get("BUILD_FLAGS", []))
if "FW_VERSION" not in flags:
    ver = "dev"
    try:
        root = env.subst("$PROJECT_DIR")
        sha = subprocess.check_output(["git", "rev-parse", "--short=7", "HEAD"], cwd=root,
                                      stderr=subprocess.DEVNULL).decode().strip()
        dirty = subprocess.call(["git", "diff", "--quiet", "HEAD", "--", "src", "lib", "data", "platformio.ini"],
                                cwd=root, stderr=subprocess.DEVNULL) != 0
        if sha:
            ver = "dev-" + sha + ("+" if dirty else "")
    except Exception:
        pass
    env.Append(CPPDEFINES=[("FW_VERSION", env.StringifyMacro(ver))])
    print("fw_version: " + ver)

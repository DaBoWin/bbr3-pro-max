"""Isolated regression tests for install-mihomo-vless.sh.

Run from the repository root with::

    PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -p 'test_install_mihomo_vless.py' -v

Every test sources the real Bash script. Network, package-manager, service,
privilege-changing, and install commands fail closed unless explicitly mocked.
Generated configuration, executables, logs, and source-time temporary files stay
under TemporaryDirectory; neither root access nor an installed init system is
needed. Real jq is preferred, including Homebrew's location; the fallback only
implements JSON equality queries and contains no asset-selection policy.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "install-mihomo-vless.sh"
BASH = shutil.which("bash") or "/bin/bash"
SH = shutil.which("sh") or "/bin/sh"
MKTEMP = shutil.which("mktemp")
JQ = next(
    (
        str(path)
        for path in (Path(shutil.which("jq") or "/nonexistent"), Path("/opt/homebrew/bin/jq"))
        if path.is_file() and os.access(path, os.X_OK)
    ),
    None,
)

# This mock evaluates the small jq query vocabulary used by the shell script.
# In particular it never infers an architecture or ranks/selects asset names.
JQ_FALLBACK = r'''import json
import sys

args = sys.argv[1:]
variables = {}
exit_status = False
raw = False
query = None
index = 0
while index < len(args):
    arg = args[index]
    if arg == "--arg":
        variables[args[index + 1]] = args[index + 2]
        index += 3
    elif arg == "-e":
        exit_status = True
        index += 1
    elif arg == "-r":
        raw = True
        index += 1
    elif arg.startswith("-"):
        raise SystemExit("unsupported jq mock option: " + arg)
    else:
        query = arg
        index += 1

data = json.load(sys.stdin)
compact = "".join((query or "").split())
if compact == "any(.assets[];.name==$name)":
    result = any(asset.get("name") == variables["name"] for asset in data["assets"])
elif compact == ".assets[]|select(.name==$name)|.browser_download_url":
    values = [asset.get("browser_download_url") for asset in data["assets"]
              if asset.get("name") == variables["name"]]
    for value in values:
        print(value if raw else json.dumps(value))
    raise SystemExit(0)
elif compact == ".tag_name//empty":
    result = data.get("tag_name", "")
else:
    raise SystemExit("unsupported jq mock query: " + str(query))
print(result if raw and isinstance(result, str) else json.dumps(result))
raise SystemExit(1 if exit_status and (result is False or result is None) else 0)
'''


class BashTestCase(unittest.TestCase):
    """Source the script with explicit fixtures and fail-closed side effects."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="mihomo-unittest-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.mock_bin = self.root / "mock-bin"
        self.mock_bin.mkdir()
        self.trace = self.root / "calls.log"
        self.trace.touch()
        for directory in ("etc/mihomo", "etc/snell", "services", "logs", "bin"):
            (self.root / directory).mkdir(parents=True)
        self.env = os.environ.copy()
        for key in (
            "BASH_ENV", "ENV", "CDPATH", "SHELLOPTS", "BASHOPTS", "SNELL_URL",
            "PORT", "TUIC_PORT", "SNELL_PORT", "TUIC_UUID", "TUIC_PASSWORD",
            "SNELL_PSK", "SNI", "DEST", "SNELL_VERSION",
        ):
            self.env.pop(key, None)
        self.env.update(
            TEST_ROOT=str(self.root),
            TRACE=str(self.trace),
            TEST_SCRIPT=str(SCRIPT),
            TEST_MKTEMP=MKTEMP or "/usr/bin/mktemp",
            HOME=str(self.root),
            TMPDIR=str(self.root),
            PATH=str(self.mock_bin) + os.pathsep + "/usr/bin:/bin:/usr/sbin:/sbin",
            LC_ALL="C",
            NO_COLOR="1",
        )
        # Ordinary local text/file utilities use their host implementations.
        # Commands that can touch the OS, services, network, or installation
        # are deliberately intercepted even if installed on the test host.
        blocked = (
            "curl", "wget", "apk", "apt", "apt-get", "dpkg", "systemctl",
            "rc-service", "rc-update", "journalctl", "service", "install",
            "chown", "useradd", "userdel", "usermod", "groupadd", "adduser",
            "addgroup", "deluser", "delgroup", "sysctl", "ufw", "firewall-cmd",
            "nft", "iptables", "ip6tables", "ip", "ss", "pkill", "killall",
            "reboot", "shutdown", "sudo", "su", "runuser", "unzip", "id",
            "uname", "openssl", "uuidgen", "sleep",
        )
        deny = (
            "#!/bin/sh\n"
            'printf "UNEXPECTED_COMMAND\\t%s" "${0##*/}" >> "$TRACE"\n'
            'printf "\\t%s" "$@" >> "$TRACE"\n'
            'printf "\\n" >> "$TRACE"\n'
            'printf "unexpected external command: %s\\n" "${0##*/}" >&2\n'
            "exit 97\n"
        )
        for command in blocked:
            self.executable(self.mock_bin / command, deny)
        if JQ:
            (self.mock_bin / "jq").symlink_to(JQ)
        else:
            self.executable(
                self.mock_bin / "jq", "#!" + sys.executable + "\n" + JQ_FALLBACK
            )

    @staticmethod
    def executable(path, content):
        path.write_text(content, encoding="utf-8")
        path.chmod(0o755)

    def fixture(self, name, content):
        path = self.root / name
        path.write_text(content, encoding="utf-8")
        return path

    def calls(self):
        return self.trace.read_text(encoding="utf-8").splitlines()

    def clear_calls(self):
        self.trace.write_text("", encoding="utf-8")

    def bash(self, body, *, env=None):
        shell = r'''
record_call() {
    printf '%s' "$1" >> "$TRACE"
    shift
    if (( $# )); then printf '\t%s' "$@" >> "$TRACE"; fi
    printf '\n' >> "$TRACE"
}
# Source-time mktemp uses an absolute /tmp template in the production script.
# Relocate both source-time and run_quiet files into this test's sandbox.
mktemp() {
    if [[ "${1:-}" == '-d' ]]; then
        command "$TEST_MKTEMP" -d "$TEST_ROOT/source.XXXXXX"
    else
        command "$TEST_MKTEMP" "$TEST_ROOT/command.XXXXXX"
    fi
}
source "$TEST_SCRIPT"
CONF_DIR="$TEST_ROOT/etc/mihomo"
CONF_FILE="$CONF_DIR/config.yaml"
USERS_FILE="$CONF_DIR/users"
INFO_FILE="$CONF_DIR/node-info"
SERVER_ENV="$CONF_DIR/server.env"
CLIENT_DIR="$CONF_DIR/clients"
SNELL_CONF_DIR="$TEST_ROOT/etc/snell"
SNELL_CONF_FILE="$SNELL_CONF_DIR/snell-server.conf"
SERVICE_FILE="$TEST_ROOT/services/mihomo"
SNELL_SERVICE_FILE="$TEST_ROOT/services/snell"
BIN="$TEST_ROOT/bin/mihomo"
SNELL_BIN="$TEST_ROOT/bin/snell-server"
LOG_DIR="$TEST_ROOT/logs"
TUIC_CERT="$CONF_DIR/tuic-cert.pem"
TUIC_KEY="$CONF_DIR/tuic-key.pem"
require_root() { :; }
'''
        process = subprocess.run(
            [BASH, "--noprofile", "--norc", "-c", shell + "\n" + textwrap.dedent(body), "test-installer"],
            cwd=self.root,
            env={**self.env, **(env or {})},
            text=True,
            capture_output=True,
            timeout=15,
        )
        unexpected = [line for line in self.calls() if line.startswith("UNEXPECTED_COMMAND")]
        self.assertEqual(
            unexpected,
            [],
            "A system/network/service command escaped its test mock:\n"
            + "\n".join(unexpected)
            + "\nstdout: " + process.stdout + "\nstderr: " + process.stderr,
        )
        return process

    def assert_ok(self, process):
        self.assertEqual(
            process.returncode, 0,
            "Bash failed:\nstdout: " + process.stdout + "\nstderr: " + process.stderr,
        )

    def assert_failed(self, process, message=None):
        self.assertNotEqual(process.returncode, 0, process.stdout + process.stderr)
        if message:
            self.assertIn(message, process.stderr)


SERVICE_MOCKS = r'''
systemctl() { record_call systemctl "$@"; return "${MOCK_SERVICE_EXIT:-0}"; }
rc-service() { record_call rc-service "$@"; return "${MOCK_SERVICE_EXIT:-0}"; }
rc-update() { record_call rc-update "$@"; return "${MOCK_SERVICE_EXIT:-0}"; }
journalctl() { record_call journalctl "$@"; printf '%s\n' 'journal fixture'; }
'''

ARCH_MOCKS = r'''
uname() { record_call uname "$@"; printf '%s\n' "$KERNEL_ARCH"; }
apk() { record_call apk "$@"; printf '%s\n' "$USER_ARCH"; }
dpkg() { record_call dpkg "$@"; printf '%s\n' "$USER_ARCH"; }
'''

SNELL_MOCKS = r'''
curl() { record_call curl "$@"; return "${MOCK_CURL_EXIT:-0}"; }
unzip() {
    record_call unzip "$@"
    if [[ "${MOCK_UNZIP_EXIT:-0}" != 0 ]]; then return "$MOCK_UNZIP_EXIT"; fi
    printf '%s\n' '#!/bin/sh' \
        'printf "snell-runtime\\t%s\\n" "$*" >> "$TRACE"' \
        '[ "$#" -eq 1 ] && [ "$1" = -v ] || exit 64' \
        'printf "%s\\n" "fixture runtime diagnostic" >&2' \
        'exit "${MOCK_SNELL_EXIT:-0}"'
}
install() {
    record_call install "$@"
    [[ "$1" == -m && "$2" == 0755 && "$4" == "$SNELL_BIN" ]] || return 88
    command cp "$3" "$4"
}
'''


class PlatformTests(BashTestCase):
    def test_sourcing_does_not_dispatch_main(self):
        result = self.bash("printf '%s\\n' source-completed")
        self.assert_ok(result)
        self.assertEqual(result.stdout, "source-completed\n")
        self.assertEqual(self.calls(), [])

    def test_platform_distribution_and_init_paths(self):
        for distribution, init, service_path in (
            ("alpine", "openrc", "/etc/init.d/mihomo"),
            ("debian", "systemd", "/etc/systemd/system/mihomo.service"),
            ("ubuntu", "systemd", "/etc/systemd/system/mihomo.service"),
        ):
            with self.subTest(distribution=distribution):
                release = self.fixture("os-release", f'ID={distribution}\nPRETTY_NAME="Fixture Linux"\n')
                self.clear_calls()
                result = self.bash(r'''
                    uname() { record_call uname "$@"; printf '%s\n' Linux; }
                    detect_platform "$OS_RELEASE"
                    printf '%s|%s|%s|%s|%s|%s\n' "$OS_ID" "$OS_NAME" "$INIT_SYSTEM" "$SERVICE_FILE" "$SNELL_SERVICE_FILE" "$SNELL_BACKEND"
                ''', env={"OS_RELEASE": str(release)})
                self.assert_ok(result)
                snell = service_path.replace("mihomo", "snell")
                backend = "mihomo" if distribution == "alpine" else "standalone"
                self.assertEqual(result.stdout.strip(), f"{distribution}|Fixture Linux|{init}|{service_path}|{snell}|{backend}")
                self.assertEqual(self.calls(), ["uname\t-s"])

    def test_platform_falls_back_to_id_without_pretty_name(self):
        release = self.fixture("os-release", "ID=alpine\n")
        result = self.bash('uname() { echo Linux; }; detect_platform "$OS_RELEASE"; echo "$OS_NAME"', env={"OS_RELEASE": str(release)})
        self.assert_ok(result)
        self.assertEqual(result.stdout.strip(), "alpine")

    def test_platform_rejects_non_linux(self):
        result = self.bash('uname() { echo Darwin; }; detect_platform "$TEST_ROOT/no-release"')
        self.assert_failed(result, "Linux")

    def test_platform_rejects_missing_release(self):
        result = self.bash('uname() { echo Linux; }; detect_platform "$TEST_ROOT/no-release"')
        self.assert_failed(result, "无法读取")

    def test_platform_rejects_unknown_distribution(self):
        release = self.fixture("os-release", "ID=fedora\nPRETTY_NAME=Fedora\n")
        result = self.bash('uname() { echo Linux; }; detect_platform "$OS_RELEASE"', env={"OS_RELEASE": str(release)})
        self.assert_failed(result, "Fedora")

    def test_platform_requires_expected_init_commands(self):
        for distribution, missing in (("debian", "systemctl"), ("ubuntu", "systemctl"), ("alpine", "rc-service"), ("alpine", "rc-update")):
            with self.subTest(distribution=distribution, missing=missing):
                release = self.fixture("os-release", f"ID={distribution}\n")
                result = self.bash(r'''
                    uname() { echo Linux; }
                    command_exists() { [[ "$1" != "$MISSING" ]]; }
                    detect_platform "$OS_RELEASE"
                ''', env={"OS_RELEASE": str(release), "MISSING": missing})
                self.assert_failed(result, "OpenRC" if distribution == "alpine" else "systemd")

    def test_help_returns_before_platform_or_saved_settings(self):
        result = self.bash(r'''
            detect_platform() { record_call forbidden-detect; return 91; }
            refresh_settings() { record_call forbidden-settings; return 92; }
            main --help
        ''')
        self.assert_ok(result)
        self.assertIn("install", result.stdout)
        self.assertEqual(self.calls(), [])

    def test_main_detects_platform_before_loading_settings(self):
        result = self.bash(r'''
            detect_platform() { record_call detect-platform; INIT_SYSTEM=openrc; }
            refresh_settings() { record_call refresh-settings; }
            show_status() { record_call show-status "$INIT_SYSTEM"; }
            main status
        ''')
        self.assert_ok(result)
        self.assertEqual(self.calls(), ["detect-platform", "refresh-settings", "show-status\topenrc"])


class ArchitectureTests(BashTestCase):
    def test_package_architecture_mapping(self):
        cases = (
            ("alpine", "x86_64", "x86_64", "amd64", "amd64"),
            ("alpine", "aarch64", "aarch64", "arm64", "aarch64"),
            ("alpine", "armv7l", "armv7", "armv7", "armv7l"),
            ("alpine", "aarch64", "armv7", "armv7", "armv7l"),
            ("debian", "x86_64", "amd64", "amd64", "amd64"),
            ("debian", "aarch64", "arm64", "arm64", "aarch64"),
            ("debian", "aarch64", "armhf", "armv7", "armv7l"),
            ("ubuntu", "aarch64", "armhf", "armv7", "armv7l"),
            ("ubuntu", "armv7l", "armhf", "armv7", "armv7l"),
        )
        for distribution, kernel, userspace, target, snell in cases:
            with self.subTest(distribution=distribution, kernel=kernel, userspace=userspace):
                self.clear_calls()
                result = self.bash(ARCH_MOCKS + r'''
                    OS_ID="$DISTRIBUTION"
                    detect_arch
                    printf 'RESULT:%s|%s\n' "$TARGET_ARCH" "$SNELL_ARCH"
                ''', env={"DISTRIBUTION": distribution, "KERNEL_ARCH": kernel, "USER_ARCH": userspace})
                self.assert_ok(result)
                self.assertIn(f"RESULT:{target}|{snell}\n", result.stdout)
                package_call = "apk\t--print-arch" if distribution == "alpine" else "dpkg\t--print-architecture"
                self.assertEqual(self.calls(), ["uname\t-m", package_call])

    def test_kernel_architecture_is_fallback_when_dpkg_is_unavailable(self):
        for kernel, target in (("x86_64", "amd64"), ("aarch64", "arm64"), ("armv7l", "armv7"), ("armv8l", "armv7")):
            with self.subTest(kernel=kernel):
                result = self.bash(ARCH_MOCKS + r'''
                    OS_ID=debian
                    command_exists() { [[ "$1" != dpkg ]]; }
                    detect_arch
                    printf 'RESULT:%s\n' "$TARGET_ARCH"
                ''', env={"KERNEL_ARCH": kernel, "USER_ARCH": "should-not-be-used"})
                self.assert_ok(result)
                self.assertIn(f"RESULT:{target}\n", result.stdout)

    def test_unsupported_package_architecture_fails_instead_of_using_kernel(self):
        for distribution, userspace in (("alpine", "x86"), ("alpine", "armhf"), ("debian", "i386"), ("ubuntu", "riscv64"), ("alpine", "ppc64le")):
            with self.subTest(distribution=distribution, userspace=userspace):
                result = self.bash(ARCH_MOCKS + 'OS_ID="$DISTRIBUTION"; detect_arch', env={"DISTRIBUTION": distribution, "KERNEL_ARCH": "aarch64", "USER_ARCH": userspace})
                self.assert_failed(result, userspace)

    def test_package_architecture_query_failure_is_not_ignored(self):
        for distribution in ("alpine", "debian"):
            with self.subTest(distribution=distribution):
                result = self.bash(r'''
                    OS_ID="$DISTRIBUTION"
                    uname() { echo aarch64; }
                    apk() { echo 'apk fixture failure' >&2; return 17; }
                    dpkg() { echo 'dpkg fixture failure' >&2; return 18; }
                    detect_arch
                ''', env={"DISTRIBUTION": distribution})
                self.assert_failed(result, "fixture failure")


class AssetSelectionTests(BashTestCase):
    version = "v1.19.0"

    def select(self, architecture, names):
        release = {"tag_name": self.version, "assets": [
            {"name": name, "browser_download_url": "https://downloads.invalid/" + name}
            for name in names
        ]}
        return self.bash('TARGET_ARCH="$TEST_ARCH"; MIHOMO_VERSION="$TEST_VERSION"; RELEASE_JSON="$TEST_RELEASE"; select_mihomo_asset', env={"TEST_ARCH": architecture, "TEST_VERSION": self.version, "TEST_RELEASE": json.dumps(release)})

    def name(self, variant):
        return f"mihomo-linux-{variant}-{self.version}.gz"

    def test_amd64_prefers_compatible_over_v1_baseline_and_v3(self):
        result = self.select("amd64", [self.name(variant) for variant in ("amd64-v3", "arm64", "amd64", "amd64-v1", "amd64-compatible")])
        self.assert_ok(result)
        self.assertEqual(result.stdout.strip(), self.name("amd64-compatible"))

    def test_amd64_prefers_v1_then_plain_baseline(self):
        for variants, expected in ((("amd64-v3", "amd64", "amd64-v1"), "amd64-v1"), (("amd64-v3", "amd64"), "amd64")):
            with self.subTest(variants=variants):
                result = self.select("amd64", [self.name(variant) for variant in variants])
                self.assert_ok(result)
                self.assertEqual(result.stdout.strip(), self.name(expected))

    def test_amd64_never_falls_back_to_v2_or_v3(self):
        result = self.select("amd64", [self.name("amd64-v2"), self.name("amd64-v3"), self.name("arm64-v8")])
        self.assert_failed(result)
        self.assertEqual(result.stdout, "")

    def test_architecture_and_release_name_must_match_exactly(self):
        for architecture in ("amd64", "arm64", "armv7"):
            with self.subTest(architecture=architecture):
                almost = self.name(architecture)
                result = self.select(architecture, [almost + ".sha256", almost.replace("linux", "darwin"), almost.replace(self.version, "v1.19.01"), "prefix-" + almost, "mihomo-linux-armv7l-v1.19.0.gz"])
                self.assert_failed(result)
                self.assertEqual(result.stdout, "")

    def test_arm64_v8_is_preferred_over_plain_arm64_and_armv7(self):
        result = self.select("arm64", [self.name(variant) for variant in ("armv7", "arm64", "arm64-v8")])
        self.assert_ok(result)
        self.assertEqual(result.stdout.strip(), self.name("arm64-v8"))

    def test_arm64_plain_baseline_is_supported(self):
        result = self.select("arm64", [self.name("armv7"), self.name("arm64")])
        self.assert_ok(result)
        self.assertEqual(result.stdout.strip(), self.name("arm64"))

    def test_armv7_does_not_select_other_arm_variants(self):
        result = self.select("armv7", [self.name(variant) for variant in ("arm64-v8", "armv7l", "armv6", "armv7")])
        self.assert_ok(result)
        self.assertEqual(result.stdout.strip(), self.name("armv7"))

    def test_empty_release_or_unknown_architecture_fails(self):
        for architecture in ("amd64", "arm64", "armv7", "mips64"):
            with self.subTest(architecture=architecture):
                result = self.select(architecture, [])
                self.assert_failed(result)
                self.assertEqual(result.stdout, "")

    def test_python_jq_fallback_also_runs_real_selection_logic(self):
        # Keep the fallback exercised even on development hosts with real jq.
        jq_path = self.mock_bin / "jq"
        if jq_path.is_symlink():
            jq_path.unlink()
        self.executable(jq_path, "#!" + sys.executable + "\n" + JQ_FALLBACK)
        result = self.select("amd64", [self.name("amd64-v3"), self.name("amd64"), self.name("amd64-compatible")])
        self.assert_ok(result)
        self.assertEqual(result.stdout.strip(), self.name("amd64-compatible"))


class ServiceTests(BashTestCase):
    def test_actions_route_to_selected_init(self):
        for init, command in (("openrc", "rc-service"), ("systemd", "systemctl")):
            with self.subTest(init=init):
                self.clear_calls()
                result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM="$TEST_INIT"; service_action restart mihomo; service_action stop snell', env={"TEST_INIT": init})
                self.assert_ok(result)
                expected = [f"{command}\tmihomo\trestart", f"{command}\tsnell\tstop"] if init == "openrc" else [f"{command}\trestart\tmihomo", f"{command}\tstop\tsnell"]
                self.assertEqual(self.calls(), expected)

    def test_action_failure_propagates_and_shows_command_error(self):
        for init in ("openrc", "systemd"):
            with self.subTest(init=init):
                result = self.bash(SERVICE_MOCKS + r'''
                    INIT_SYSTEM="$TEST_INIT"
                    systemctl() { echo 'fixture service error' >&2; return 3; }
                    rc-service() { echo 'fixture service error' >&2; return 3; }
                    service_action restart mihomo
                ''', env={"TEST_INIT": init})
                self.assert_failed(result, "fixture service error")

    def test_active_checks_route_and_propagate_status(self):
        for init in ("openrc", "systemd"):
            for status in (0, 3):
                with self.subTest(init=init, status=status):
                    self.clear_calls()
                    result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM="$TEST_INIT"; service_is_active snell', env={"TEST_INIT": init, "MOCK_SERVICE_EXIT": str(status)})
                    self.assertEqual(result.returncode, status, result.stderr)
                    expected = "rc-service\tsnell\tstatus" if init == "openrc" else "systemctl\tis-active\t--quiet\tsnell"
                    self.assertEqual(self.calls(), [expected])
                    self.assertEqual(result.stdout, "")

    def test_enable_routes_to_openrc_default_runlevel_or_systemd(self):
        for init, expected in (("openrc", "rc-update\tadd\tmihomo\tdefault"), ("systemd", "systemctl\tenable\tmihomo")):
            with self.subTest(init=init):
                self.clear_calls()
                result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM="$TEST_INIT"; service_enable mihomo', env={"TEST_INIT": init})
                self.assert_ok(result)
                self.assertEqual(self.calls(), [expected])

    def test_enable_failure_is_not_hidden(self):
        result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM=openrc; service_enable snell', env={"MOCK_SERVICE_EXIT": "4"})
        self.assert_failed(result, "snell")

    def test_disable_routes_to_selected_init(self):
        for init, expected in (("openrc", ["rc-service\tsnell\tstop", "rc-update\tdel\tsnell\tdefault"]), ("systemd", ["systemctl\tdisable\t--now\tsnell"])):
            with self.subTest(init=init):
                self.clear_calls()
                result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM="$TEST_INIT"; service_exists() { return 0; }; service_disable snell', env={"TEST_INIT": init})
                self.assert_ok(result)
                self.assertEqual(self.calls(), expected)

    def test_openrc_logs_tail_local_file_without_journal(self):
        self.fixture("logs/mihomo.log", "line one\nline two\nline three\n")
        result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM=openrc; service_logs mihomo 2')
        self.assert_ok(result)
        self.assertEqual(result.stdout, "line two\nline three\n")
        self.assertEqual(self.calls(), [])

    def test_openrc_missing_logs_are_informative(self):
        result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM=openrc; service_logs snell')
        self.assert_ok(result)
        self.assertIn("snell", result.stdout)
        self.assertIn(str(self.root / "logs/snell.log"), result.stdout)
        self.assertEqual(self.calls(), [])

    def test_systemd_logs_use_requested_or_default_line_count(self):
        result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM=systemd; service_logs mihomo 7; service_logs snell')
        self.assert_ok(result)
        self.assertEqual(self.calls(), ["journalctl\t-u\tmihomo\t--no-pager\t-n\t7", "journalctl\t-u\tsnell\t--no-pager\t-n\t30"])
        self.assertEqual(result.stdout, "journal fixture\njournal fixture\n")

    def assert_openrc_script(self, unit, binary, args, user):
        service = self.root / "services" / unit
        self.assertTrue(os.access(service, os.X_OK))
        content = service.read_text(encoding="utf-8")
        self.assertTrue(content.startswith("#!/sbin/openrc-run\n"))
        for interpreter in (BASH, SH):
            parsed = subprocess.run([interpreter, "-n", str(service)], capture_output=True, text=True, timeout=10, env=self.env)
            self.assertEqual(parsed.returncode, 0, parsed.stderr)
        self.clear_calls()
        loaded = self.bash(r'''
            need() { record_call need "$@"; }
            after() { record_call after "$@"; }
            checkpath() { record_call checkpath "$@"; }
            source "$GENERATED_SERVICE"
            printf '%s|%s|%s|%s|%s|%s\n' "$supervisor" "$command" "$command_args" "$command_user" "$output_log" "$error_log"
            depend
            start_pre
        ''', env={"GENERATED_SERVICE": str(service)})
        self.assert_ok(loaded)
        log = str(self.root / "logs" / f"{unit}.log")
        self.assertEqual(loaded.stdout.strip(), f"supervise-daemon|{self.root}/bin/{binary}|{args}|{user}|{log}|{log}")
        self.assertEqual(self.calls(), ["need\tnet", "after\tfirewall", f"checkpath\t--directory\t--mode\t0755\t--owner\troot:root\t{self.root}/logs", f"checkpath\t--file\t--mode\t0640\t--owner\t{user}\t{log}"])

    def test_create_openrc_services_only_registers_mihomo_for_native_snell(self):
        result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM=openrc; SNELL_BACKEND=mihomo; service_exists() { return 1; }; create_services')
        self.assert_ok(result)
        self.assertEqual(self.calls(), ["rc-update\tadd\tmihomo\tdefault"])
        self.assertFalse((self.root / "services/snell").exists())
        self.assert_openrc_script("mihomo", "mihomo", f"-d {self.root}/etc/mihomo -f {self.root}/etc/mihomo/config.yaml", "mihomo:mihomo")

    def test_openrc_migration_disables_legacy_standalone_snell(self):
        legacy = self.fixture("services/snell", "legacy standalone service\n")
        result = self.bash(SERVICE_MOCKS + r'''
            INIT_SYSTEM=openrc; SNELL_BACKEND=mihomo
            service_exists() { [[ "$1" == snell ]]; }
            create_services
        ''')
        self.assert_ok(result)
        self.assertEqual(self.calls(), ["rc-service\tsnell\tstop", "rc-update\tdel\tsnell\tdefault", "rc-update\tadd\tmihomo\tdefault"])
        self.assertEqual(legacy.read_text(encoding="utf-8"), "legacy standalone service\n")
        self.assertTrue((self.root / "services/mihomo").is_file())

    def test_generic_openrc_generator_produces_valid_snell_service(self):
        result = self.bash(SERVICE_MOCKS + r'''
            INIT_SYSTEM=openrc
            create_openrc_service snell "$SNELL_BIN" "-c $SNELL_CONF_FILE" root:root "$SNELL_SERVICE_FILE"
        ''')
        self.assert_ok(result)
        self.assertEqual(self.calls(), ["rc-update\tadd\tsnell\tdefault"])
        self.assert_openrc_script("snell", "snell-server", f"-c {self.root}/etc/snell/snell-server.conf", "root:root")

    def test_create_systemd_services_reload_and_enable_both_units(self):
        result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM=systemd; create_services')
        self.assert_ok(result)
        self.assertEqual(self.calls(), ["systemctl\tdaemon-reload", "systemctl\tenable\tmihomo", "systemctl\tdaemon-reload", "systemctl\tenable\tsnell"])
        mihomo = (self.root / "services/mihomo").read_text(encoding="utf-8")
        snell = (self.root / "services/snell").read_text(encoding="utf-8")
        self.assertIn(f"ExecStart={self.root}/bin/mihomo -d {self.root}/etc/mihomo -f {self.root}/etc/mihomo/config.yaml", mihomo)
        self.assertIn(f"ExecStart={self.root}/bin/snell-server -c {self.root}/etc/snell/snell-server.conf", snell)
        self.assertIn("User=mihomo", mihomo)
        self.assertIn("WantedBy=multi-user.target", snell)


class SnellInstallTests(BashTestCase):
    def test_download_url_uses_each_snell_architecture(self):
        for architecture in ("amd64", "aarch64", "armv7l"):
            with self.subTest(architecture=architecture):
                self.clear_calls()
                result = self.bash(SNELL_MOCKS + 'SNELL_ARCH="$TEST_ARCH"; SNELL_VERSION=5.0.1; install_snell', env={"TEST_ARCH": architecture})
                self.assert_ok(result)
                calls = self.calls()
                self.assertIn(f"https://dl.nssurge.com/snell/snell-server-v5.0.1-linux-{architecture}.zip", calls[0])
                self.assertIn("unzip\t-p\t", calls[1])
                self.assertTrue(calls[1].endswith("\tsnell-server"))
                self.assertEqual(calls[2], "snell-runtime\t-v")
                self.assertTrue(calls[3].startswith("install\t-m\t0755\t"))
                self.assertTrue((self.root / "bin/snell-server").is_file())

    def test_explicit_download_url_is_respected(self):
        url = "https://fixtures.invalid/snell-custom.zip"
        result = self.bash(SNELL_MOCKS + 'SNELL_ARCH=armv7l; install_snell', env={"SNELL_URL": url})
        self.assert_ok(result)
        self.assertIn(url, self.calls()[0])
        self.assertNotIn("dl.nssurge.com", self.calls()[0])

    def test_runtime_check_failure_prevents_install_and_preserves_existing_binary(self):
        installed = self.fixture("bin/snell-server", "existing binary must survive\n")
        result = self.bash(SNELL_MOCKS + 'SNELL_ARCH=aarch64; install_snell', env={"MOCK_SNELL_EXIT": "126"})
        self.assert_failed(result, "fixture runtime diagnostic")
        self.assertIn("Snell", result.stderr)
        self.assertIn("snell-runtime\t-v", self.calls())
        self.assertFalse(any(call.startswith("install\t") for call in self.calls()))
        self.assertEqual(installed.read_text(encoding="utf-8"), "existing binary must survive\n")

    def test_download_failure_prevents_extraction_and_install(self):
        result = self.bash(SNELL_MOCKS + 'SNELL_ARCH=amd64; install_snell', env={"MOCK_CURL_EXIT": "22"})
        self.assert_failed(result, "Snell")
        self.assertEqual(len(self.calls()), 1)
        self.assertTrue(self.calls()[0].startswith("curl\t"))
        self.assertFalse((self.root / "bin/snell-server").exists())

    def test_bad_archive_prevents_runtime_check_and_install(self):
        result = self.bash(SNELL_MOCKS + 'SNELL_ARCH=amd64; install_snell', env={"MOCK_UNZIP_EXIT": "9"})
        self.assert_failed(result, "Snell")
        self.assertEqual(len(self.calls()), 2)
        self.assertTrue(self.calls()[1].startswith("unzip\t"))
        self.assertFalse((self.root / "bin/snell-server").exists())


class PortAndOutputTests(BashTestCase):
    def test_port_checks_use_tcp_or_udp_socket_flags(self):
        for protocol, flags in (("tcp", "-lntH"), ("udp", "-lnuH")):
            with self.subTest(protocol=protocol):
                self.clear_calls()
                result = self.bash(r'''
                    ss() { record_call ss "$@"; printf '%s\n' "$SOCKETS"; }
                    port_is_available 443 "$TEST_PROTOCOL"
                ''', env={"TEST_PROTOCOL": protocol, "SOCKETS": "LISTEN 0 128 127.0.0.1:1443 0.0.0.0:*\nLISTEN 0 128 [::]:8443 [::]:*"})
                self.assert_ok(result)
                self.assertEqual(self.calls(), ["ss\t" + flags])

    def test_occupied_ipv4_and_ipv6_ports_fail_for_tcp_and_udp(self):
        for protocol in ("tcp", "udp"):
            for address in ("0.0.0.0:443", "[::]:443", "*:443", "127.0.0.1:443"):
                with self.subTest(protocol=protocol, address=address):
                    result = self.bash(r'''
                        ss() { printf '%s\n' "$SOCKETS"; }
                        port_is_available 443 "$TEST_PROTOCOL"
                    ''', env={"TEST_PROTOCOL": protocol, "SOCKETS": f"UNCONN 0 0 {address} 0.0.0.0:*"})
                    self.assert_failed(result)

    def test_empty_socket_table_means_available_and_tcp_is_default(self):
        result = self.bash('ss() { record_call ss "$@"; }; port_is_available 23456')
        self.assert_ok(result)
        self.assertEqual(self.calls(), ["ss\t-lntH"])

    def test_ss_failure_does_not_mean_available_even_with_empty_output(self):
        for protocol in ("tcp", "udp"):
            with self.subTest(protocol=protocol):
                result = self.bash('ss() { return 2; }; port_is_available 23456 "$TEST_PROTOCOL"', env={"TEST_PROTOCOL": protocol})
                self.assert_failed(result, "无法读取监听端口")

    def test_socket_check_does_not_match_remote_port_or_prefix(self):
        result = self.bash(r'''
            ss() { printf '%s\n' 'LISTEN 0 128 0.0.0.0:1443 127.0.0.1:443'; }
            port_is_available 443 tcp
        ''')
        self.assert_ok(result)

    def test_run_quiet_hides_success_output(self):
        result = self.bash(r'''
            success() { echo 'verbose stdout'; echo 'verbose stderr' >&2; }
            run_quiet fixture success
            echo completed
        ''')
        self.assert_ok(result)
        self.assertEqual(result.stdout, "completed\n")
        self.assertEqual(result.stderr, "")
        self.assertEqual(list(self.root.glob("command.*")), [])

    def test_run_quiet_failure_shows_label_stdout_and_stderr(self):
        result = self.bash(r'''
            failure() { echo 'fixture package stdout'; echo 'fixture network cause' >&2; return 23; }
            run_quiet fixture-operation failure
        ''')
        self.assert_failed(result, "fixture-operation")
        self.assertIn("fixture package stdout", result.stderr)
        self.assertIn("fixture network cause", result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(list(self.root.glob("command.*")), [])

    def test_run_quiet_failure_limits_output_to_final_twenty_lines(self):
        result = self.bash(r'''
            failure() { local i; for i in {1..25}; do printf 'fixture-line-%02d\n' "$i"; done; return 5; }
            run_quiet bounded-output failure
        ''')
        self.assert_failed(result)
        self.assertNotIn("fixture-line-05", result.stderr)
        self.assertIn("fixture-line-06", result.stderr)
        self.assertIn("fixture-line-25", result.stderr)

    def test_status_shows_ports_without_leaking_saved_node_links_or_secrets(self):
        secret = "never-print-this-credential"
        self.fixture("etc/mihomo/node-info", f"vless://{secret}\ntuic://{secret}\npsk={secret}\n")
        result = self.bash(SERVICE_MOCKS + r'''
            INIT_SYSTEM=openrc
            PORT=23456; TUIC_PORT=23457; SNELL_PORT=23458
            TUIC_PASSWORD="$SECRET"; SNELL_PSK="$SECRET"; PRIVATE_KEY="$SECRET"
            service_exists() { return 0; }
            ss() { record_call ss "$@"; }
            show_nodes() { printf '%s\n' "$SECRET"; }
            make_vless_uri() { printf 'vless://%s\n' "$SECRET"; }
            make_tuic_uri() { printf 'tuic://%s\n' "$SECRET"; }
            make_snell_line() { printf 'psk=%s\n' "$SECRET"; }
            show_status
        ''', env={"SECRET": secret})
        self.assert_ok(result)
        output = result.stdout + result.stderr
        for unexpected in (secret, "vless://", "tuic://", "psk=", "PRIVATE_KEY="):
            self.assertNotIn(unexpected, output)
        for expected in ("mihomo", "Snell", "VLESS", "TUIC", "23456", "23457", "23458", "info", "diagnose"):
            self.assertIn(expected, result.stdout)
        self.assertEqual(self.calls(), ["rc-service\tmihomo\tstatus", "rc-service\tsnell\tstatus", "ss\t-lntpH", "ss\t-lunpH", "ss\t-lntpH"])


NODE_SETTINGS = r'''
MIHOMO_VERSION=v1.19.34
PORT=23456; TUIC_PORT=23457; SNELL_PORT=23458
PUBLIC_IPV4=203.0.113.7
PUBLIC_IPV6="${TEST_IPV6:-}"
DEFAULT_USERNAME=fixture-user
DEFAULT_UUID=11111111-2222-4333-8444-555555555555
TUIC_UUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee
TUIC_PASSWORD=fixture-tuic-password
SNELL_PSK=fixture-snell-psk
PRIVATE_KEY=fixture-private-key
PUBLIC_KEY=fixture-public-key
SHORT_ID=0123456789abcdef
SNELL_BACKEND="${TEST_BACKEND:-standalone}"
chown() { record_call chown "$@"; }
'''


class ConfigurationAndFlowTests(BashTestCase):
    def node_users(self):
        self.fixture("etc/mihomo/users", "fixture-user|11111111-2222-4333-8444-555555555555\nsecond-user|99999999-8888-4777-8666-555555555555\n\n")

    def test_write_config_selects_ipv4_or_dual_stack_listener_addresses(self):
        self.node_users()
        for ipv6, address in (("", "0.0.0.0"), ("2001:db8::7", "::")):
            with self.subTest(ipv6=ipv6):
                result = self.bash(NODE_SETTINGS + "write_config", env={"TEST_IPV6": ipv6})
                self.assert_ok(result)
                config = self.root / "etc/mihomo/config.yaml"
                content = config.read_text(encoding="utf-8")
                self.assertEqual(content.count(f'    listen: "{address}"'), 2)
                self.assertIn("username: fixture-user", content)
                self.assertIn("username: second-user", content)
                self.assertIn("type: vless", content)
                self.assertIn("type: tuic", content)
                self.assertNotIn("type: snell", content)
                self.assertEqual(config.stat().st_mode & 0o777, 0o600)

    def test_native_snell_is_written_as_mihomo_v5_udp_listener(self):
        self.node_users()
        for ipv6, address in (("", "0.0.0.0"), ("2001:db8::7", "::")):
            with self.subTest(ipv6=ipv6):
                result = self.bash(NODE_SETTINGS + "write_config", env={"TEST_BACKEND": "mihomo", "TEST_IPV6": ipv6})
                self.assert_ok(result)
                content = (self.root / "etc/mihomo/config.yaml").read_text(encoding="utf-8")
                self.assertEqual(content.count(f'    listen: "{address}"'), 3)
                self.assertEqual(content.count("type: snell"), 1)
                snell = content.split("  - name: snell\n", 1)[1]
                for expected in ("type: snell", "port: 23458", 'psk: "fixture-snell-psk"', "version: 5", "udp: true"):
                    self.assertIn(expected, snell)
                self.assertNotIn("obfs", snell)

    def test_generated_client_ipv6_link_has_plain_brackets_and_valid_json(self):
        self.node_users()
        result = self.bash(NODE_SETTINGS + "generate_client_configs", env={"TEST_IPV6": "2001:db8::7"})
        self.assert_ok(result)
        client_dir = self.root / "etc/mihomo/clients"
        uri = (client_dir / "vless-ipv6-uri.txt").read_text(encoding="utf-8")
        self.assertIn("@[2001:db8::7]:23456?", uri)
        self.assertNotIn("\\[", uri)
        self.assertNotIn("\\]", uri)
        sing_box = json.loads((client_dir / "sing-box.json").read_text(encoding="utf-8"))
        self.assertEqual(sing_box["outbounds"][0]["server"], "203.0.113.7")
        self.assertEqual(sing_box["outbounds"][0]["server_port"], 23456)
        for generated in client_dir.iterdir():
            self.assertEqual(generated.stat().st_mode & 0o777, 0o600)

    def test_install_summary_includes_plaintext_protocol_links_and_ipv6(self):
        for ipv6 in ("", "2001:db8::7"):
            with self.subTest(ipv6=ipv6):
                result = self.bash(NODE_SETTINGS + r'''
                    unit_state() { echo running; }
                    init_ui
                    show_install_summary
                ''', env={"TEST_IPV6": ipv6})
                self.assert_ok(result)
                self.assertIn("vless://11111111-2222-4333-8444-555555555555@203.0.113.7:23456?", result.stdout)
                self.assertIn("tuic://aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee:fixture-tuic-password@203.0.113.7:23457?", result.stdout)
                self.assertIn("mihomo-snell = snell, 203.0.113.7, 23458, psk=fixture-snell-psk, version=5", result.stdout)
                self.assertNotIn("\x1b[", result.stdout)
                self.assertNotIn("\\[", result.stdout)
                self.assertNotIn("\\]", result.stdout)
                if ipv6:
                    self.assertIn("@[2001:db8::7]:23456?", result.stdout)
                else:
                    self.assertNotIn("IPv6", result.stdout)

    def test_native_snell_status_reuses_mihomo_service(self):
        result = self.bash(SERVICE_MOCKS + NODE_SETTINGS + r'''
            INIT_SYSTEM=openrc
            service_exists() { return 0; }
            ss() { record_call ss "$@"; }
            show_status
        ''', env={"TEST_BACKEND": "mihomo"})
        self.assert_ok(result)
        self.assertIn("mihomo 内置", result.stdout)
        self.assertEqual(self.calls()[:2], ["rc-service\tmihomo\tstatus", "rc-service\tmihomo\tstatus"])
        self.assertFalse(any("\tsnell\t" in call for call in self.calls()))
        self.assertNotIn("vless://", result.stdout)
        self.assertNotIn("fixture-snell-psk", result.stdout)

    def test_native_snell_start_does_not_launch_standalone_service(self):
        result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM=openrc; SNELL_BACKEND=mihomo; start_snell')
        self.assert_ok(result)
        self.assertEqual(self.calls(), [])

    def test_native_install_skips_snell_download_before_configuration(self):
        for backend in ("mihomo", "standalone"):
            with self.subTest(backend=backend):
                self.clear_calls()
                result = self.bash(r'''
                    SNELL_BACKEND="$TEST_BACKEND"
                    check_os() { :; }
                    detect_arch() { :; }
                    install_dependencies() { :; }
                    get_mihomo_release() { :; }
                    download_mihomo() { record_call download-mihomo; }
                    install_snell() { record_call download-snell; }
                    # End before any account/configuration/network changes.
                    create_system_user() { record_call reached-preparation; exit 0; }
                    install_all
                ''', env={"TEST_BACKEND": backend})
                self.assert_ok(result)
                expected = ["download-mihomo"]
                if backend == "standalone":
                    expected.append("download-snell")
                self.assertEqual(self.calls(), expected + ["reached-preparation"])

    def test_dependency_install_uses_distribution_package_manager(self):
        for distribution in ("alpine", "debian", "ubuntu"):
            with self.subTest(distribution=distribution):
                self.clear_calls()
                result = self.bash(r'''
                    OS_ID="$DISTRIBUTION"
                    apk() { record_call apk "$@"; }
                    apt-get() { record_call apt-get "$@"; }
                    install_dependencies
                ''', env={"DISTRIBUTION": distribution})
                self.assert_ok(result)
                calls = self.calls()
                if distribution == "alpine":
                    self.assertEqual(len(calls), 1)
                    self.assertTrue(calls[0].startswith("apk\tadd\t--no-cache\t"))
                    self.assertNotIn("gcompat", calls[0])
                    self.assertNotIn("libstdc++", calls[0])
                else:
                    self.assertEqual(len(calls), 2)
                    self.assertEqual(calls[0], "apt-get\tupdate\t-qq")
                    self.assertTrue(calls[1].startswith("apt-get\tinstall\t-y\t-qq\t"))

    def test_run_action_stops_on_failure_and_returns_to_menu(self):
        result = self.bash(r'''
            broken_action() { echo action-started; false; echo must-not-run; }
            run_action broken_action
            [[ -d "$TMP_DIR" ]]
            echo returned-to-menu
        ''')
        self.assert_ok(result)
        self.assertEqual(result.stdout, "action-started\nreturned-to-menu\n")
        self.assertIn("退出码 1", result.stderr)
        self.assertNotIn("must-not-run", result.stdout)

    def test_run_action_handles_exit_and_success_without_exiting_menu(self):
        result = self.bash(r'''
            exits_action() { exit 42; }
            successful_action() { echo action-succeeded; }
            run_action exits_action
            run_action successful_action
            echo returned-to-menu
        ''')
        self.assert_ok(result)
        self.assertEqual(result.stdout, "action-succeeded\nreturned-to-menu\n")
        self.assertIn("退出码 42", result.stderr)

    def test_disable_nonexistent_service_is_noop(self):
        result = self.bash(SERVICE_MOCKS + 'INIT_SYSTEM=openrc; service_exists() { return 1; }; service_disable snell')
        self.assert_ok(result)
        self.assertEqual(self.calls(), [])


LISTENER_MOCKS = r'''
ss() {
    record_call ss "$@"
    case "$1" in
        -lntH|-lntpH) printf '%s\n' "$TCP_SOCKETS" ;;
        -lnuH|-lunpH) printf '%s\n' "$UDP_SOCKETS" ;;
        *) return 64 ;;
    esac
}
sleep() { record_call sleep "$@"; }
service_logs() { record_call service_logs "$@"; echo 'fixture service logs'; }
'''


class ListenerVerificationTests(BashTestCase):
    def socket_fixture(self, missing=None, backend="mihomo"):
        tcp = [
            f"LISTEN 0 128 0.0.0.0:{port} 0.0.0.0:*"
            for port in (23456, 23458) if port != missing
        ]
        udp = [] if missing == 23457 else ["UNCONN 0 0 0.0.0.0:23457 0.0.0.0:*"]
        return {"TCP_SOCKETS": "\n".join(tcp), "UDP_SOCKETS": "\n".join(udp), "TEST_BACKEND": backend}

    def test_all_three_protocol_listeners_pass_without_waiting(self):
        result = self.bash(NODE_SETTINGS + LISTENER_MOCKS + "verify_listeners", env=self.socket_fixture())
        self.assert_ok(result)
        self.assertIn("监听正常", result.stdout)
        self.assertEqual(self.calls(), ["ss\t-lntH", "ss\t-lnuH", "ss\t-lntH"])

    def test_missing_any_listener_retries_then_fails_without_summary(self):
        for backend in ("mihomo", "standalone"):
            for missing in (23456, 23457, 23458):
                with self.subTest(backend=backend, missing=missing):
                    self.clear_calls()
                    result = self.bash(NODE_SETTINGS + LISTENER_MOCKS + r'''
                        verify_listeners
                        show_install_summary
                    ''', env=self.socket_fixture(missing, backend))
                    self.assert_failed(result, "部分协议端口未监听")
                    self.assertNotIn("安装完成", result.stdout)
                    self.assertEqual(self.calls().count("sleep\t1"), 5)
                    self.assertIn("service_logs\tmihomo", self.calls())
                    if backend == "standalone":
                        self.assertIn("service_logs\tsnell", self.calls())
                    else:
                        self.assertNotIn("service_logs\tsnell", self.calls())

    def test_install_all_cannot_report_success_when_a_listener_is_missing(self):
        result = self.bash(NODE_SETTINGS + LISTENER_MOCKS + r'''
            # Retain the real install_all control flow and real final socket
            # verification; replace every mutating preparation step.
            for helper in check_os detect_arch install_dependencies \
                get_mihomo_release download_mihomo install_snell \
                create_system_user detect_ipv4 detect_ipv6 select_port \
                select_aux_port check_port generate_aux_credentials \
                generate_reality_keypair generate_short_id initialize_user \
                configure_network configure_bbr write_config validate_config \
                write_snell_config generate_client_configs save_info \
                create_services configure_firewall start_mihomo start_snell; do
                eval "$helper() { :; }"
            done
            service_exists() { return 1; }
            pkill() { record_call pkill "$@"; }
            install_all
        ''', env=self.socket_fixture(missing=23457))
        self.assert_failed(result, "部分协议端口未监听")
        self.assertNotIn("安装完成", result.stdout)
        self.assertEqual(self.calls().count("sleep\t1"), 6)
        self.assertIn("pkill\t-x\tmihomo", self.calls())
        self.assertIn("pkill\t-x\tsnell-server", self.calls())


if __name__ == "__main__":
    unittest.main()

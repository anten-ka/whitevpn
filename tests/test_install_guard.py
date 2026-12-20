import os
import pty
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import Optional

REPO_ROOT = Path(__file__).resolve().parent.parent
INSTALL_SH = REPO_ROOT / "install.sh"
MANAGE_SH = REPO_ROOT / "manage.sh"

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def strip_ansi(text: str) -> str:
    return ANSI_RE.sub("", text)


def normalize_ws(text: str) -> str:
    return " ".join(text.split())


def make_stub_bin(directory: Path) -> Path:
    bin_dir = directory / "bin"
    bin_dir.mkdir()
    marker = directory / "forbidden_called.log"
    for cmd in ("apt-get", "dpkg", "iptables", "ipset", "systemctl", "unbound"):
        script = bin_dir / cmd
        script.write_text(
            f"#!/bin/bash\necho '{cmd} $*' >> '{marker}'\nexit 99\n",
            encoding="utf-8",
        )
        script.chmod(script.stat().st_mode | stat.S_IEXEC)
    return bin_dir


class InstallGuardTests(unittest.TestCase):
    def _run_install(
        self,
        args=(),
        env_extra=None,
        stdin_text=None,
        guard_only=True,
        stub_bin: Optional[Path] = None,
    ):
        env = os.environ.copy()
        env.pop("WHITEVPN_ROOT", None)
        env.pop("WHITEVPN_ASSUME_YES", None)
        env.pop("WHITEVPN_GUARD_ONLY", None)
        if guard_only:
            env["WHITEVPN_GUARD_ONLY"] = "1"
        if stub_bin is not None:
            env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(INSTALL_SH), *args],
            env=env,
            input=stdin_text,
            text=True,
            capture_output=True,
            timeout=15,
        )

    def test_scripts_syntax_and_utf8(self):
        shells = ["bash"]
        if Path("/bin/bash").is_file() and shutil.which("bash") != "/bin/bash":
            shells.append("/bin/bash")
        for script in (INSTALL_SH, MANAGE_SH, REPO_ROOT / "docker_rules.sh"):
            raw = script.read_bytes()
            raw.decode("utf-8")  # raises UnicodeDecodeError if not valid UTF-8
            for shell in shells:
                with self.subTest(script=script.name, shell=shell):
                    res = subprocess.run(
                        [shell, "-n", str(script)], text=True, capture_output=True, timeout=10
                    )
                    self.assertEqual(
                        res.returncode, 0, msg=f"{shell} -n failed for {script}: {res.stderr}"
                    )

    def test_warning_banner_shown_without_vpn_services(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "fake_root"
            root.mkdir()
            stub_bin = make_stub_bin(Path(tmp))
            res = self._run_install(env_extra={"WHITEVPN_ROOT": str(root)}, stub_bin=stub_bin)
            out = strip_ansi(res.stdout)

            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertIn("ОГРАНИЧИТЕЛЬ", out)
            self.assertIn("БЛОКИРУЕТ", out)
            self.assertIn("Instagram", out)
            self.assertIn("ChatGPT", out)
            self.assertIn("Discord", out)
            self.assertIn("X", out)
            self.assertIn("YouTube", out)
            self.assertIn("Telegram", out)
            self.assertIn("НЕ обход «белых списков» операторов связи", out)
            self.assertIn("goKaskad K-3", out)
            self.assertNotIn("Обнаружены установленные VPN-сервисы", out)
            self.assertIn("[guard-only]", out)
            self.assertFalse((Path(tmp) / "forbidden_called.log").exists())

    def test_detects_each_vpn_path_and_aborts_on_default_no(self):
        cases = [
            ("opt/goamnezia", True, "goAmnezia (/opt/goamnezia)"),
            ("opt/govless", True, "goVLESS (/opt/govless)"),
            ("etc/x-ui/x-ui.db", False, "3X-UI (/etc/x-ui/x-ui.db)"),
            ("etc/kaskad", True, "goKaskad K-3 (/etc/kaskad)"),
        ]
        for rel_path, is_dir, expected_label in cases:
            with self.subTest(rel_path=rel_path):
                with tempfile.TemporaryDirectory() as tmp:
                    # Include spaces and trailing slash to verify safe quoting.
                    root = Path(tmp) / "mock root"
                    target = root / rel_path
                    if is_dir:
                        target.mkdir(parents=True)
                    else:
                        target.parent.mkdir(parents=True)
                        target.write_text("db", encoding="utf-8")
                    stub_bin = make_stub_bin(Path(tmp))
                    sentinel_file = root / "etc" / "resolv.conf"
                    sentinel_file.parent.mkdir(parents=True, exist_ok=True)
                    sentinel_file.write_text("nameserver 1.1.1.1\n", encoding="utf-8")

                    res = self._run_install(
                        env_extra={"WHITEVPN_ROOT": f"{root}/"},
                        stdin_text="\n",
                        stub_bin=stub_bin,
                    )
                    out = strip_ansi(res.stdout)
                    flat = normalize_ws(out)

                    self.assertEqual(res.returncode, 0, msg=res.stderr)
                    self.assertIn(
                        f"Обнаружены установленные VPN-сервисы ({expected_label}). "
                        "Если это зарубежный сервер или выход каскада goKaskad K-3, "
                        "установка WhiteVPN ЗАБЛОКИРУЕТ зарубежные сайты у всех клиентов!",
                        flat,
                    )
                    self.assertIn("Установка отменена", out)
                    self.assertNotIn("[guard-only]", out)
                    self.assertEqual(sentinel_file.read_text(encoding="utf-8"), "nameserver 1.1.1.1\n")
                    self.assertFalse((Path(tmp) / "forbidden_called.log").exists())

    def test_detects_multiple_services_and_abort_variants(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "root"
            (root / "opt" / "goamnezia").mkdir(parents=True)
            (root / "opt" / "govless").mkdir(parents=True)
            (root / "etc" / "kaskad").mkdir(parents=True)
            stub_bin = make_stub_bin(Path(tmp))

            for label, stdin_text, assume_env in (
                ("enter", "\n", None),
                ("lowercase-n", "n\n", None),
                ("uppercase-N", "N\n", None),
                ("word-no", "no\n", None),
                ("word-yes-strict", "yes\n", None),
                ("eof", "", None),
                ("assume-zero", "", "0"),
                ("assume-invalid", "", "true"),
            ):
                with self.subTest(case=label):
                    env_extra = {"WHITEVPN_ROOT": str(root)}
                    if assume_env is not None:
                        env_extra["WHITEVPN_ASSUME_YES"] = assume_env
                    res = self._run_install(
                        env_extra=env_extra,
                        stdin_text=stdin_text,
                        stub_bin=stub_bin,
                    )
                    out = strip_ansi(res.stdout)
                    flat = normalize_ws(out)
                    self.assertEqual(res.returncode, 0, msg=res.stderr)
                    self.assertIn(
                        "Обнаружены установленные VPN-сервисы "
                        "(goAmnezia (/opt/goamnezia), goVLESS (/opt/govless), goKaskad K-3 (/etc/kaskad)).",
                        flat,
                    )
                    self.assertIn("Установка отменена", out)
                    self.assertNotIn("[guard-only]", out)
            self.assertFalse((Path(tmp) / "forbidden_called.log").exists())

    def test_explicit_yes_confirmation_proceeds(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "root"
            (root / "etc" / "kaskad").mkdir(parents=True)
            for answer in ("y\n", "Y\n"):
                with self.subTest(answer=answer.strip()):
                    res = self._run_install(
                        env_extra={"WHITEVPN_ROOT": str(root)},
                        stdin_text=answer,
                    )
                    out = strip_ansi(res.stdout)
                    self.assertEqual(res.returncode, 0, msg=res.stderr)
                    self.assertIn("[guard-only]", out)
                    self.assertNotIn("Установка отменена", out)

    def test_noninteractive_bypass_flags_and_env(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "root"
            (root / "opt" / "goamnezia").mkdir(parents=True)
            (root / "opt" / "govless").mkdir(parents=True)
            stub_bin = make_stub_bin(Path(tmp))

            cases = [
                (["--yes"], {}),
                (["-y"], {}),
                ([], {"WHITEVPN_ASSUME_YES": "1"}),
            ]
            for args, extra_env in cases:
                with self.subTest(args=args, extra_env=extra_env):
                    env_extra = {"WHITEVPN_ROOT": str(root), **extra_env}
                    res = self._run_install(
                        args=args,
                        env_extra=env_extra,
                        stdin_text="",
                        stub_bin=stub_bin,
                    )
                    out = strip_ansi(res.stdout)
                    self.assertEqual(res.returncode, 0, msg=res.stderr)
                    self.assertIn("ОГРАНИЧИТЕЛЬ", out)
                    self.assertIn("goAmnezia (/opt/goamnezia)", out)
                    self.assertIn("goVLESS (/opt/govless)", out)
                    self.assertIn("подтверждение пропущено", out)
                    self.assertIn("[guard-only]", out)
            self.assertFalse((Path(tmp) / "forbidden_called.log").exists())

    def test_help_and_unknown_flag(self):
        help_res = self._run_install(args=["--help"], guard_only=False)
        self.assertEqual(help_res.returncode, 0)
        self.assertIn("--yes", help_res.stdout)
        self.assertIn("WHITEVPN_ASSUME_YES=1", help_res.stdout)

        for bad_args in (["--unknown-flag"], ["--", "foo"], ["--", "--yes"]):
            with self.subTest(args=bad_args):
                bad_res = self._run_install(args=bad_args, guard_only=False)
                self.assertNotEqual(bad_res.returncode, 0)
                self.assertIn("Неизвестный параметр", bad_res.stderr)

    def test_detects_dangling_symlinks(self):
        cases = [
            ("opt/goamnezia", "goAmnezia (/opt/goamnezia)"),
            ("opt/govless", "goVLESS (/opt/govless)"),
            ("etc/x-ui/x-ui.db", "3X-UI (/etc/x-ui/x-ui.db)"),
            ("etc/kaskad", "goKaskad K-3 (/etc/kaskad)"),
        ]
        for rel_path, expected_label in cases:
            with self.subTest(rel_path=rel_path):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp) / "root"
                    link = root / rel_path
                    link.parent.mkdir(parents=True, exist_ok=True)
                    link.symlink_to(root / "nonexistent_target")
                    res = self._run_install(env_extra={"WHITEVPN_ROOT": str(root)}, stdin_text="\n")
                    out = strip_ansi(res.stdout)
                    self.assertEqual(res.returncode, 0, msg=res.stderr)
                    self.assertIn(expected_label, out)
                    self.assertIn("Установка отменена", out)
                    self.assertNotIn("[guard-only]", out)

    def test_piped_script_does_not_consume_source_lines(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "root"
            (root / "opt" / "goamnezia").mkdir(parents=True)
            # Also remove blank line after confirm_existing_vpn_services to prove read never runs.
            script_text = INSTALL_SH.read_text(encoding="utf-8").replace(
                "confirm_existing_vpn_services\n\nif [[",
                "confirm_existing_vpn_services\nif [[",
            )
            env = os.environ.copy()
            env["WHITEVPN_GUARD_ONLY"] = "1"
            env["WHITEVPN_ROOT"] = str(root)
            env.pop("WHITEVPN_ASSUME_YES", None)

            shells = ["bash"]
            if Path("/bin/bash").is_file() and shutil.which("bash") != "/bin/bash":
                shells.append("/bin/bash")
            for shell in shells:
                with self.subTest(shell=shell):
                    res = subprocess.run(
                        [shell],
                        env=env,
                        input=script_text,
                        text=True,
                        capture_output=True,
                        timeout=15,
                    )
                    out = strip_ansi(res.stdout)
                    self.assertEqual(res.returncode, 0, msg=res.stderr)
                    self.assertIn("Нет интерактивного ввода (подтверждение по умолчанию: N).", out)
                    self.assertIn("sudo bash install.sh --yes", out)
                    self.assertIn("sudo env WHITEVPN_ASSUME_YES=1 bash install.sh", out)
                    self.assertIn("Установка отменена", out)
                    self.assertNotIn("[guard-only]", out)

    def test_whitevpn_root_validation_and_escape_safety(self):
        with tempfile.TemporaryDirectory() as tmp:
            for bad_root in (".", "relative/path", str(Path(tmp) / "does_not_exist")):
                with self.subTest(bad_root=bad_root):
                    res = self._run_install(env_extra={"WHITEVPN_ROOT": bad_root})
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("WHITEVPN_ROOT", res.stderr)

            # Literal backslash-n in directory name must not be interpreted as a newline.
            weird_root = Path(tmp) / r"dir\nINJECT"
            weird_root.mkdir()
            res = self._run_install(env_extra={"WHITEVPN_ROOT": str(weird_root)})
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertIn(r"WHITEVPN_ROOT=" + str(weird_root), strip_ansi(res.stdout))
            self.assertNotIn("\nINJECT", strip_ansi(res.stdout))

    def test_pty_without_term_does_not_emit_clear_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "root"
            root.mkdir()
            for term_val in (None, "bogus-term-name"):
                with self.subTest(term=term_val):
                    env = os.environ.copy()
                    if term_val is None:
                        env.pop("TERM", None)
                    else:
                        env["TERM"] = term_val
                    env["WHITEVPN_GUARD_ONLY"] = "1"
                    env["WHITEVPN_ROOT"] = str(root)
                    master_fd, slave_fd = pty.openpty()
                    try:
                        proc = subprocess.Popen(
                            ["bash", str(INSTALL_SH)],
                            env=env,
                            stdout=slave_fd,
                            stderr=slave_fd,
                            stdin=subprocess.DEVNULL,
                        )
                    finally:
                        os.close(slave_fd)
                    chunks = []
                    try:
                        while True:
                            try:
                                data = os.read(master_fd, 4096)
                            except OSError:
                                break
                            if not data:
                                break
                            chunks.append(data)
                    finally:
                        os.close(master_fd)
                    proc.wait(timeout=15)
                    out = strip_ansi(b"".join(chunks).decode("utf-8", errors="replace"))
                    self.assertEqual(proc.returncode, 0, msg=out)
                    self.assertNotIn("TERM environment variable not set", out)
                    self.assertNotIn("unknown terminal", out.lower())
                    self.assertIn("ОГРАНИЧИТЕЛЬ", out)

    @unittest.skipIf(os.geteuid() == 0, "requires non-root user")
    def test_non_root_still_refused_without_guard_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "root"
            root.mkdir()
            stub_bin = make_stub_bin(Path(tmp))
            res = self._run_install(
                args=["--yes"],
                env_extra={"WHITEVPN_ROOT": str(root), "WHITEVPN_ASSUME_YES": "1"},
                guard_only=False,
                stub_bin=stub_bin,
            )
            self.assertEqual(res.returncode, 1)
            self.assertIn("root", strip_ansi(res.stdout))
            self.assertFalse((Path(tmp) / "forbidden_called.log").exists())

    def test_guard_precedes_mutating_steps_in_install_sh(self):
        src = INSTALL_SH.read_text(encoding="utf-8")
        banner_call_pos = src.index("\nprint_safety_warning\n")
        confirm_call_pos = src.index("\nconfirm_existing_vpn_services\n")
        guard_exit_pos = src.index('if [[ "${WHITEVPN_GUARD_ONLY:-0}" == "1" ]]; then')
        root_refusal_pos = src.index('if [[ "${WHITEVPN_GUARD_ONLY:-0}" != "1" && -n "${WHITEVPN_ROOT:-}" ]]; then')
        self.assertLess(root_refusal_pos, banner_call_pos)
        self.assertLess(banner_call_pos, confirm_call_pos)
        self.assertLess(confirm_call_pos, guard_exit_pos)
        for marker in ('touch "$LOG"', "\ndetect_old\n", "apt-get update", "/etc/unbound/unbound.conf", "/etc/resolv.conf", "apply_firewall.sh"):
            self.assertLess(guard_exit_pos, src.index(marker), msg=f"guard-only exit must precede {marker!r}")


class ManageStatusReminderTests(unittest.TestCase):
    def _extract_functions(self, text: str, names: list[str]) -> str:
        chunks = []
        for name in names:
            pattern = re.compile(rf"(^{name}\(\) \{{.*?^\}})", re.MULTILINE | re.DOTALL)
            match = pattern.search(text)
            self.assertIsNotNone(match, msg=f"Function {name} not found in manage.sh")
            chunks.append(match.group(1))
        return "\n\n".join(chunks)

    def test_show_status_prints_blocker_reminder_and_recovery_hints(self):
        src = MANAGE_SH.read_text(encoding="utf-8")
        funcs = self._extract_functions(
            src,
            [
                "load_whitelist_status",
                "get_status_icon",
                "count_custom",
                "print_purpose_reminder",
                "show_status",
            ],
        )

        for state, systemctl_body, expected_label in (
            ("active", "exit 0", "Защита: ВКЛЮЧЕНА"),
            ("inactive", "exit 1", "Защита: ВЫКЛЮЧЕНА"),
        ):
            with self.subTest(state=state):
                with tempfile.TemporaryDirectory() as tmp:
                    bin_dir = Path(tmp) / "bin"
                    bin_dir.mkdir()
                    mocks = {
                        "systemctl": systemctl_body,
                        "iptables": systemctl_body,
                        "ipset": "echo 'Number of entries: 123'",
                        "docker": "exit 0",
                        "awk": (
                            "if [[ \"$*\" == *\"/proc/uptime\"* ]]; then "
                            "echo 3661; else exec /usr/bin/awk \"$@\"; fi"
                        ),
                        "free": "printf '              total used\\nMem:          2.0G  512M\\n'",
                        "df": "printf 'Filesystem Size Used Avail Use%% Mounted\\n/dev/sda1  20G  4G   16G   20%% /\\n'",
                    }
                    for name, body in mocks.items():
                        p = bin_dir / name
                        p.write_text(f"#!/bin/bash\n{body}\n", encoding="utf-8")
                        p.chmod(p.stat().st_mode | stat.S_IEXEC)

                    wl_dir = Path(tmp) / "whitelist"
                    wl_dir.mkdir()
                    wl_conf = wl_dir / "whitelist.conf"
                    wl_conf.write_text("telegram=1\nyoutube=1\ncustom=0\n", encoding="utf-8")

                    harness = (
                        f'WHITELIST_DIR="{wl_dir}"\n'
                        f'WHITELIST_CONF="{wl_conf}"\n'
                        f'BLOCK_LOG="{tmp}/nonexistent.log"\n'
                        f"{funcs}\n"
                        "show_status\n"
                    )
                    env = os.environ.copy()
                    env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
                    res = subprocess.run(
                        ["bash", "-c", harness], env=env, text=True, capture_output=True, timeout=10
                    )
                    out = strip_ansi(res.stdout)

                    self.assertEqual(res.returncode, 0, msg=res.stderr)
                    self.assertIn(expected_label, out)
                    self.assertIn("ограничитель", out)
                    self.assertIn("НЕ обход белых списков", out)
                    self.assertIn("запрещённые в РФ сайты", out)
                    self.assertIn("Instagram", out)
                    self.assertIn("ChatGPT", out)
                    self.assertIn("Discord", out)
                    self.assertIn("пункт 3 меню blockme", out)
                    self.assertIn("пункт 10 меню blockme", out)

    def test_main_menu_contains_concise_reminder(self):
        src = MANAGE_SH.read_text(encoding="utf-8")
        menu_section = src.split("# Главное меню", 1)[1]
        active_lines = [
            line.strip()
            for line in menu_section.splitlines()
            if line.strip().startswith("echo ")
        ]
        joined = "\n".join(active_lines)
        self.assertIn("НЕ обход белых списков", joined)
        self.assertIn("блокирует запрещённые в РФ сайты", joined)
        self.assertIn("Отключить: \\033[1m3\\033[0m | Удалить: \\033[1m10\\033[0m", joined)

    def test_version_synchronized_across_project(self):
        version = (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
        self.assertRegex(version, r"^\d+\.\d+$")

        install_src = INSTALL_SH.read_text(encoding="utf-8")
        self.assertIn(f'VERSION="{version}"', install_src)
        self.assertIn(f"# WhiteVPN v{version} — Установка компонента защиты", install_src)
        self.assertIn(f"WhiteVPN v{version} — Установка компонента защиты", install_src.split("cat << 'BANNER'", 1)[1])

        checks = [
            ("manage.sh", f'VERSION="{version}"'),
            ("docker_rules.sh", f'VERSION="{version}"'),
            ("bot.py", f'VERSION = "{version}"'),
            ("blocked-ips/block_ips.py", f'VERSION = "{version}"'),
            ("blocked-domains/block_domains.py", f'VERSION = "{version}"'),
            ("README.md", f"version-{version}-blue"),
            ("README_EN.md", f"version-{version}-blue"),
        ]
        for rel_path, expected in checks:
            with self.subTest(file=rel_path):
                content = (REPO_ROOT / rel_path).read_text(encoding="utf-8")
                self.assertIn(expected, content)


if __name__ == "__main__":
    unittest.main()

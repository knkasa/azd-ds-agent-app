"""Deployment bootstrap contracts: installed metadata and offline imports, never pip/venv."""

import ast
import json
import re
import shutil
import subprocess
import sys
import textwrap
from importlib.metadata import distribution
from pathlib import Path

import pytest
from packaging.markers import default_environment
from packaging.requirements import Requirement
from packaging.specifiers import SpecifierSet
from packaging.utils import canonicalize_name

ROOT = Path(__file__).resolve().parents[3]
SDK_ROOTS = {
    "azure-ai-projects",
    "azure-core",
    "azure-identity",
    "openai",
    "pydantic-settings",
}
EXCLUDED = {
    "agent-framework-core",
    "agent-framework-openai",
    "fastapi",
    "fastmcp",
    "fastmcp-slim",
    "mcp",
    "mcp-types",
    "pywin32",
    "uvicorn",
    "starlette",
    "pytest",
    "ruff",
    "node",
    "nodejs",
    "npm",
    "click",
    "annotated-doc",
    "opentelemetry-api",
}


def read_lock(path: Path) -> dict[str, Requirement]:
    result = {}
    for line in path.read_text(encoding="utf-8-sig").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        requirement = Requirement(line)
        name = canonicalize_name(requirement.name)
        assert name not in result, f"Duplicate lock entry: {name}"
        assert not requirement.url, line
        specifiers = list(requirement.specifier)
        assert len(specifiers) == 1 and specifiers[0].operator == "==", line
        assert "*" not in specifiers[0].version, line
        result[name] = requirement
    return result


def test_deployment_lock_is_exactly_31_sdk_support_pins():
    lock = read_lock(ROOT / "scripts/requirements-deployment.txt")
    assert len(lock) == 31
    assert lock.keys() >= SDK_ROOTS
    assert not EXCLUDED.intersection(lock)
    assert all(
        requirement.marker is None and not requirement.extras for requirement in lock.values()
    )


def test_shared_deployment_pins_match_backend_runtime_lock():
    deployment = read_lock(ROOT / "scripts/requirements-deployment.txt")
    runtime = read_lock(ROOT / "apps/backend/requirements.txt")
    assert deployment.keys() <= runtime.keys()
    for name, requirement in deployment.items():
        assert requirement.specifier == runtime[name].specifier, name


@pytest.mark.parametrize(
    "platform,system,os_name",
    [("win32", "Windows", "nt"), ("linux", "Linux", "posix"), ("darwin", "Darwin", "posix")],
)
def test_installed_metadata_closure_is_complete_without_optional_extras(platform, system, os_name):
    """Check every active Requires-Dist edge, including propagated dependency extras.

    This uses the existing developer environment's metadata, NOT a resolver or a
    clean-install claim. Unrequested optional extras (notably telemetry) stay out.
    """
    lock = read_lock(ROOT / "scripts/requirements-deployment.txt")
    versions = {name: next(iter(req.specifier)).version for name, req in lock.items()}
    environment = default_environment()
    environment.update(
        python_version="3.12",
        python_full_version="3.12.13",
        sys_platform=platform,
        platform_system=system,
        os_name=os_name,
    )
    pending = [(name, frozenset()) for name in SDK_ROOTS]
    visited = set()
    reached = set()
    while pending:
        name, extras = pending.pop()
        if (name, extras) in visited:
            continue
        visited.add((name, extras))
        reached.add(name)
        assert name in versions, f"Unpinned active dependency: {name}"
        metadata = distribution(name)
        assert metadata.version == versions[name], f"Installed metadata differs from pin: {name}"
        assert SpecifierSet(metadata.metadata.get("Requires-Python", "")).contains("3.12.13")
        for raw in metadata.requires or []:
            dependency = Requirement(raw)
            if dependency.marker and not any(
                dependency.marker.evaluate({**environment, "extra": extra})
                for extra in {"", *extras}
            ):
                continue
            dependency_name = canonicalize_name(dependency.name)
            assert dependency.url is None, raw
            assert dependency_name in versions, f"{name} needs missing active dependency: {raw}"
            assert dependency.specifier.contains(versions[dependency_name]), raw
            pending.append((dependency_name, frozenset(dependency.extras)))
    assert reached == lock.keys(), f"Nonminimal/unreachable pins: {lock.keys() - reached}"
    assert len(reached) == 31


def test_real_setup_ast_with_all_io_mocked_in_powershell():
    # Prefer 5.1 on Windows: this test intentionally supports the restricted
    # bootstrap host without requiring or installing PowerShell 7.
    shell = shutil.which("powershell.exe") or shutil.which("pwsh")
    if shell is None:
        pytest.skip("PowerShell is unavailable; the offline AST suite needs PowerShell >= 5.1")
    tests = ROOT / "scripts/tests/setup-deployment.tests.ps1"
    setup = ROOT / "scripts/setup-deployment.ps1"

    def ps_literal(path: Path) -> str:
        return "'" + str(path).replace("'", "''") + "'"

    # Read only the TEST file; do not invoke either on-disk script. No execution
    # policy flag, profile, common.ps1, actual setup, or external tool is executed.
    command = (
        "$ErrorActionPreference = 'Stop'; try { "
        f"$source = [IO.File]::ReadAllText({ps_literal(tests)}); "
        f"& ([scriptblock]::Create($source)) -SetupScriptPath {ps_literal(setup)}; "
        "exit 0 } catch { [Console]::Error.WriteLine($_.ToString()); exit 1 }\n"
    )
    result = subprocess.run(
        [shell, "-NoProfile", "-NonInteractive", "-Command", "-"],
        input=command,
        capture_output=True,
        text=True,
        timeout=90,
        cwd=ROOT,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    summary = re.search(
        r"Deployment setup offline tests passed: ([1-9]\d*) scenarios, ([1-9]\d*) assertions\.",
        result.stdout,
    )
    assert summary, result.stdout
    scenarios, assertions = map(int, summary.groups())
    assert assertions > scenarios


def extract_powershell_python(path: Path, pattern: str) -> str:
    """Read a uniquely identified single-quoted Python literal; never execute PowerShell."""
    matches = list(re.finditer(pattern, path.read_text(encoding="utf-8-sig"), re.MULTILINE))
    assert len(matches) == 1, f"Expected exactly one Python guard in {path}"
    code = matches[0].group("code").replace("''", "'")
    ast.parse(code)
    return code


@pytest.mark.parametrize("optimize", [0, 1])
@pytest.mark.parametrize("version,exit_code", [((3, 14), 1), ((3, 12), 0)])
def test_real_setup_version_guard_survives_optimization(optimize, version, exit_code):
    code = extract_powershell_python(
        ROOT / "scripts/setup-deployment.ps1",
        r"^\s*\$versionCheck\s*=\s*'(?P<code>(?:[^']|'')*)'\s*$",
    )
    # Only this child process sees the synthetic version; no launcher, venv or
    # pip is invoked. -I makes optimization independent of the caller's env.
    bootstrap = (
        f"import sys; sys.version_info = {(*version, 0, 'final', 0)!r}; "
        "exec(compile(sys.argv[1], '<setup-version-guard>', 'exec'))"
    )
    result = subprocess.run(
        [sys.executable, "-I", "-B", *(["-O"] if optimize else []), "-c", bootstrap, code],
        capture_output=True,
        text=True,
        timeout=15,
        cwd=ROOT,
        check=False,
    )
    assert result.returncode == exit_code, result.stdout + result.stderr
    assert result.stdout == ""
    assert result.stderr == ""


@pytest.mark.parametrize("optimize", [0, 1])
def test_real_deploy_preflight_rejects_314_before_any_sdk_import(optimize):
    code = extract_powershell_python(
        ROOT / "scripts/deploy.ps1",
        r"\bInvoke-Native\s+-Command\s+\$python\s+-Arguments\s+@\(\s*'-c'\s*,\s*"
        r"'(?P<code>(?:[^']|'')*)'\s*\)\s+-Operation\s*"
        r"'Check local Python 3\.12 SDK dependencies;[^']*'",
    )
    # Extract the complete preflight body, including its SDK imports, rather
    # than testing a reconstructed version-only prefix or importing the SDK.
    imports = {
        name.name
        for node in ast.walk(ast.parse(code))
        if isinstance(node, ast.Import)
        for name in node.names
    }
    assert imports >= {"azure.ai.projects", "azure.identity", "pydantic_settings"}
    bootstrap = textwrap.dedent(
        """\
        import importlib.abc
        import json
        import sys

        attempted = []
        forbidden = {'azure', 'pydantic_settings'}
        if any(name.split('.')[0] in forbidden for name in sys.modules):
            raise RuntimeError('SDK unexpectedly preloaded in isolated child')

        class NoSdkImports(importlib.abc.MetaPathFinder):
            def find_spec(self, fullname, path=None, target=None):
                if fullname.split('.')[0] in forbidden:
                    attempted.append(fullname)
                    raise AssertionError('Version rejection must precede SDK import: ' + fullname)
                return None

        sys.meta_path.insert(0, NoSdkImports())
        sys.version_info = (3, 14, 0, 'final', 0)
        try:
            exec(compile(sys.argv[1], '<deploy-preflight>', 'exec'))
        finally:
            print(json.dumps({'attempted_imports': attempted}))
        """
    )
    result = subprocess.run(
        [sys.executable, "-I", "-B", *(["-O"] if optimize else []), "-c", bootstrap, code],
        capture_output=True,
        text=True,
        timeout=15,
        cwd=ROOT,
        check=False,
    )
    assert result.returncode == 1, result.stdout + result.stderr
    assert result.stderr == ""
    assert json.loads(result.stdout) == {"attempted_imports": []}


@pytest.mark.parametrize(
    "probe_import,expected_error",
    [
        ("", ""),
        ("fastapi", "Forbidden web/test import: fastapi"),
        ("mcp", "Forbidden web/test import: mcp"),
        ("fastmcp", "Forbidden web/test import: fastmcp"),
        ("pywin32_bootstrap", "Forbidden web/test import: pywin32_bootstrap"),
        ("_virtualenv", "Forbidden web/test import: _virtualenv"),
        ("packaging", "Nonlocked package loaded: packaging"),
    ],
)
def test_agent_and_sdk_imports_need_no_web_server_credentials_or_network(
    probe_import, expected_error
):
    lock = read_lock(ROOT / "scripts/requirements-deployment.txt")
    # -S suppresses all .pth execution, including pywin32's interpreter bootstrap
    # installed for MCP. Add only the locked SDKs' package roots, without site.main
    # or addsitedir: no bootstrap-module exception to the file allowlist is needed.
    package_roots = sorted(
        {str(Path(distribution(name).locate_file("")).resolve()) for name in lock}
    )
    code = textwrap.dedent(
        """\
        import importlib.abc
        import importlib.metadata
        import json
        import pathlib
        import socket
        import sys

        backend = pathlib.Path(sys.argv[1]).resolve()
        locked = json.loads(sys.argv[2])
        assert sys.flags.no_site
        sys.path.extend(json.loads(sys.argv[3]))
        forbidden = {
            'fastapi', 'uvicorn', 'starlette', 'pytest', 'ruff', 'mcp', 'fastmcp',
            'agent_framework', 'pywin32_bootstrap', '_virtualenv',
        }
        attempted = []

        def deny(*args, **kwargs):
            raise AssertionError('No sockets, processes, clients or credentials in import test')

        def audit(event, args):
            if event.startswith('socket.') or event in {
                'subprocess.Popen', 'os.system', 'os.posix_spawn', 'os.spawn'
            }:
                deny()

        # Azure's user-agent reads the local hostname through the socket module;
        # keep that deterministic without relaxing the socket/process audit.
        socket.gethostname = lambda: 'offline-import-test'
        sys.addaudithook(audit)
        socket.socket.connect = deny
        socket.socket.connect_ex = deny
        socket.create_connection = deny
        socket.getaddrinfo = deny

        class NoWebOrOptionalTelemetry(importlib.abc.MetaPathFinder):
            def find_spec(self, fullname, path=None, target=None):
                if fullname.split('.')[0] in forbidden or fullname in {'src.main', 'src.service'}:
                    attempted.append(fullname)
                    raise AssertionError('Forbidden web/test import: ' + fullname)
                if fullname.split('.')[0] in {'opentelemetry', 'bcrypt'}:
                    # cryptography optionally imports bcrypt when present in the
                    # developer environment; neither is in deployment's SDK closure.
                    raise ModuleNotFoundError(
                        'Optional runtime package is not installed', name=fullname
                    )
                if fullname.split('.')[0] in {'aiohttp', 'yarl'}:
                    # Backend-only async extras are absent in deployment tooling.
                    # Blob optionally imports yarl independently of aiohttp.
                    raise ModuleNotFoundError('Optional async extra absent', name=fullname)
                return None

        sys.meta_path.insert(0, NoWebOrOptionalTelemetry())
        assert not forbidden.intersection(sys.modules)
        import azure.ai.projects
        import azure.core
        import azure.identity
        import openai
        import pydantic_settings

        # Deny construction as well as token retrieval, even though no network
        # would be possible. Import the SDK helpers without calling them.
        for client in (
            azure.ai.projects.AIProjectClient, openai.OpenAI, openai.DefaultHttpxClient,
            azure.identity.DefaultAzureCredential, azure.identity.ManagedIdentityCredential,
            azure.identity.AzureCliCredential,
        ):
            client.__init__ = deny
            if hasattr(client, 'get_token'):
                client.get_token = deny

        def no_client_execution(frame, event, arg):
            if event == 'call' and frame.f_globals.get('__name__') in {
                'src.clients'
            } and frame.f_code.co_name in {
                'create_credential', 'create_project', 'create_clients'
            }:
                deny()

        sys.path.insert(0, str(backend))
        sys.setprofile(no_client_execution)
        from src.clients import create_clients
        sys.setprofile(None)
        assert callable(create_clients)
        assert not attempted
        assert not forbidden.intersection(sys.modules)
        assert 'src.main' not in sys.modules and 'src.service' not in sys.modules

        if sys.argv[4]:
            importlib.import_module(sys.argv[4])

        # A full dev environment is present, so check the actual loaded package
        # files against the SDK lock rather than claiming a new venv was tested.
        # No nonlocked site-packages file (including .pth bootstrap) is allowed.
        allowed_files = set()
        for name in locked:
            dist = importlib.metadata.distribution(name)
            allowed_files.update(
                pathlib.Path(dist.locate_file(file)).resolve() for file in dist.files or ()
            )
        third_party = set()
        for name, module in list(sys.modules.items()):
            filename = getattr(module, '__file__', None)
            if not filename:
                continue
            path = pathlib.Path(filename).resolve()
            if 'site-packages' in path.parts:
                assert path in allowed_files, ('Nonlocked package loaded: ' + name)
                third_party.add(name)
        assert third_party
        print(json.dumps({'agent_callable': True, 'forbidden_imports': attempted,
                          'locked_distributions': len(locked)}))
        """
    )
    result = subprocess.run(
        [
            sys.executable,
            "-I",
            "-B",
            "-S",
            "-c",
            code,
            str(ROOT / "apps/backend"),
            json.dumps(list(lock)),
            json.dumps(package_roots),
            probe_import,
        ],
        capture_output=True,
        text=True,
        timeout=60,
        cwd=ROOT,
        check=False,
    )
    if expected_error:
        assert result.returncode != 0, result.stdout + result.stderr
        assert expected_error in result.stderr
        assert result.stdout == ""
        return
    assert result.returncode == 0, result.stdout + result.stderr
    assert json.loads(result.stdout) == {
        "agent_callable": True,
        "forbidden_imports": [],
        "locked_distributions": 31,
    }

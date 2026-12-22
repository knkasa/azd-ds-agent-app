"""Exercise lazy MCP dependencies using only runtime-owned files, never Azure/models."""

import json
import os
import subprocess
import sys
from importlib.metadata import distribution
from pathlib import Path

from packaging.markers import default_environment
from packaging.requirements import Requirement
from packaging.utils import canonicalize_name

BACKEND = Path(__file__).resolve().parents[1]
ROOT = BACKEND.parents[1]

# The actual stdio child reuses this exact -c program via sys.orig_argv. Neither
# process runs site/.pth initialization or imports anything from the test tree.
GUARD_LAUNCHER = r"""
import importlib.machinery
import importlib.metadata
import ipaddress
import json
import logging
import os
import pathlib
import runpy
import socket
import sys
lock, site, backend, mode, *payload = sys.argv[1:]
def emit(event, **values):
    print(json.dumps({'runtime_mcp': event, 'role': mode, **values}),
          file=sys.stderr, flush=True)
def failure(kind, error, traceback):
    pending, seen, errors = [error], set(), []
    while pending:
        current = pending.pop()
        if id(current) in seen:
            continue
        seen.add(id(current))
        errors.append({'type': type(current).__name__, 'name': getattr(current, 'name', None)})
        pending.extend(item for item in (current.__cause__, current.__context__,
                       *getattr(current, 'exceptions', ())) if isinstance(item, BaseException))
    emit('failure', errors=errors)
sys.excepthook = failure
logging.disable(logging.CRITICAL)
assert sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode
stdlib = tuple(pathlib.Path(item).resolve() for item in sys.path if item)
site = pathlib.Path(site).resolve()
source = pathlib.Path(backend).resolve() / 'src'
sys.path.insert(0, str(site))
locked = json.loads(pathlib.Path(lock).read_text(encoding='utf-8'))
owned = set()
for name, version in locked.items():
    dist = importlib.metadata.distribution(name)  # Missing metadata MUST fail closed.
    assert dist.version == version, 'Installed version differs from runtime pin: ' + name
    assert dist.files, 'Runtime distribution has no file manifest: ' + name
    owned.update(pathlib.Path(dist.locate_file(item)).resolve() for item in dist.files)
directories = {parent for item in owned for parent in item.parents if parent.is_relative_to(site)}
def allowed(path):
    path = pathlib.Path(path).resolve()
    return (path in owned or path.is_relative_to(source) or
            (not {'site-packages', 'dist-packages'}.intersection(path.parts) and
             any(path.is_relative_to(root) for root in stdlib)))
class RuntimeOnly:
    find_distributions = staticmethod(importlib.metadata.MetadataPathFinder.find_distributions)
    def find_spec(self, fullname, path=None, target=None):
        spec = importlib.machinery.PathFinder.find_spec(fullname, path, target)
        if spec is not None:
            if spec.origin and allowed(spec.origin):
                return spec
            if spec.origin is None and spec.submodule_search_locations and all(
                pathlib.Path(item).resolve() in directories or allowed(item)
                for item in spec.submodule_search_locations
            ):
                return spec
        raise ModuleNotFoundError('Undeclared runtime import: ' + fullname, name=fullname)
sys.meta_path[:] = [importlib.machinery.BuiltinImporter,
                   importlib.machinery.FrozenImporter, RuntimeOnly()]
sys.path.insert(0, backend)
# pywin32 normally adds these through .pth; add only manifest-owned directories.
dll_handles = []
for relative in ('win32', 'win32/lib', 'pywin32_system32'):
    directory = site / relative
    if directory in directories:
        sys.path.append(str(directory))
        if os.name == 'nt' and relative == 'pywin32_system32':
            dll_handles.append(os.add_dll_directory(str(directory)))
try:
    __import__('pytest')
except ModuleNotFoundError as error:
    assert error.name == 'pytest'
else:
    raise AssertionError('Ambient pytest escaped the runtime file allowlist')
network_attempts = []
def audit(event, args):
    if event in {'socket.connect', 'socket.bind', 'socket.sendto'}:
        sock, address = args[:2]
        if sock.family == getattr(socket, 'AF_UNIX', None):
            return
        host = address[0] if isinstance(address, tuple) else ''
    elif event in {'socket.getaddrinfo', 'socket.gethostbyname',
                   'socket.gethostbyaddr', 'socket.getnameinfo'}:
        host = args[0][0] if event == 'socket.getnameinfo' else args[0]
    else:
        return
    try:
        if ipaddress.ip_address(host).is_loopback:
            return
    except ValueError:
        pass
    network_attempts.append(event)
    raise AssertionError('External networking is forbidden in runtime MCP tests')
socket.gethostname = lambda: 'offline-runtime-test'
sys.addaudithook(audit)
try:
    socket.getaddrinfo('offline.invalid', 443)
except AssertionError:
    assert network_attempts == ['socket.getaddrinfo']
else:
    raise AssertionError('External DNS guard did not run')
network_attempts.clear()
emit('guard', pytest_blocked=True, external_dns_blocked=True)
def check_loaded():
    for module in list(sys.modules.values()):
        filename = getattr(module, '__file__', None)
        assert not filename or allowed(filename), 'Nonruntime module escaped import guard'
    assert not network_attempts, 'Unexpected external network attempt'
if mode == '--mcp':
    assert payload[:3] == ['-m', 'src.service_mcp', '--database']
    sys.argv = ['src.service_mcp', *payload[2:]]
    try:
        runpy.run_module('src.service_mcp', run_name='__main__')
    finally:
        check_loaded()
else:
    assert mode == '--parent'
    import anyio
    from src.service_agent import create_service_mcp
    from src.service_catalog import ServiceCatalog
    csv_path, database = payload
    os.environ['SERVICE_SEARCH_DATA_PATH'] = csv_path
    os.environ['SERVICE_SEARCH_DB_PATH'] = database
    catalog = ServiceCatalog.from_csv()
    assert catalog.search(limit=1).total_count == 24
    tool = create_service_mcp(catalog.database_path)
    assert tool.command == sys.executable
    assert tool.args == ['-m', 'src.service_mcp', '--database', str(catalog.database_path)]
    launcher = sys.orig_argv[sys.orig_argv.index('-c') + 1]
    tool.args = ['-I', '-S', '-B', '-c', launcher, lock, str(site), backend, '--mcp', *tool.args]
    async def exercise():
        try:
            with anyio.fail_after(30):
                await tool.connect()
                async def search(**kwargs):
                    result = await tool.call_tool('search_services', **kwargs)
                    texts = [result] if isinstance(result, str) else [item.text for item in result]
                    assert len(texts) == 1
                    return json.loads(texts[0])
                result = await search(categories=['グルメ'], tags=['一人向け'], max_price=3000)
                assert result['total_count'] == 1 and result['truncated'] is False
                row, = result['rows']
                assert row['serviceId'] == 'S011'
                expected = {'serviceId': str, 'serviceName': str, 'categories': str,
                            'regions': str, 'benefitPrice': int, 'requiredPoints': int,
                            'tags': str, 'summary': str, 'detailUrl': str,
                            'usageCount': int, 'reviewRating': float}
                assert row.keys() == expected.keys()
                assert all(type(row[key]) is kind for key, kind in expected.items())
                assert row['benefitPrice'] == 900 and row['requiredPoints'] == 0
                for field in ('categories', 'regions', 'tags'):
                    assert all(isinstance(item, str) for item in json.loads(row[field]))
                result = await search(keyword='オンライン語学体験')
                assert result['total_count'] == 1 and result['truncated'] is False
                row, = result['rows']
                assert row['serviceId'] == 'S017' and row['requiredPoints'] is None
        finally:
            with anyio.fail_after(30, shield=True):
                await tool.close()
            catalog.close()
        assert not tool.is_connected
    anyio.run(exercise)
    check_loaded()
    emit('success', rows=1, total_rows=24, null_preserved=True, no_azure=True)
"""


def run_runtime(tmp_path: Path, *, omit_tenacity: bool = False):
    environment = {**default_environment(), "extra": ""}
    locked = {}
    for line in (BACKEND / "requirements.txt").read_text(encoding="utf-8-sig").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        requirement = Requirement(line)
        if requirement.marker and not requirement.marker.evaluate(environment):
            continue
        (pin,) = requirement.specifier
        assert pin.operator == "==" and "*" not in pin.version and not requirement.url
        locked[canonicalize_name(requirement.name)] = pin.version
    if omit_tenacity:
        assert distribution("tenacity").files  # Ambient installation must not rescue the child.
        locked.pop("tenacity", None)
    lock = tmp_path / ("without-tenacity.lock" if omit_tenacity else "runtime.lock")
    lock.write_text(json.dumps(locked), encoding="utf-8")
    csv_path = tmp_path / "services.csv"
    csv_path.write_bytes((ROOT / "sample-data/services.csv").read_bytes())
    base = {"SYSTEMROOT", "WINDIR", "SYSTEMDRIVE", "COMSPEC", "PATH", "PATHEXT", "TEMP"}
    base |= {"TMP", "HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "HOMEDRIVE", "HOMEPATH"}
    env = {key: value for key, value in os.environ.items() if key.upper() in base}
    env.update(PYTHONUTF8="1", PYTHONIOENCODING="utf-8")
    site = str(distribution("packaging").locate_file("").resolve())
    args = [str(lock), site, str(BACKEND), "--parent", str(csv_path), str(tmp_path / "services.db")]
    result = subprocess.run(
        [sys.executable, "-I", "-S", "-B", "-c", GUARD_LAUNCHER, *args],
        cwd=BACKEND,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=90,
        check=False,
    )
    records = [
        json.loads(line)
        for line in (result.stdout + result.stderr).splitlines()
        if line.startswith('{"runtime_mcp":')
    ]
    guards = {item["role"] for item in records if item["runtime_mcp"] == "guard"}
    assert guards == {"--parent", "--mcp"}, records
    return result, records


def test_runtime_lock_supports_real_agent_framework_mcp_stdio(tmp_path):
    result, records = run_runtime(tmp_path)
    assert result.returncode == 0, records
    assert any(item["runtime_mcp"] == "success" and item["no_azure"] for item in records)


def test_undeclared_lazy_tenacity_is_blocked_despite_ambient_install(tmp_path):
    result, records = run_runtime(tmp_path, omit_tenacity=True)
    assert result.returncode != 0, records
    assert any(
        error == {"type": "ModuleNotFoundError", "name": "tenacity"}
        for item in records
        for error in item.get("errors", [])
    ), records

#!/usr/bin/env python3
"""MCP process regression tests. No running app, real token, network or user log is used."""
import fcntl
import json
from contextlib import contextmanager
import os
from pathlib import Path
import selectors
import signal
import socket
import subprocess
import tempfile
import time
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]
# BASHCUT_MCP_TEST_EXECUTABLE runs the handshake tests against another build (e.g. a release, to see a fix's test fail).
MCP_EXECUTABLE = Path(os.environ.get('BASHCUT_MCP_TEST_EXECUTABLE') or ROOT / '.build/debug/bashcut-mcp')
# Every wait ends as soon as its reply, connection or exit arrives; the limit only bounds a real hang. It is long because
# this runs right after the full Swift suite, often beside other builds, where a process can take many seconds to start.
WAIT = float(os.environ.get('BASHCUT_TEST_WAIT_SECONDS') or 60)
# The initialize request Codex 0.160 sends, verbatim. Its object-valued `experimental` capability failed the handshake.
CODEX_INITIALIZE = (b'{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18",'
                    b'"capabilities":{"experimental":{"codex/auth-change":{}},"elicitation":{"form":{},"url":{}}},'
                    b'"clientInfo":{"name":"codex-mcp-client","title":"Codex","version":"0.160.0"}}}')


@contextmanager
def rpc_failure_server(path, failure):
    errors = []
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(str(path))
    listener.listen(1)
    listener.settimeout(WAIT)

    def serve():
        try:
            connection, _ = listener.accept()
            with connection:
                connection.settimeout(WAIT)
                with connection.makefile('rb') as stream:
                    request = json.loads(stream.readline())
                assert request['token'] == 'test-only-token'
                assert request['method'] == 'timeline.undo'
                connection.sendall(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'error': failure}).encode() + b'\n')
        except Exception as error:
            errors.append(error)

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    try:
        yield
    finally:
        thread.join(timeout=WAIT + 1)
        listener.close()
        assert not thread.is_alive(), 'RPC fixture did not finish'
        if errors:
            raise errors[0]


@contextmanager
def rpc_capture_server(path, result):
    """Answers one automation request with `result` and records it in the yielded list."""
    requests = []
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(str(path))
    listener.listen(1)
    listener.settimeout(WAIT)

    def serve():
        connection, _ = listener.accept()
        with connection:
            connection.settimeout(WAIT)
            with connection.makefile('rb') as stream:
                request = json.loads(stream.readline())
            requests.append(request)
            connection.sendall(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}).encode() + b'\n')

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    try:
        yield requests
    finally:
        thread.join(timeout=WAIT + 1)
        listener.close()
        assert not thread.is_alive(), 'RPC fixture did not finish'


class MCPSession:
    """A `bashcut-mcp` process with a private socket path, log and fake token; every read has a deadline."""

    def __init__(self, test, directory):
        test.assertTrue(MCP_EXECUTABLE.is_file(), f'Build bashcut-mcp before running this test ({MCP_EXECUTABLE})')
        self.test = test
        self.socket = Path(directory) / 'automation.sock'
        self.process = subprocess.Popen(
            [str(MCP_EXECUTABLE)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env={'HOME': directory, 'BASHCUT_SESSION_TOKEN': 'test-only-token', 'BASHCUT_SOCKET': str(self.socket),
                 'BASHCUT_DEBUG_LOG': '1', 'BASHCUT_DEBUG_LOG_PATH': str(Path(directory) / 'debug.log')})
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.pending = b''

    def send_raw(self, line):
        self.process.stdin.write(line + b'\n')
        self.process.stdin.flush()

    def send(self, message):
        self.send_raw(json.dumps(message).encode())

    def receive(self):
        deadline = time.monotonic() + WAIT
        while b'\n' not in self.pending:
            remaining = deadline - time.monotonic()
            self.test.assertGreater(remaining, 0, 'MCP response timed out')
            self.test.assertTrue(self.selector.select(remaining), 'MCP response timed out')
            chunk = os.read(self.process.stdout.fileno(), 65536)
            self.test.assertTrue(chunk, 'MCP exited before replying')
            self.pending += chunk
        line, self.pending = self.pending.split(b'\n', 1)
        return json.loads(line)

    def initialize(self, capabilities, request_id=1):
        self.send({'jsonrpc': '2.0', 'id': request_id, 'method': 'initialize', 'params': {
            'protocolVersion': '2025-06-18', 'capabilities': capabilities,
            'clientInfo': {'name': 'bashcut-test', 'version': '1'}}})
        return self.receive()

    def close(self):
        self.selector.close()
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=WAIT)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=WAIT)
        for stream in [self.process.stdin, self.process.stdout, self.process.stderr]:
            stream.close()


@contextmanager
def mcp_session(test):
    with tempfile.TemporaryDirectory(prefix='bc-mcp-', dir='/tmp') as directory:
        session = MCPSession(test, directory)
        try:
            yield session
        finally:
            session.close()


class MCPHandshakeTests(unittest.TestCase):
    def assertInitialized(self, response, request_id=1):
        self.assertNotIn('error', response)
        self.assertEqual(response['id'], request_id)
        self.assertEqual(response['result']['serverInfo']['name'], 'bashcut-mcp')
        self.assertIn('bc:edit-workflow', response['result']['instructions'])

    def test_codex_initialize_then_tools_list(self):
        with mcp_session(self) as session:
            session.send_raw(CODEX_INITIALIZE)
            self.assertInitialized(session.receive(), request_id=0)
            session.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
            session.send({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'})
            response = session.receive()
            self.assertEqual(response['id'], 1)
            self.assertIn('bashcut_context_get', [tool['name'] for tool in response['result']['tools']])

    def test_client_capability_shapes(self):
        shapes = {
            'empty': {},
            'elicitation only': {'elicitation': {'form': {}, 'url': {}}},
            'string experimental': {'experimental': {'feature': 'on'}},
            'nested experimental': {'experimental': {'a': {'b': [1, 2.5, None, True]}, 'c': 3}, 'roots': {}},
        }
        for name, capabilities in shapes.items():
            with self.subTest(name), mcp_session(self) as session:
                self.assertInitialized(session.initialize(capabilities))

    def test_escaped_experimental_key(self):
        with mcp_session(self) as session:
            session.send_raw(b'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18",'
                             b'"capabilities":{"\\u0065xperimental":{"x":{}}},"clientInfo":{"name":"t","version":"1"}}}')
            self.assertInitialized(session.receive())

    def test_codex_initialize_after_a_rejected_one(self):
        with mcp_session(self) as session:
            session.send({'jsonrpc': '2.0', 'id': 55, 'method': 'initialize', 'params': {
                'protocolVersion': '2025-06-18', 'capabilities': [], 'clientInfo': {'name': 't', 'version': '1'}}})
            rejected = session.receive()
            self.assertEqual(rejected['id'], 55)
            self.assertIn('error', rejected)
            session.send_raw(CODEX_INITIALIZE)
            self.assertInitialized(session.receive(), request_id=0)
            session.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
            session.send({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'})
            self.assertIn('bashcut_context_get', [tool['name'] for tool in session.receive()['result']['tools']])

    def test_malformed_json_does_not_stop_the_server(self):
        with mcp_session(self) as session:
            session.send_raw(b'{not json')
            self.assertEqual(session.receive()['error']['code'], -32700)
            self.assertInitialized(session.initialize({'experimental': {'x': {}}}))

    def test_later_requests_keep_experimental_fields(self):
        arguments = {'baseRev': 1, 'capabilities': {'experimental': {'codex/auth-change': {}}}, 'experimental': {}}
        with mcp_session(self) as session:
            session.send_raw(CODEX_INITIALIZE)
            self.assertInitialized(session.receive(), request_id=0)
            session.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
            with rpc_capture_server(session.socket, {'rev': 2}) as requests:
                session.send({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {
                    'name': 'bashcut_timeline_undo', 'arguments': arguments}})
                response = session.receive()
            self.assertEqual(response['id'], 2)
            self.assertFalse(response['result'].get('isError', False))
            self.assertEqual(requests[0]['method'], 'timeline.undo')
            self.assertEqual(requests[0]['params'], arguments)


# What each code means when the thrower names no category (P2-G2, RPCErrorData.swift).
CATEGORIES = {-32002: ('stale_revision', True), -32003: ('busy_running', True), -32001: ('permission', False),
              -32602: ('invalid_arguments', False), -32603: ('internal', False)}


class MCPProcessTests(unittest.TestCase):
    def assertTypedFailure(self, actual, failure):
        """The failure as sent, with the P2-G2 category and retryable added to its data (remediation when one exists)."""
        error = actual['error']
        self.assertEqual((error['code'], error['message']), (failure['code'], failure['message']))
        data = dict(error['data'])
        category, retryable = CATEGORIES[failure['code']]
        self.assertEqual((data.pop('category'), data.pop('retryable')), (category, retryable))
        data.pop('remediation', None)
        self.assertEqual(data, failure['data'])

    def test_cli_error_codes_and_data(self):
        with tempfile.TemporaryDirectory(prefix='bc-errors-', dir='/tmp') as directory:
            for code, status in [(-32002, 75), (-32003, 69), (-32001, 77), (-32602, 64), (-32603, 70)]:
                with self.subTest(code=code):
                    path = Path(directory) / f'{code}.sock'
                    log = Path(directory) / f'{code}.log'
                    failure = {'code': code, 'message': 'secret-canary-error', 'data': {'expected': 1, 'actual': 2}}
                    with rpc_failure_server(path, failure):
                        result = subprocess.run([str(ROOT / '.build/debug/bashcut'), 'timeline', 'undo', '--base-rev', '1'],
                            env={'BASHCUT_SOCKET': str(path), 'BASHCUT_SESSION_TOKEN': 'test-only-token',
                                 'BASHCUT_DEBUG_LOG': '1', 'BASHCUT_DEBUG_LOG_PATH': str(log)},
                            capture_output=True, timeout=WAIT)
                    self.assertEqual(result.returncode, status)
                    self.assertEqual(result.stdout, b'')
                    self.assertTypedFailure(json.loads(result.stderr), failure)
                    self.assertNotIn('secret-canary', log.read_text())

    def test_eof_flushes_private_logs_without_echoing_tool_names(self):
        executable = ROOT / '.build/debug/bashcut-mcp'
        self.assertTrue(executable.is_file(), 'Build bashcut-mcp before running this test')
        with tempfile.TemporaryDirectory(prefix='bashcut-mcp-') as directory:
            log = Path(directory) / 'debug.log'
            process = subprocess.Popen(
                [str(executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env={'BASHCUT_DEBUG_LOG': '1', 'BASHCUT_DEBUG_LOG_PATH': str(log),
                     'BASHCUT_SESSION_TOKEN': 'test-only-token',
                     'BASHCUT_SOCKET': str(Path(directory) / 'absent.sock')})
            selector = selectors.DefaultSelector()
            selector.register(process.stdout, selectors.EVENT_READ)

            def send(message):
                process.stdin.write(json.dumps(message).encode() + b'\n')
                process.stdin.flush()

            pending = b''

            def receive():
                nonlocal pending
                deadline = time.monotonic() + WAIT
                while b'\n' not in pending:
                    remaining = deadline - time.monotonic()
                    self.assertGreater(remaining, 0, 'MCP response timed out')
                    self.assertTrue(selector.select(remaining), 'MCP response timed out')
                    chunk = os.read(process.stdout.fileno(), 65536)
                    self.assertTrue(chunk, 'MCP exited before replying')
                    pending += chunk
                line, pending = pending.split(b'\n', 1)
                return json.loads(line)

            try:
                send({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {
                    'protocolVersion': '2024-11-05', 'capabilities': {},
                    'clientInfo': {'name': 'bashcut-test', 'version': '1'}}})
                self.assertIn('result', receive())
                send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
                failure = {'code': -32002, 'message': 'secret-canary-error', 'data': {'expected': 1, 'actual': 2}}
                with rpc_failure_server(Path(directory) / 'absent.sock', failure):
                    send({'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call', 'params': {
                        'name': 'bashcut_timeline_undo', 'arguments': {'baseRev': 1}}})
                    failed = receive()['result']
                    self.assertTrue(failed['isError'])
                    self.assertTypedFailure(failed['structuredContent'], failure)
                    self.assertTypedFailure(json.loads(failed['content'][0]['text']), failure)
                send({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {
                    'name': 'secret-canary-tool', 'arguments': {'text': 'secret-canary-argument'}}})
                response = receive()
                self.assertEqual(response.get('id'), 2)
                self.assertTrue(response['result']['isError'])
                process.stdin.close()
                self.assertEqual(process.wait(timeout=WAIT), 0)
                text = log.read_text()
                self.assertIn('tool call', text)
                self.assertIn('unknown tool', text)
                self.assertNotIn('secret-canary', text)
                self.assertEqual(os.stat(log).st_mode & 0o777, 0o600)
            finally:
                selector.close()
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=WAIT)
                for stream in [process.stdin, process.stdout, process.stderr]:
                    stream.close()


class HeadlessSession:
    """`bashcut-mcp --headless` on a generated project, with a private HOME and the app's built-in defaults."""

    def __init__(self, test, directory, *extra):
        fixtures = ROOT / '.build/debug/bashcut-fixtures'
        test.assertTrue(fixtures.is_file(), 'Build bashcut-fixtures before running this test')
        self.test = test
        self.folder = Path(directory) / 'project'
        subprocess.run([str(fixtures), '--project', str(self.folder)], check=True, capture_output=True, timeout=WAIT)
        self.project = self.folder / 'project.bashcut.json'
        self.process = subprocess.Popen(
            [str(MCP_EXECUTABLE), '--headless', str(self.project), *extra],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            # Foundation finds Application Support from the account, not HOME: the app-store plugin channel keeps the
            # user's installed plugins (and their ML tools) out of the test.
            env={'HOME': directory, 'TMPDIR': directory + '/', 'BASHCUT_DEFAULTS_DOMAIN': 'app.bashcut.process-test',
                 'BASHCUT_PLUGIN_CHANNEL': 'app-store',
                 'BASHCUT_DEBUG_LOG': '1', 'BASHCUT_DEBUG_LOG_PATH': str(Path(directory) / 'debug.log')})
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.pending = b''
        self.next_id = 1

    def send(self, message):
        self.process.stdin.write(json.dumps(message).encode() + b'\n')
        self.process.stdin.flush()

    def receive(self):
        deadline = time.monotonic() + WAIT
        while b'\n' not in self.pending:
            remaining = deadline - time.monotonic()
            self.test.assertGreater(remaining, 0, 'MCP response timed out')
            self.test.assertTrue(self.selector.select(remaining), 'MCP response timed out')
            chunk = os.read(self.process.stdout.fileno(), 65536)
            self.test.assertTrue(chunk, 'MCP exited before replying')
            self.pending += chunk
        line, self.pending = self.pending.split(b'\n', 1)
        return json.loads(line)

    def request(self, method, params):
        self.next_id += 1
        self.send({'jsonrpc': '2.0', 'id': self.next_id, 'method': method, 'params': params})
        response = self.receive()
        self.test.assertEqual(response.get('id'), self.next_id, response)
        return response['result']

    def initialize(self):
        self.send({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {
            'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'bashcut-test', 'version': '1'}}})
        self.test.assertIn('result', self.receive())
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def call(self, tool, arguments=None):
        """The tool's structured result; failures assert unless `failing` is wanted by the caller."""
        result = self.request('tools/call', {'name': tool, 'arguments': arguments or {}})
        return result.get('isError', False), json.loads(result['content'][0]['text'])

    def host_pid(self):
        return json.loads((self.folder / '.bashcut/session.lock').read_text())['pid']

    def lock_is_free(self):
        with open(self.folder / '.bashcut/session.lock', 'rb') as file:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            fcntl.flock(file, fcntl.LOCK_UN)
            return True

    def close(self):
        self.selector.close()
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait(timeout=WAIT)
        for stream in [self.process.stdin, self.process.stdout]:
            stream.close()


def process_exists(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class HeadlessMCPProcessTests(unittest.TestCase):
    """Spec 15 H2: the bridge spawns `bashcut-headless serve` and proxies to it; no app runs."""

    def wait_for(self, condition, message):
        deadline = time.monotonic() + WAIT
        while not condition():
            self.assertLess(time.monotonic(), deadline, message)
            time.sleep(0.05)

    def assertShutDownCleanly(self, session, pid):
        self.wait_for(lambda: not process_exists(pid), 'the headless host kept running')
        self.assertTrue(session.lock_is_free(), 'the headless host left the project locked')
        self.assertTrue((session.folder / 'render/out.mp4').stat().st_size > 0)
        history = json.loads((session.folder / '.bashcut/export-history.json').read_text())
        self.assertIn('out.mp4', json.dumps(history))
        log = (session.folder / '.bashcut/run-log.jsonl').read_text().splitlines()
        jobs = [json.loads(line) for line in log if json.loads(line).get('kind') == 'job']
        self.assertEqual([(job['method'], job['state']) for job in jobs], [('export.start', 'completed')])

    def start_export(self, session):
        failed, started = session.call('bashcut_export_start', {'preset': 'quick-draft', 'name': 'out'})
        self.assertFalse(failed, started)
        return started

    def test_lists_reads_edits_and_exports_without_the_app(self):
        with tempfile.TemporaryDirectory(prefix='bc-headless-', dir='/tmp') as directory:
            session = HeadlessSession(self, directory, '--allow', 'export.start')
            try:
                session.initialize()
                tools = [tool['name'] for tool in session.request('tools/list', {})['tools']]
                self.assertIn('bashcut_timeline_get', tools)
                self.assertIn('bashcut_export_start', tools)
                for tool in ['bashcut_timeline_cut-range', 'bashcut_captions_generate', 'bashcut_knowledge_get']:
                    self.assertIn(tool, tools)
                self.assertNotIn('bashcut_preview_seek', tools)
                failed, context = session.call('bashcut_context_get')
                self.assertFalse(failed, context)
                self.assertEqual(context['host'], 'headless')
                failed, timeline = session.call('bashcut_timeline_get')
                self.assertFalse(failed, timeline)
                self.assertIn('clip', json.dumps(timeline))
                rev = context['rev']
                failed, cut = session.call('bashcut_timeline_cut-range', {'from': 0, 'to': 10, 'baseRev': rev})
                self.assertFalse(failed, cut)
                self.assertEqual((cut['rev'], cut['duration']), (rev + 1, 20))
                failed, stale = session.call('bashcut_timeline_cut-range', {'from': 0, 'to': 5, 'baseRev': rev})
                self.assertTrue(failed, stale)
                self.assertEqual(stale['error']['data']['category'], 'stale_revision')
                failed, captions = session.call('bashcut_captions_generate', {'media': 'm'})
                self.assertTrue(failed, captions)
                self.assertEqual(captions['error']['data']['category'], 'capability_missing')
                self.start_export(session)
                pid = session.host_pid()
                session.process.stdin.close()
                self.assertEqual(session.process.wait(timeout=WAIT), 0)
                self.assertShutDownCleanly(session, pid)
                saved = json.loads(session.project.read_text())
                self.assertEqual(saved['rev'], rev + 1)
            finally:
                session.close()

    def test_killed_bridge_still_finishes_the_export(self):
        with tempfile.TemporaryDirectory(prefix='bc-headless-', dir='/tmp') as directory:
            session = HeadlessSession(self, directory, '--allow', 'export.start')
            try:
                session.initialize()
                self.start_export(session)
                pid = session.host_pid()
                session.process.send_signal(signal.SIGKILL)
                session.process.wait(timeout=WAIT)
                self.assertShutDownCleanly(session, pid)
            finally:
                session.close()


if __name__ == '__main__':
    unittest.main()

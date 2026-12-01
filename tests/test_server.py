"""End-to-end tests for server.py. Standard library only: python -m unittest -v"""
import http.server
import importlib.util
import json
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def sse(*events):
    return b''.join(f'event: {e["type"]}\ndata: {json.dumps(e)}\n\n'.encode() for e in events)


# What a Claude turn that thinks and then calls a tool looks like on the wire.
CLAUDE_TOOL_TURN = sse(
    {'type': 'message_start', 'message': {'id': 'msg_1', 'type': 'message', 'role': 'assistant', 'model': 'claude-opus-5-5',
                                          'content': [], 'stop_reason': None, 'stop_sequence': None,
                                          'usage': {'input_tokens': 10, 'output_tokens': 1}}},
    {'type': 'content_block_start', 'index': 0, 'content_block': {'type': 'thinking', 'thinking': '', 'signature': ''}},
    {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'signature_delta', 'signature': 'sig-abc'}},
    {'type': 'content_block_stop', 'index': 0},
    {'type': 'content_block_start', 'index': 1, 'content_block': {'type': 'text', 'text': ''}},
    {'type': 'content_block_delta', 'index': 1, 'delta': {'type': 'text_delta', 'text': 'Let me look.'}},
    {'type': 'content_block_stop', 'index': 1},
    {'type': 'content_block_start', 'index': 2, 'content_block': {'type': 'tool_use', 'id': 'toolu_1', 'name': 'search_sessions', 'input': {}}},
    {'type': 'content_block_delta', 'index': 2, 'delta': {'type': 'input_json_delta', 'partial_json': '{"query": "weekend plan"}'}},
    {'type': 'content_block_stop', 'index': 2},
    {'type': 'message_delta', 'delta': {'stop_reason': 'tool_use', 'stop_sequence': None}, 'usage': {'output_tokens': 20}},
    {'type': 'message_stop'},
)


class Upstream(http.server.BaseHTTPRequestHandler):
    """A fake OpenAI-compatible API (and a fake Claude API) that records what it was sent."""
    seen = []
    reject_reasoning = False
    reject_tools = False
    tool_call = False

    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        Upstream.seen.append({'auth': self.headers.get('Authorization'), 'body': body, 'path': self.path})
        if self.path.startswith('/redirect'):
            self.send_response(302)
            self.send_header('Location', f'http://127.0.0.1:{self.server.server_port}/v1/chat/completions')
            self.end_headers()
            return
        if self.path == '/v1/messages':
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            self.wfile.write(CLAUDE_TOOL_TURN)
            return
        if (Upstream.reject_reasoning and 'reasoning_effort' in body) or (Upstream.reject_tools and 'tools' in body):
            self.send_response(400)
            self.end_headers()
            self.wfile.write(b'{"error":{"message":"not supported"}}')
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        if Upstream.tool_call:
            self.wfile.write(b'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_9","function":{"name":"read_session","arguments":"{\\"sess"}}]}}]}\n\n'
                             b'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ion\\": 2}"}}]}}]}\n\n'
                             b'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\ndata: [DONE]\n\n')
            return
        self.wfile.write(b'data: {"choices":[{"delta":{"reasoning_content":"hm"}}]}\n\n'
                         b'data: {"choices":[{"delta":{"content":"hello"}}]}\n\n'
                         b'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n')


class ServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.port = free_port()
        cls.up = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        cls.up_base = f'http://127.0.0.1:{cls.up.server_port}/v1'
        threading.Thread(target=cls.up.serve_forever, daemon=True).start()
        env = {**os.environ, 'OPENAI_API_KEY': 'sk-env-fallback', 'OPENAI_BASE_URL': cls.up_base,
               'ANTHROPIC_BASE_URL': f'http://127.0.0.1:{cls.up.server_port}'}
        (pathlib.Path(cls.tmp.name) / 'names.local.txt').write_bytes(b'Alex = partner\n')  # read from the data folder
        os.chmod(cls.tmp.name, 0o755)  # a folder and .env others can read: the server makes them private
        envf = pathlib.Path(cls.tmp.name) / '.env'
        envf.write_bytes(b'# no keys here\n')
        os.chmod(envf, 0o644)
        cls.proc = subprocess.Popen([sys.executable, str(ROOT / 'server.py'), '--port', str(cls.port), '--vault-dir', cls.tmp.name, '--speech-model', 'off'],
                                    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cls.base = f'http://127.0.0.1:{cls.port}'
        for _ in range(100):
            try:
                urllib.request.urlopen(cls.base + '/', timeout=1)
                break
            except OSError:
                time.sleep(0.1)
        cls.token = (pathlib.Path(cls.tmp.name) / '.access-token').read_text().strip()

    @classmethod
    def tearDownClass(cls):
        cls.proc.terminate()
        cls.proc.wait(5)
        cls.up.shutdown()
        cls.tmp.cleanup()

    def setUp(self):
        Upstream.seen.clear()
        Upstream.reject_reasoning = Upstream.reject_tools = Upstream.tool_call = False

    def call(self, method, path, body=None, token=True, origin=True, marker=True, headers=None):
        h = dict(headers or {})
        if token:
            h['X-Couch-Token'] = self.token
        if origin:
            h['Origin'] = self.base
        if marker:
            h['X-Couch'] = '1'
        data = json.dumps(body).encode() if isinstance(body, (dict, list)) else body
        req = urllib.request.Request(self.base + path, data, h, method=method)
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return r.status, r.read(), r.headers
        except urllib.error.HTTPError as e:
            return e.code, e.read(), e.headers

    def chat(self, **over):
        body = {'provider': 'openai', 'model': 'm', 'baseUrl': self.up_base, 'system': 's',
                'messages': [{'role': 'user', 'content': 'hi'}], **over}
        status, raw, _ = self.call('POST', '/api/chat', body)
        return status, [json.loads(l) for l in raw.decode().splitlines() if l.strip()]

    # ---- access control
    def test_page_is_public_but_data_needs_the_token(self):
        self.assertEqual(self.call('GET', '/', token=False)[0], 200)
        for path in ('/vault', '/local-names', '/local-settings'):
            self.assertEqual(self.call('GET', path, token=False)[0], 401, path)
        self.assertEqual(self.call('PUT', '/vault', {'v': 1, 'salt': 'a', 'iv': 'a', 'ct': 'a'}, token=False)[0], 401)
        self.assertEqual(self.call('POST', '/api/chat', {}, token=False)[0], 401)

    def test_foreign_origin_and_missing_marker_are_refused(self):
        v = {'v': 1, 'salt': 'a', 'iv': 'a', 'ct': 'a'}
        self.assertEqual(self.call('PUT', '/vault', v, headers={'Origin': 'https://evil.example'}, origin=False)[0], 403)
        self.assertEqual(self.call('PUT', '/vault', v, marker=False)[0], 403)
        self.assertEqual(self.call('POST', '/api/chat', {}, marker=False)[0], 403)

    def test_dns_rebinding_host_is_refused(self):
        self.assertEqual(self.call('GET', '/vault', headers={'Host': 'evil.example'})[0], 403)

    def test_no_cors_preflight(self):
        self.assertEqual(self.call('OPTIONS', '/vault')[0], 501)

    # ---- vault storage
    def test_vault_revisions_backup_and_rekey(self):
        d = pathlib.Path(self.tmp.name)
        v1 = {'v': 1, 'salt': 'a', 'iv': 'a', 'ct': 'one'}
        v2 = {**v1, 'ct': 'two'}
        self.assertEqual(self.call('GET', '/vault')[0], 404)
        self.assertEqual(self.call('PUT', '/vault', {'v': 1})[0], 400)
        status, _, h = self.call('PUT', '/vault', v1, headers={'If-Match': 'none'})
        self.assertEqual(status, 204)
        rev1 = h['ETag']
        # a second tab that never saw rev1 must not overwrite it
        self.assertEqual(self.call('PUT', '/vault', v2, headers={'If-Match': 'none'})[0], 409)
        status, body, h = self.call('GET', '/vault')
        self.assertEqual((json.loads(body)['ct'], h['ETag']), ('one', rev1))
        status, _, h = self.call('PUT', '/vault', v2, headers={'If-Match': rev1})
        self.assertEqual(status, 204)
        self.assertEqual(json.loads((d / 'clasp.vault.bak').read_text())['ct'], 'one')
        self.assertEqual(len(list(d.glob('clasp.vault.20*'))), 1)
        self.assertEqual(oct((d / 'clasp.vault').stat().st_mode & 0o777), '0o600') if os.name != 'nt' else None
        # a password change removes every copy that still opens with the old password
        status, _, _ = self.call('PUT', '/vault', {**v2, 'ct': 'three'}, headers={'If-Match': h['ETag'], 'X-Couch-Rekey': '1'})
        self.assertEqual(status, 204)
        self.assertEqual(sorted(p.name for p in d.glob('clasp.vault*')), ['clasp.vault'])

    # ---- model proxy
    def test_stream_is_relayed(self):
        status, lines = self.chat(key='sk-from-vault')
        self.assertEqual(status, 200)
        self.assertEqual(lines, [{'message': {'thinking': 'hm'}}, {'message': {'content': 'hello'}}, {'done': True, 'model': 'm'}])
        self.assertEqual(Upstream.seen[0]['auth'], 'Bearer sk-from-vault')
        self.assertEqual(Upstream.seen[0]['body']['messages'][0], {'role': 'system', 'content': 's'})

    def test_env_key_goes_only_to_its_own_base_url(self):
        self.chat()
        self.assertEqual(Upstream.seen[-1]['auth'], 'Bearer sk-env-fallback')
        self.chat(baseUrl=f'http://localhost:{self.up.server_port}/v1')  # same server, different base URL
        self.assertIsNone(Upstream.seen[-1]['auth'])

    def test_plain_http_only_for_local_addresses(self):
        self.assertEqual(self.chat(baseUrl='http://93.184.215.14/v1')[0], 400)
        self.assertEqual(self.chat(baseUrl='ftp://127.0.0.1/v1')[0], 400)
        self.assertEqual(len(Upstream.seen), 0)

    def test_base_url_cannot_pick_another_path_or_carry_credentials(self):
        root = f'http://127.0.0.1:{self.up.server_port}'
        for bad in (root + '/admin#', root + '/admin?x=', f'http://user:pw@127.0.0.1:{self.up.server_port}/v1',
                    root + '/a b', root + '/v1\\x', root + '/v1\nx'):
            self.assertEqual(self.chat(baseUrl=bad)[0], 400, bad)
        self.assertEqual(len(Upstream.seen), 0)
        self.chat(baseUrl=root + '/v1/')
        self.assertEqual(Upstream.seen[-1]['path'], '/v1/chat/completions')

    def test_metadata_and_other_special_addresses_are_refused(self):
        for host in ('169.254.169.254', '[fe80::1]', '[fd00:ec2::254]', '[::ffff:169.254.169.254]', '0.0.0.0', '[::]', '224.0.0.1'):
            for scheme in ('http', 'https'):
                self.assertEqual(self.chat(baseUrl=f'{scheme}://{host}/v1')[0], 400, host)

    def test_malformed_base_urls_get_an_answer(self):
        for bad in ('http://127.0.0.1:99999/v1', 'https://[bad', 'https://', 'http:///v1', 'nonsense', 'file:///etc/passwd'):
            self.assertEqual(self.chat(baseUrl=bad)[0], 400, bad)

    def test_redirects_are_not_followed(self):
        status, lines = self.chat(baseUrl=f'http://127.0.0.1:{self.up.server_port}/redirect', key='sk-secret')
        self.assertIn('redirects', lines[-1]['error'])
        self.assertEqual(len(Upstream.seen), 1)  # the key never reached the redirect target

    def test_think_sends_reasoning_effort_and_retries_without(self):
        self.chat(effort='high')
        self.assertEqual(Upstream.seen[-1]['body'].get('reasoning_effort'), 'high')
        self.chat(effort='low')
        self.assertNotIn('reasoning_effort', Upstream.seen[-1]['body'])
        Upstream.reject_reasoning = True
        status, lines = self.chat(effort='high')
        self.assertEqual(lines[-1], {'done': True, 'model': 'm'})
        self.assertNotIn('reasoning_effort', Upstream.seen[-1]['body'])

    TOOLS = [{'name': 'read_session', 'description': 'Read a session.',
              'parameters': {'type': 'object', 'properties': {'session': {'type': 'integer'}}, 'required': ['session']}}]

    def test_tools_and_tool_turns_reach_an_openai_compatible_api(self):
        Upstream.tool_call = True
        msgs = [{'role': 'user', 'content': 'hi'},
                {'role': 'assistant', 'content': None, 'tool_calls': [{'id': 'c1', 'type': 'function', 'function': {'name': 'read_session', 'arguments': '{}'}}]},
                {'role': 'tool', 'tool_call_id': 'c1', 'content': 'result', 'extra': 'dropped'}]
        status, lines = self.chat(tools=self.TOOLS, messages=msgs)
        body = Upstream.seen[-1]['body']
        self.assertEqual(body['tools'], [{'type': 'function', 'function': self.TOOLS[0]}])
        self.assertEqual(body['messages'][3], {'role': 'tool', 'tool_call_id': 'c1', 'content': 'result'})
        self.assertIn({'tool_calls': [{'id': 'call_9', 'name': 'read_session', 'input': {'session': 2}}]}, lines)
        self.assertEqual(lines[-1], {'done': True, 'model': 'm'})

    def test_a_provider_without_tools_gets_the_request_without_them(self):
        Upstream.reject_tools = True
        status, lines = self.chat(tools=self.TOOLS)
        self.assertEqual(lines[0], {'no_tools': True})
        self.assertNotIn('tools', Upstream.seen[-1]['body'])
        self.assertEqual(lines[-1], {'done': True, 'model': 'm'})

    @unittest.skipUnless(importlib.util.find_spec('anthropic') or (ROOT / '.venv').exists(), 'needs the anthropic package')
    def test_claude_tool_turn_comes_back_whole(self):
        status, lines = self.chat(provider='anthropic', model='claude-opus-5-5', key='sk-ant-test', tools=self.TOOLS)
        sent = Upstream.seen[-1]['body']
        self.assertEqual(sent['tools'][0]['input_schema'], self.TOOLS[0]['parameters'])
        self.assertTrue(sent['tools'][0]['strict'])
        self.assertIn({'message': {'content': 'Let me look.'}}, lines)
        turn = next(l for l in lines if 'tool_calls' in l)
        self.assertEqual(turn['tool_calls'], [{'id': 'toolu_1', 'name': 'search_sessions', 'input': {'query': 'weekend plan'}}])
        self.assertEqual([b['type'] for b in turn['native']], ['thinking', 'text', 'tool_use'])
        self.assertEqual(turn['native'][0]['signature'], 'sig-abc')  # thinking goes back intact
        # and the next request may carry that turn and its tool result
        msgs = [{'role': 'user', 'content': 'hi'}, {'role': 'assistant', 'content': turn['native']},
                {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': 'toolu_1', 'content': 'found'}]}]
        status, lines = self.chat(provider='anthropic', model='claude-opus-5-5', key='sk-ant-test', tools=self.TOOLS, messages=msgs)
        self.assertEqual(status, 200)
        self.assertEqual(Upstream.seen[-1]['body']['messages'][1]['content'][0]['signature'], 'sig-abc')

    def test_speech_endpoint_is_guarded_and_says_when_it_is_off(self):
        audio = b'\x1aE\xdf\xa3' + b'\0' * 100
        self.assertEqual(self.call('POST', '/api/transcribe', audio, origin=False)[0], 403)
        self.assertEqual(self.call('POST', '/api/transcribe', audio, token=False)[0], 401)
        status, body, _ = self.call('POST', '/api/transcribe', audio, headers={'Content-Type': 'audio/webm'})
        self.assertEqual(status, 501)
        self.assertIn('requirements-voice.txt', json.loads(body)['error'])

    def test_local_files_come_from_the_data_folder(self):
        status, body, _ = self.call('GET', '/local-names')
        self.assertEqual((status, body), (200, b'Alex = partner\n'))
        self.assertEqual(self.call('GET', '/local-names', token=False)[0], 401)

    @unittest.skipIf(os.name == 'nt', 'POSIX permissions')
    def test_data_folder_and_env_are_private(self):
        self.assertEqual(os.stat(self.tmp.name).st_mode & 0o777, 0o700)
        self.assertEqual(os.stat(pathlib.Path(self.tmp.name) / '.env').st_mode & 0o777, 0o600)

    def test_bad_requests(self):
        self.assertEqual(self.chat(provider='nope')[0], 400)
        self.assertEqual(self.chat(messages=[])[0], 400)
        self.assertEqual(self.chat(messages=[{'role': 'system', 'content': 'x'}])[0], 400)
        self.assertEqual(self.chat(messages=[{'role': 'user', 'content': 5}])[0], 400)
        self.assertEqual(self.chat(tools=[{'name': 'Bad Name', 'description': '', 'parameters': {}}])[0], 400)
        self.assertEqual(self.chat(tools=[self.TOOLS[0]] * 9)[0], 400)
        self.assertEqual(self.chat(provider='anthropic', messages=[{'role': 'tool', 'content': 'x'}])[0], 400)


if __name__ == '__main__':
    unittest.main()

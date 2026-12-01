#!/usr/bin/env python3
"""Clasp: local server for the encrypted journal you talk things through with.

Serves index.html and stores ONE opaque vault blob. Everything is encrypted in
the browser (AES-256-GCM, key from the password via PBKDF2-SHA256), so the
vault endpoints only ever see ciphertext. No access log, binds to 127.0.0.1.

/api/chat proxies a chat turn to an external model: Anthropic (official SDK) or
any OpenAI-compatible API (plain HTTP). The page sends the API key from its
encrypted vault, or nothing, in which case the key comes from .env. The page
has already replaced protected names. This process passes the text through
and keeps none of it.

Every request except the page itself needs the access token, which reaches the
browser once through the link this server prints (…/#token=…).
"""
import argparse
import datetime
import hashlib
import hmac
import http.server
import io
import ipaddress
import json
import os
import pathlib
import platform
import re
import secrets
import shutil
import socket
import sys
import tempfile
import threading
import urllib.error
import urllib.parse
import urllib.request

HERE = pathlib.Path(__file__).resolve().parent
VENV_PY = HERE / '.venv' / ('Scripts/python.exe' if os.name == 'nt' else 'bin/python')
# Always run on the venv's Python: a system Python may carry an old anthropic
# SDK that fails on the request options below.
if VENV_PY.exists() and pathlib.Path(sys.prefix).resolve() != (HERE / '.venv').resolve():
    if os.name == 'nt':
        import subprocess
        sys.exit(subprocess.call([str(VENV_PY), __file__, *sys.argv[1:]]))
    os.execv(str(VENV_PY), [str(VENV_PY), __file__, *sys.argv[1:]])

try:
    import anthropic
except ImportError:  # local models and OpenAI-compatible APIs keep working without it
    anthropic = None
try:
    import faster_whisper
except ImportError:  # optional: only the microphone needs it
    faster_whisper = None

ap = argparse.ArgumentParser(description='Clasp: an encrypted AI that listens and remembers')
ap.add_argument('--port', type=int, default=8085)
def default_vault_dir():
    """Your data lives apart from the code: ~/Library/Application Support/Clasp on macOS,
    %APPDATA%\\Clasp on Windows, ~/.local/share/clasp elsewhere. A vault/ folder next to
    server.py, where older versions kept it, is still used as long as it is the only one."""
    if sys.platform == 'darwin':
        d = pathlib.Path.home() / 'Library' / 'Application Support' / 'Clasp'
    elif os.name == 'nt':
        d = pathlib.Path(os.environ.get('APPDATA') or pathlib.Path.home()) / 'Clasp'
    else:
        d = pathlib.Path(os.environ.get('XDG_DATA_HOME') or pathlib.Path.home() / '.local' / 'share') / 'clasp'
    legacy = HERE / 'vault'
    return legacy if legacy.exists() and not d.exists() else d


ap.add_argument('--vault-dir', default=str(default_vault_dir()))
ap.add_argument('--open', action='store_true', help='open the access link in the default browser')
ap.add_argument('--print-url', action='store_true', help='print the access link (with token) and exit')
ap.add_argument('--speech-model', default='large-v3-turbo', help='local Whisper model for the microphone, or "off"')
args = ap.parse_args()

VDIR = pathlib.Path(args.vault_dir)
VDIR.mkdir(mode=0o700, parents=True, exist_ok=True)
if os.name != 'nt':
    try:
        os.chmod(VDIR, 0o700)  # also a folder made before, or by hand
    except OSError as e:
        print(f'Could not make {VDIR} private: {e}', file=sys.stderr)
# Couch was this project's earlier name: a vault made then keeps its file name.
VAULT_NAME = 'couch.vault' if (VDIR / 'couch.vault').exists() else 'clasp.vault'
VAULT = VDIR / VAULT_NAME
BACKUP = VDIR / f'{VAULT_NAME}.bak'
TOKEN_FILE = VDIR / '.access-token'
def data_file(name):
    """Your own files (.env, names.local.txt, settings.local.json) live in the data folder, next to
    the vault. A copy next to server.py, where earlier versions kept them, is still read when the
    data folder has none."""
    mine = VDIR / name
    return mine if mine.exists() or not (HERE / name).exists() else HERE / name


LOCAL_NAMES = data_file('names.local.txt')
LOCAL_SETTINGS = data_file('settings.local.json')
MAX_BYTES = 64 << 20
SNAPSHOTS = 14  # one per day, the state before that day's first save
HOSTS = {f'127.0.0.1:{args.port}', f'localhost:{args.port}'}
ORIGINS = {f'http://{h}' for h in HOSTS}
EFFORTS = {'low', 'medium', 'high'}
# Claude 5 family: adaptive thinking, effort and server-side fallback. Other
# Claude models get a plain request.
MODERN_CLAUDE = re.compile(r'^claude-(opus|sonnet|haiku|fable|mythos)-5')
TOOL_NAME = re.compile(r'^[a-z_]{1,64}$')


def valid_message(m):
    """A chat message as the page sends it, in the provider's own shape: plain text, or the
    content blocks and tool calls of a turn that used tools. Unknown keys are dropped."""
    out = {k: m[k] for k in ('role', 'content', 'tool_calls', 'tool_call_id') if k in m}
    assert out['role'] in ('user', 'assistant', 'tool')
    c = out.get('content')
    assert c is None or isinstance(c, str) or (isinstance(c, list) and all(isinstance(b, dict) for b in c))
    assert isinstance(out.get('tool_calls', []), list) and isinstance(out.get('tool_call_id', ''), str)
    return out


def valid_tools(tools):
    """Tool definitions the page offers the model: name, description, JSON schema."""
    assert isinstance(tools, list) and len(tools) <= 8
    for t in tools:
        assert TOOL_NAME.match(t['name']) and isinstance(t['description'], str) and isinstance(t['parameters'], dict)
    return [{'name': t['name'], 'description': t['description'], 'parameters': t['parameters']} for t in tools]


def load_token():
    """The access token survives restarts, so a browser that has it keeps working."""
    try:
        t = TOKEN_FILE.read_text().strip()
        if len(t) >= 32:
            return t
    except OSError:
        pass
    t = secrets.token_urlsafe(32)
    fd = os.open(TOKEN_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as f:
        f.write(t)
    return t


TOKEN = load_token()
URL = f'http://127.0.0.1:{args.port}/#token={TOKEN}'
if args.print_url:
    print(URL)
    sys.exit(0)


def load_env():
    """Keys from .env; the process environment only fills what .env leaves out."""
    out = {}
    env = data_file('.env')
    if env.exists() and os.name != 'nt' and env.stat().st_mode & 0o077:
        # It holds API keys: readable by you only, also when made by hand.
        try:
            os.chmod(env, 0o600)
            print(f'{env} was readable by other accounts; it is now yours only.', file=sys.stderr)
        except OSError as e:
            print(f'Warning: {env} is readable by other accounts on this computer ({e}).', file=sys.stderr)
    if env.exists():
        for line in env.read_text().splitlines():
            if '=' in line and not line.lstrip().startswith('#'):
                k, v = line.split('=', 1)
                out[k.strip()] = v.strip()
    for k in ('ANTHROPIC_API_KEY', 'OPENAI_API_KEY', 'OPENAI_BASE_URL'):
        if not out.get(k) and os.environ.get(k):
            out[k] = os.environ[k]
    return out


ENV = load_env()
ENV_OPENAI_BASE = ENV.get('OPENAI_BASE_URL') or 'https://api.openai.com/v1'
_clients = {}


def anthropic_client(key):
    if key not in _clients:
        _clients.clear()  # hold one client, so replaced keys do not linger in memory
        _clients[key] = anthropic.Anthropic(api_key=key)
    return _clients[key]


class BadBaseURL(ValueError):
    pass


def parse_base(base):
    """Validate a provider base URL and rebuild it from its parts.

    The user chooses the provider, so any host is possible by design. What is
    ruled out: credentials, a query or a fragment (they would let the URL pick
    a path other than <base>/chat/completions) and odd characters.
    """
    base = base.strip()
    if re.search(r'[\s\\\x00-\x1f\x7f]', base):
        raise BadBaseURL('The base URL contains characters that are not allowed.')
    try:
        p = urllib.parse.urlsplit(base)
        host, port = (p.hostname or '').lower(), p.port
    except ValueError:
        raise BadBaseURL('The base URL is not valid.') from None
    if p.scheme not in ('http', 'https') or not host:
        raise BadBaseURL('The base URL must start with https:// (or http:// for this computer or the local network).')
    if '@' in p.netloc or '?' in base or '#' in base:
        raise BadBaseURL('The base URL must not contain a user name, "?" or "#".')
    port = port or (443 if p.scheme == 'https' else 80)
    return p.scheme, host, port, p.path.rstrip('/')


def check_target(scheme, host, port):
    """Refuse addresses no model provider lives on; keep plain http off the internet.

    Link-local covers the cloud metadata services. The check runs on the
    resolved addresses, so a name cannot hide one. (A name that changes its
    answer between this check and the request is not covered.)
    """
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError):
        raise BadBaseURL(f'Cannot find the host {host}.') from None
    for info in infos:
        ip = ipaddress.ip_address(info[4][0].split('%')[0])
        ip = getattr(ip, 'ipv4_mapped', None) or ip
        if ip.is_link_local or ip.is_multicast or ip.is_unspecified or str(ip) == 'fd00:ec2::254':
            raise BadBaseURL(f'{host} points to an address that is not allowed.')
        if scheme == 'http' and ip.is_global:
            raise BadBaseURL('Plain http:// is only accepted for this computer or the local network. Use https://.')


try:
    ENV_OPENAI_TARGET = parse_base(ENV_OPENAI_BASE)
except BadBaseURL as e:
    ENV_OPENAI_TARGET = None
    print(f'OPENAI_BASE_URL ignored: {e}', file=sys.stderr)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    # A redirect would carry the Authorization header to another host.
    def redirect_request(self, *a, **k):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def vault_rev():
    return hashlib.sha256(VAULT.read_bytes()).hexdigest() if VAULT.exists() else 'none'


def snapshots():
    return sorted(p for p in VDIR.glob(f'{VAULT_NAME}.20*') if re.fullmatch(re.escape(VAULT_NAME) + r'\.\d{4}-\d{2}-\d{2}', p.name))


SPEECH_MAX = 25 << 20  # about 25 minutes of compressed speech
SPEECH_LOCK = threading.Lock()
_speech = {}


def speech_model(cpu=False):
    """Whisper, loaded on first use and kept: on the Apple Silicon GPU when possible, else the CPU."""
    if cpu or 'model' not in _speech:
        gpu = not cpu and sys.platform == 'darwin' and platform.machine() == 'arm64'
        _speech['model'] = faster_whisper.WhisperModel(args.speech_model, device='mps' if gpu else 'cpu',
                                                       compute_type='float16' if gpu else 'int8')
        _speech['gpu'] = gpu
    return _speech['model']


def transcribe(audio):
    """Speech to text, on this computer. The audio stays in memory and is dropped afterwards."""
    def run(model):
        segments, info = model.transcribe(io.BytesIO(audio), vad_filter=True)
        return ' '.join(seg.text.strip() for seg in segments).strip(), info.language
    with SPEECH_LOCK:
        try:
            return run(speech_model())
        except Exception:
            if not _speech.get('gpu'):
                raise
            return run(speech_model(cpu=True))  # the GPU path is new in ctranslate2: fall back once


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):  # no access log: not even timestamps of use
        pass

    def reply(self, code, body=b'', ctype='application/octet-stream', extra=None):
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Referrer-Policy', 'no-referrer')
        self.send_header('X-Frame-Options', 'DENY')
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def error(self, code, message):
        self.reply(code, json.dumps({'error': message}).encode(), 'application/json')

    def host_ok(self):
        # Blocks DNS-rebinding: a hostile site resolving its name to 127.0.0.1
        # still sends its own Host header.
        return self.headers.get('Host') in HOSTS

    def token_ok(self):
        # Keeps out other programs and other user accounts on this machine,
        # which could fake every other header.
        return hmac.compare_digest(self.headers.get('X-Couch-Token', '').encode(), TOKEN.encode())

    def do_GET(self):
        if not self.host_ok():
            return self.reply(403)
        if self.path in ('/', '/index.html'):  # the page holds no secrets
            return self.reply(200, (HERE / 'index.html').read_bytes(), 'text/html; charset=utf-8')
        if self.path not in ('/vault', '/local-names', '/local-settings'):
            return self.reply(404)
        if not self.token_ok():
            return self.reply(401)
        if self.path == '/vault':
            if VAULT.exists():
                body = VAULT.read_bytes()
                return self.reply(200, body, 'application/json', {'ETag': f'"{hashlib.sha256(body).hexdigest()}"'})
            return self.reply(404)
        # Personal defaults, kept out of git: name-filter rules and settings.
        f, ctype = (LOCAL_NAMES, 'text/plain; charset=utf-8') if self.path == '/local-names' else (LOCAL_SETTINGS, 'application/json')
        if f.exists():
            return self.reply(200, f.read_bytes(), ctype)
        self.reply(404)

    def same_origin(self):
        # The custom header forces a CORS preflight for any other origin,
        # which this server never answers.
        return (self.host_ok() and self.headers.get('Origin') in ORIGINS
                and self.headers.get('X-Couch') == '1')

    def read_body(self):
        n = int(self.headers.get('Content-Length') or 0)
        return self.rfile.read(n) if 0 < n <= MAX_BYTES else None

    def do_POST(self):
        if self.path not in ('/api/chat', '/api/transcribe') or not self.same_origin():
            return self.reply(403)
        if not self.token_ok():
            return self.reply(401)
        if self.path == '/api/transcribe':
            return self.speech_to_text()
        try:
            req = json.loads(self.read_body())
            prov = req['provider']
            model = req['model']
            system = req['system']
            messages = [valid_message(m) for m in req['messages']]
            tools = valid_tools(req['tools']) if req.get('tools') else []
            assert prov in ('anthropic', 'openai') and isinstance(model, str) and model.strip()
            assert isinstance(system, str) and messages
            if prov == 'anthropic':  # tool results travel inside user turns there
                assert all(m['role'] in ('user', 'assistant') and m.get('content') is not None for m in messages)
            key = req.get('key') or ''
            base = req.get('baseUrl') or ''
            assert isinstance(key, str) and isinstance(base, str)
            effort = req.get('effort') if req.get('effort') in EFFORTS else 'medium'
            show_thinking = bool(req.get('showThinking'))
        except Exception:
            return self.reply(400)
        if prov == 'openai':
            try:
                target = parse_base(base)
                check_target(*target[:3])
            except BadBaseURL as e:
                return self.error(400, str(e))
            scheme, host, port, path = target
            suffix = '' if port == (443 if scheme == 'https' else 80) else f':{port}'
            base = f"{scheme}://{f'[{host}]' if ':' in host else host}{suffix}{path}"
            if not key and target == ENV_OPENAI_TARGET:
                key = ENV.get('OPENAI_API_KEY', '')  # the .env key only ever goes to its own base URL
        else:
            key = key or ENV.get('ANTHROPIC_API_KEY', '')

        self.send_response(200)
        self.send_header('Content-Type', 'application/x-ndjson')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Connection', 'close')
        self.end_headers()
        self.close_connection = True

        def emit(obj):
            self.wfile.write((json.dumps(obj) + '\n').encode())
            self.wfile.flush()

        try:
            if prov == 'anthropic':
                self.stream_anthropic(emit, key, model.strip(), system, messages, effort, show_thinking, tools)
            else:
                self.stream_openai(emit, key, base, model.strip(), system, messages, effort, tools)
        except (BrokenPipeError, ConnectionResetError):
            return  # the page stopped the turn
        except Exception as e:  # never leave the page with a silent, empty reply
            try:
                emit({'error': f'Clasp server error: {type(e).__name__}: {e}'})
            except Exception:
                pass

    def speech_to_text(self):
        if faster_whisper is None or args.speech_model == 'off':
            return self.error(501, 'Speech input is not installed. In the Clasp folder run .venv/bin/pip install -r requirements-voice.txt, then restart Clasp.')
        n = int(self.headers.get('Content-Length') or 0)
        if not 0 < n <= SPEECH_MAX:
            return self.reply(413)
        try:
            text, language = transcribe(self.rfile.read(n))
        except Exception as e:
            return self.error(500, f'Speech could not be turned into text ({type(e).__name__}).')
        self.reply(200, json.dumps({'text': text, 'language': language}).encode(), 'application/json')

    def stream_anthropic(self, emit, key, model, system, messages, effort, show_thinking, tools):
        if anthropic is None:
            return emit({'error': 'The anthropic Python package is not installed in .venv (pip install -r requirements.txt).'})
        if not key:
            return emit({'error': 'No Anthropic API key: add one under Notes → Models and API keys, or ANTHROPIC_API_KEY in .env.'})
        client = anthropic_client(key)
        # Tool inputs here are a few words, so eager input streaming buys nothing; strict
        # keeps them schema-valid. The page runs the tools: they read the decrypted vault.
        extra = {'tools': [{'name': t['name'], 'description': t['description'], 'input_schema': t['parameters'], 'strict': True}
                           for t in tools]} if tools else {}
        try:
            if MODERN_CLAUDE.match(model):
                stream = client.beta.messages.stream(
                    model=model,
                    max_tokens=16000,
                    system=system,
                    messages=messages,
                    thinking={'type': 'adaptive', 'display': 'summarized' if show_thinking else 'omitted'},
                    output_config={'effort': effort},
                    cache_control={'type': 'ephemeral'},
                    betas=['server-side-fallback-2026-07-01'],
                    fallbacks='default',
                    **extra,
                )
            else:  # 4096 is within every older model's output limit, and plenty for a reply or notes
                stream = client.messages.stream(model=model, max_tokens=4096, system=system, messages=messages, **extra)
            with stream as st:
                for ev in st:
                    if ev.type == 'content_block_delta':
                        if ev.delta.type == 'thinking_delta':
                            emit({'message': {'thinking': ev.delta.thinking}})
                        elif ev.delta.type == 'text_delta':
                            emit({'message': {'content': ev.delta.text}})
                final = st.get_final_message()
            if final.stop_reason == 'refusal':
                emit({'error': 'The model declined to answer this turn.'})
            elif final.stop_reason == 'max_tokens':
                emit({'error': 'The reply hit the length limit and was cut off.'})
            elif final.stop_reason == 'tool_use':
                # The page runs the tools, then sends this whole assistant turn back unchanged:
                # its thinking blocks are only valid together with the tool calls they led to.
                emit({'tool_calls': [{'id': b.id, 'name': b.name, 'input': b.input} for b in final.content if b.type == 'tool_use'],
                      'native': [b.model_dump(mode='json', exclude_none=True) for b in final.content]})
            emit({'done': True, 'model': final.model})
        except anthropic.RateLimitError:
            emit({'error': 'Anthropic rate limit reached; wait a moment and try again.'})
        except anthropic.AuthenticationError:
            emit({'error': 'The Anthropic API key was rejected.'})
        except anthropic.APIStatusError as e:
            emit({'error': f'Anthropic API error {e.status_code}: {e.message}'})
        except anthropic.APIConnectionError:
            emit({'error': 'Cannot reach the Anthropic API (offline?).'})

    def stream_openai(self, emit, key, base, model, system, messages, effort, tools):
        url = base + '/chat/completions'  # base was validated and rebuilt by parse_base
        payload = {'model': model, 'stream': True, 'messages': [{'role': 'system', 'content': system}, *messages]}
        if effort == 'high':
            payload['reasoning_effort'] = 'high'  # "Think" on; dropped again if the model rejects it
        if tools:
            payload['tools'] = [{'type': 'function', 'function': t} for t in tools]
        headers = {'Content-Type': 'application/json', 'Accept': 'text/event-stream'}
        if key:
            headers['Authorization'] = f'Bearer {key}'

        def send():
            return OPENER.open(urllib.request.Request(url, json.dumps(payload).encode(), headers), timeout=300)

        try:
            while True:
                try:
                    resp = send()
                    break
                except urllib.error.HTTPError as e:
                    if e.code not in (400, 422) or not ({'reasoning_effort', 'tools'} & payload.keys()):
                        raise
                    if 'reasoning_effort' in payload:
                        del payload['reasoning_effort']  # not a reasoning model
                    else:
                        del payload['tools']  # no tool support: the page falls back to plain-text look-ups
                        emit({'no_tools': True})
        except urllib.error.HTTPError as e:
            detail = e.read().decode(errors='replace')[:500]
            try:
                j = json.loads(detail)
                detail = (j.get('error') or {}).get('message') if isinstance(j.get('error'), dict) else j.get('error') or j.get('message') or detail
            except Exception:
                pass
            if 300 <= e.code < 400:
                detail = 'it redirects elsewhere; enter the final base URL'
            elif e.code in (401, 403) and not key:
                detail = f'no API key was sent. Add one under Notes → Models and API keys (the key in .env is only used for {ENV_OPENAI_BASE}).'
            return emit({'error': f'{model} at {base} answered {e.code}: {detail}'})
        except urllib.error.URLError as e:
            return emit({'error': f'Cannot reach {base} ({e.reason}).'})
        finish, calls = None, {}
        with resp:
            for raw in resp:
                line = raw.strip()
                if not line.startswith(b'data:'):
                    continue
                data = line[5:].strip()
                if data == b'[DONE]':
                    break
                try:
                    j = json.loads(data)
                except ValueError:
                    continue
                if j.get('error'):
                    err = j['error']
                    return emit({'error': f"{model}: {err.get('message') if isinstance(err, dict) else err}"})
                for ch in j.get('choices') or []:
                    d = ch.get('delta') or {}
                    think = d.get('reasoning_content') or d.get('reasoning')
                    if isinstance(think, str) and think:
                        emit({'message': {'thinking': think}})
                    if d.get('content'):
                        emit({'message': {'content': d['content']}})
                    for tc in d.get('tool_calls') or []:  # arrives in pieces, keyed by index
                        c = calls.setdefault(tc.get('index', 0), {'id': '', 'name': '', 'args': ''})
                        f = tc.get('function') or {}
                        c['id'] = tc.get('id') or c['id']
                        c['name'] += f.get('name') or ''
                        c['args'] += f.get('arguments') or ''
                    finish = ch.get('finish_reason') or finish
        if finish == 'length':
            emit({'error': 'The reply hit the length limit and was cut off.'})
        elif finish == 'content_filter':
            emit({'error': 'The provider filtered this reply.'})
        if calls:
            out = []
            for i, c in sorted(calls.items()):
                try:
                    args = json.loads(c['args'] or '{}')
                except ValueError:
                    args = {}
                out.append({'id': c['id'] or f'call_{i}', 'name': c['name'], 'input': args if isinstance(args, dict) else {}})
            emit({'tool_calls': out})
        emit({'done': True, 'model': model})

    def do_PUT(self):
        if self.path != '/vault' or not self.same_origin():
            return self.reply(403)
        if not self.token_ok():
            return self.reply(401)
        body = self.read_body()
        if body is None:
            return self.reply(413)
        try:
            d = json.loads(body)
            assert d.get('v') == 1 and all(isinstance(d.get(k), str) for k in ('salt', 'iv', 'ct'))
        except Exception:
            return self.reply(400)
        with WRITE_LOCK:
            # The page says which version it is replacing. If another tab saved
            # in between, refuse instead of silently overwriting that tab's work.
            if self.headers.get('If-Match', '').strip('"') != vault_rev():
                return self.reply(409)
            fd, tmp = tempfile.mkstemp(dir=VDIR, prefix='.tmp-')
            with os.fdopen(fd, 'wb') as f:
                f.write(body)
                f.flush()
                os.fsync(f.fileno())
            os.chmod(tmp, 0o600)
            rekey = self.headers.get('X-Couch-Rekey') == '1'
            if VAULT.exists() and not rekey:
                shutil.copy2(VAULT, BACKUP)  # previous version, one step back
                os.chmod(BACKUP, 0o600)
                today = VDIR / f'{VAULT_NAME}.{datetime.date.today().isoformat()}'
                if not today.exists():  # the state before today's first save
                    shutil.copy2(VAULT, today)
                    os.chmod(today, 0o600)
                    for old in snapshots()[:-SNAPSHOTS]:
                        old.unlink()
            os.replace(tmp, VAULT)  # atomic: the vault is never half-written
            if rekey:  # password changed: older copies would still open with the old one
                for old in [BACKUP, *snapshots()]:
                    old.unlink(missing_ok=True)
        self.reply(204, extra={'ETag': f'"{hashlib.sha256(body).hexdigest()}"'})


WRITE_LOCK = threading.Lock()

if __name__ == '__main__':
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', args.port), Handler)
    keys = ', '.join(k for k in ('ANTHROPIC_API_KEY', 'OPENAI_API_KEY') if ENV.get(k)) or 'none'
    print(f'Clasp is running. Open this link (it carries your access token):\n  {URL}\nvault: {VAULT}\nfallback keys: {keys}', flush=True)
    if args.open:
        import webbrowser
        threading.Timer(0.3, webbrowser.open, [URL]).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass

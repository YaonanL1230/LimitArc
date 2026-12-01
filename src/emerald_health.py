"""One standalone generation probe. Does not start Codex or alter its state."""
import json
import signal
import socket
import threading
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener

import api_connections
import cc_switch_models


TIMEOUT = 20
MAX_RESPONSE_BYTES = 256 * 1024


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class ProbeDeadline(Exception):
    pass


def _completed(response):
    return isinstance(response, dict) and response.get('status') == 'completed'


def _event_outcome(fields):
    data = b'\n'.join(fields)
    if data == b'[DONE]':
        return False
    event = json.loads(data)
    if not isinstance(event, dict):
        return False
    kind = event.get('type')
    if kind == 'response.completed':
        return _completed(event.get('response'))
    if kind in ('response.failed', 'response.incomplete', 'error'):
        return False
    return None


def _read_completion(response):
    if response.headers.get_content_type() != 'text/event-stream':
        data = response.read(MAX_RESPONSE_BYTES + 1)
        return len(data) <= MAX_RESPONSE_BYTES and _completed(json.loads(data))
    used = 0
    fields = []
    while used < MAX_RESPONSE_BYTES:
        line = response.readline(MAX_RESPONSE_BYTES - used + 1)
        if not line:
            if fields:
                decision = _event_outcome(fields)
                if decision is not None:
                    return decision
            break
        if used + len(line) > MAX_RESPONSE_BYTES:
            break
        used += len(line)
        line = line.rstrip(b'\r\n')
        if line.startswith(b'data:'):
            fields.append(line[5:].lstrip(b' '))
        elif not line and fields:
            decision = _event_outcome(fields)
            if decision is not None:
                return decision
            fields.clear()
    return False


def _result(outcome, status=None):
    return {'outcome': outcome, 'httpStatus': status}


def _deadline(*_):
    raise ProbeDeadline


def check(root, name, *, home=None):
    try:
        connection = api_connections.find(root, name)
        if connection is None:
            return _result('configuration')
        base = connection['url']
        profile = cc_switch_models.saved_model(base, home=home)
        if not profile:
            return _result('configuration')
        model, levels = profile
        key = api_connections.read_key(connection['key_path'])
    except (OSError, ValueError, TypeError, KeyError):
        return _result('configuration')

    payload = {
        'model': model, 'stream': True, 'store': False, 'max_output_tokens': 64,
        'input': [{'type': 'message', 'role': 'user',
                   'content': [{'type': 'input_text', 'text': 'Reply only with OK.'}]}],
    }
    effort = next((value for value in ('none', 'minimal', 'low') if value in levels), None)
    if effort:
        payload['reasoning'] = {'effort': effort}
    request = Request(base + '/responses', data=json.dumps(payload).encode(), method='POST',
                      headers={'Authorization': f'Bearer {key}', 'Content-Type': 'application/json',
                               'Accept': 'text/event-stream, application/json'})
    # urllib's default ProxyHandler uses proxy environment variables or the
    # macOS HTTP(S) proxy and bypass settings. Redirects and retries are disabled.
    use_alarm = threading.current_thread() is threading.main_thread()
    previous = None
    if use_alarm:
        previous = signal.signal(signal.SIGALRM, _deadline)
        signal.setitimer(signal.ITIMER_REAL, TIMEOUT)
    try:
        with build_opener(NoRedirect()).open(request, timeout=TIMEOUT) as response:
            http_status = response.status
            try:
                completed = _read_completion(response)
            except (ValueError, TypeError):
                return _result('requestError', http_status)
            return _result('completed' if completed else 'requestError', http_status)
    except HTTPError as error:
        status = error.code
        error.close()
        return _result('access' if status in (401, 403, 407)
                       else 'limited' if status == 429 else 'requestError', status)
    except (ProbeDeadline, TimeoutError, socket.timeout):
        return _result('timeout')
    except URLError as error:
        return _result('timeout' if isinstance(error.reason, (TimeoutError, socket.timeout)) else 'connection')
    except OSError:
        return _result('connection')
    except (ValueError, TypeError):
        return _result('requestError')
    finally:
        if use_alarm:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, previous)

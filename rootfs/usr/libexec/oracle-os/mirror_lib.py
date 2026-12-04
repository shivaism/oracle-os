"""Shared Google API helpers for contacts-mirror and gmail-mirror."""
import json
import random
import socket
import time

from googleapiclient.errors import HttpError
from google.auth.exceptions import TransportError

# Network faults surface as plain OSError subclasses from httplib2, or as google-auth's
# TransportError during credential refresh; both are transient.
_TRANSIENT = (ConnectionError, TimeoutError, socket.timeout, TransportError)


def _retryable(err):
    """Rate limits, server errors and transport faults retry; everything else raises."""
    if isinstance(err, _TRANSIENT):
        return True
    status = getattr(getattr(err, 'resp', None), 'status', None)
    if status in (429, 500, 502, 503, 504):
        return True
    if status == 403:
        # Google reports quota exhaustion as 403 with a rateLimit* / quotaExceeded reason.
        try:
            reasons = [e.get('reason', '') for e in
                       json.loads(err.content).get('error', {}).get('errors', [])]
        except Exception:
            return False
        return any(r.startswith('rateLimit') or r == 'quotaExceeded' for r in reasons)
    return False


def call(request):
    """Runs a Google API request, retrying rate limits, server errors and network faults
    with jittered exponential backoff. Non-retryable errors raise immediately."""
    for attempt in range(6):
        try:
            return request().execute()
        except (HttpError, *_TRANSIENT) as err:
            if attempt < 5 and _retryable(err):
                time.sleep((2 ** attempt) + random.random())
                continue
            raise

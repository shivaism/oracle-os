"""Shared Google API helpers for contacts-mirror and gmail-mirror."""
import time

from googleapiclient.errors import HttpError


def call(request):
    """Runs a Google API request, retrying rate limits and server errors with backoff."""
    for attempt in range(6):
        try:
            return request().execute()
        except HttpError as err:
            if err.resp.status in (429, 500, 502, 503, 504) and attempt < 5:
                time.sleep(2 ** attempt)
                continue
            raise
    raise RuntimeError('unreachable')

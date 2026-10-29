"""Resolve only storage objects on our configured backend; never follow caller URLs."""
from urllib.parse import quote, unquote, urlsplit


def storage_url(base: str, bucket: str, path: str, public: bool = False, hosts: tuple[str, ...] = ()) -> str:
    prefix = f"/storage/v1/object/{'public/' if public else ''}{bucket}/"
    source = urlsplit(path)
    backend = urlsplit(base)
    # Product photos on an image host the operator listed (e.g. the demo catalog's). Exact host: no port or login.
    if public and source.scheme == 'https' and source.netloc in hosts and not source.fragment:
        return path
    if source.scheme or source.netloc:
        # Absolute public storage URLs are supported, but never arbitrary hosts or endpoints.
        if (not public or source.scheme != backend.scheme or source.netloc != backend.netloc
                or not source.path.startswith(prefix) or source.query or source.fragment):
            raise ValueError("Image must be in this project's storage bucket")
        path = unquote(source.path[len(prefix):])
    if (not path or path.startswith('/') or '\\' in path or '%' in path
            or any(part in ('', '.', '..') for part in path.split('/'))
            or any(ord(c) < 32 for c in path)):
        raise ValueError('Invalid storage path')
    return base.rstrip('/') + prefix + quote(path, safe='/')

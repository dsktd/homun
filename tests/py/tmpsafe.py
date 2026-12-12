"""Import it first: every `tempfile.TemporaryDirectory()` of the test then ignores cleanup errors.
A backgrounded child may still be writing into the directory when the test ends, and its removal
then fails with `Errno 39 Directory not empty`; the leftover is a scratch dir, never a failure."""

import functools
import tempfile

_original = tempfile.TemporaryDirectory
if not getattr(_original, "_tmpsafe", False):

    class _SafeTemporaryDirectory(_original):
        _tmpsafe = True

        def __init__(self, *args, **kwargs):
            kwargs.setdefault("ignore_cleanup_errors", True)
            super().__init__(*args, **kwargs)

    functools.update_wrapper(_SafeTemporaryDirectory, _original, updated=())
    tempfile.TemporaryDirectory = _SafeTemporaryDirectory

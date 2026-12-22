"""Exclusive ownership of optional local sinks across backend worker processes."""

import logging
import os
from pathlib import Path


class LocalLogLock(logging.Handler):
    def __init__(self, directory: Path):
        super().__init__()
        directory.mkdir(parents=True, exist_ok=True)
        self._file = (directory / ".writer.lock").open("a+b")
        try:
            if os.name == "nt":
                import msvcrt

                self._file.seek(0, 2)
                if self._file.tell() == 0:
                    self._file.write(b"0")
                    self._file.flush()
                self._file.seek(0)
                msvcrt.locking(self._file.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl

                fcntl.flock(self._file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self._file.close()
            raise

    def emit(self, record: logging.LogRecord) -> None:
        pass

    def close(self) -> None:
        if hasattr(self, "_file") and not self._file.closed:
            # Closing the descriptor releases the OS lock, including on process exit.
            self._file.close()
        super().close()

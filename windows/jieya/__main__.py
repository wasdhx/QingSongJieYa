from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication

from . import __version__
from .widgets import theme
from .window import Window


def main():
    root = Path(__file__).resolve().parent.parent
    engine = root / "7zip/7z.exe"
    if not engine.is_file() and not (root / "python312._pth").exists():
        engine = Path(os.environ.get("JIEYA_7Z") or shutil.which("7zz") or shutil.which("7z") or engine)
    # Do not let dropped filenames become Qt command-line switches.
    app = QApplication([sys.argv[0]])
    app.setApplicationName("轻松解压")
    app.setApplicationVersion(__version__)
    theme(app)
    window = Window(engine)
    window.show()
    if len(sys.argv) > 1:
        QTimer.singleShot(0, lambda: window.add(sys.argv[1:]))
    return app.exec()


if __name__ == "__main__":
    raise SystemExit(main())

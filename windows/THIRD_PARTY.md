# 轻松解压 · Windows 11 便携版的第三方组件

此版本以动态库或独立程序形式使用以下组件。运行时不需要联网。软件包内的路径均相对于 `runtime` 目录。可在副本中独立替换兼容的库进行调试。请保留对应的版权和许可文本。

| 组件 | 软件包内的文件 | 上游及许可 |
| --- | --- | --- |
| CPython 3.12.10 x64 嵌入版 | `python*.exe`、`python*.dll`、标准库、扩展及附属库 | [Python 3.12.10](https://www.python.org/downloads/release/python-31210/) 的 `LICENSE.txt`，包括随附组件声明 |
| Qt 6.8.3、PySide6 Essentials 6.8.3、shiboken6 6.8.3 | `PySide6`、`shiboken6` 和相应的 `.dist-info/METADATA` | Qt Company 及贡献者。使用 LGPL 3.0。见 `licenses/LGPL-3.0-only.txt` 与 `licenses/GPL-3.0-only.txt`。[Qt 源码](https://download.qt.io/archive/qt/6.8/6.8.3/submodules/) 与 [Qt for Python 源码](https://download.qt.io/official_releases/QtForPython/pyside6/PySide6-6.8.3-src/) |
| Microsoft Visual C++ 运行库 | `vcruntime140*.dll`、`msvcp140*.dll` | Microsoft Corporation，来自上述 CPython 与 PySide6 的 Windows 二进制发行包 |
| 7-Zip 26.06 x64 | `7zip/7z.exe`、`7zip/7z.dll` | Copyright © 1999–2026 Igor Pavlov。GNU LGPL 2.1 或更新版，部分代码另有 unRAR 限制或 BSD 许可。详见 `7zip/License.txt`、`licenses/LGPL-2.1.txt` 及 [对应源码](https://github.com/ip7z/7zip/tree/26.06) |

7-Zip 的 RAR 组件在此仅用于读取和解压。程序未内置 RAR 创建工具。应用图标由本项目的 Mac 版图标转换。

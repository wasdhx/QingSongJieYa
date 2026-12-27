# 轻松解压 1.0 · Windows 11 x64 便携版

[下载 Windows 便携包](https://github.com/wasdhx/QingSongJieYa/releases/download/v1.0/QingSongJieYa-1.0-Win11-x64.zip) · [使用说明](使用说明.txt) · [第三方组件](THIRD_PARTY.md)

用资源管理器将下载的 ZIP **全部解压**到本地文件夹，保留同级的 `runtime` 文件夹，然后双击 **轻松解压.exe**。无需单独安装 Python、Qt 或 7-Zip。

把改过后缀的文件、附带压缩包的视频或整组分卷拖进窗口，确认勾选的任务后点「开始解压」。文件和密码均在本机处理。Windows 版始终保留原件，每个外层压缩包使用独立输出目录。

本版未经 Authenticode 签名，尚未在原生 Windows 11 上完成验收。遇到问题或有建议，请联系 [cnczmo@gmail.com](mailto:cnczmo@gmail.com)。

## 界面预览

![轻松解压 Windows 版识别了三卷 7z、改后缀的 ZIP 和视频附带的 RAR。窗口下方可选择连续解压、跨文件夹查找分卷和类型筛选。](docs/preview.png)

上图取自 Windows 便携包在 Wine 中运行的界面。拖入「网盘下载」文件夹后，分散在三个子文件夹里的分卷自动合为一项。确认勾选的三项任务，点「开始解压」，就能一次解出照片、视频、字幕和拍摄笔记。

## 文件位置

| 目录 | 用途 |
| --- | --- |
| `jieya/` | Python 3.12 与 Qt 6 桌面应用 |
| `launcher/` | x64 Unicode 启动器源码、清单、图标与版本资源 |
| `scripts/` | Windows 运行时下载、摘要核对、交叉编译和打包 |
| `tests/` | 只在临时目录生成样本的自动测试 |
| `dist/` | 此平台的 ZIP 和 SHA-256 文件，忽略 Git |
| `.cache/`、`.venv/` | 此平台的下载、构建与开发缓存，忽略 Git |

Mac 版原有的 Sources、scripts、tests、vendor 与 dist 不参与 Windows 应用分发。构建机只需要一个本机可执行的 7zz 或 7z 解开官方 Windows 发行文件。Windows 版的引擎和运行库都在自己的 runtime 目录中，包内不含 macOS 引擎、DMG、开发测试、原件或密码本。

## 设计与边界

- `scan.py` 和 `volumes.py` 负责按内容识别、附加包定位、分组及暂存。单独选择一卷时仅在同目录补卷。不同目录中的完整同名套装优先各自成组。同目录冲突、丢卷、卷序有多解时提示检查。完全无编号的困难样本只在满足数量和体积限制且未加密时试排，必须通过唯一一次完整验证。
- `engine.py` 与 `runner.py` 使用随包的 7-Zip 26.06。引擎不经过命令解释器。密码走标准输入。清单先检查 Windows 保留名、路径冲突和链接，再核对落盘路径、数量与字节数。没有系统级沙箱，不能假定不受信任的程序文件可以安全打开。
- `workflow.py` 对每个外层任务在目标盘建立独立临时目录，成功后以不覆盖方式移动。失败内包随结果目录一起定位，继续时检查身份。解压前后按设备、文件编号、大小和修改时间核对源文件。整包完整性依赖引擎和清单核对，不逐文件另算内容哈希。
- `passwords.py` 与 `preferences.py` 分开处理用户设置、显式密码提示、可选的 Windows DPAPI 密码本。与 Mac 密码本不互通。
- `window.py`、`widgets.py` 和 `worker.py` 实现拖入、批量选择、预览、密码输入、暂停和重试。工作线程顺序处理，等待输入与暂停单独计时。

Windows 版固定保留输入原件，并在所选位置按外层包名建立独立目录。即使输出位置为空，也使用独立目录。暂不提供原件回收、资源管理器右键集成或 ARM64 原生包。压缩准备仅做元数据统计。RAR 仅用于解压。

## 构建

在本目录执行。需安装 uv、curl 和能打开 7-Zip 官方 Windows x64 安装程序的本机 7-Zip 命令行工具。初次构建联网，下载版本与 SHA-256 固定于构建脚本。第三方声明见 [THIRD_PARTY.md](THIRD_PARTY.md)。

```sh
uv run --python 3.12 scripts/package.py --sevenzip /path/to/7zz
(cd dist && shasum -a 256 -c QingSongJieYa-1.0-Win11-x64.zip.sha256)
```

构建脚本检查 PE 架构、直接导入的 DLL、启动器图标和版本清单，并从 ZIP 回读逐项比较。输出为 `dist/QingSongJieYa-1.0-Win11-x64.zip`。启动器会随 `runtime/pythonw.exe` 一起退出。打包不执行 Windows 发行文件，不上传或签名。

## 开发与测试

开发机可使用如下命令。非 Windows 平台的密码本持久化测试会跳过，不会写入 Mac 密码本。

```sh
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python PySide6_Essentials==6.8.3
export JIEYA_7Z=/path/to/7zz
QT_QPA_PLATFORM=offscreen .venv/bin/python -m unittest discover -s tests -v
.venv/bin/python -m jieya
```

Windows 开发者可在源码目录用 PowerShell 对已经解开的便携包运行测试。下列示例从解出的运行时导入应用模块，运行源码目录中的测试，样本只写入系统临时目录。

```powershell
Expand-Archive -LiteralPath .\dist\QingSongJieYa-1.0-Win11-x64.zip -DestinationPath .\.cache\验收
$runtime = (Resolve-Path .\.cache\验收\QingSongJieYa-1.0-Win11-x64\runtime).Path
$env:JIEYA_7Z = Join-Path $runtime '7zip\7z.exe'
& "$runtime\python.exe" -I -B -X utf8 -m unittest discover -s tests -v
```

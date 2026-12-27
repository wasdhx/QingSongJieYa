<p align="center">
  <img src="docs/images/icon.png" width="96" height="96" alt="轻松解压图标">
</p>
<h1 align="center">轻松解压 1.0</h1>
<p align="center">
  <a href="https://github.com/wasdhx/QingSongJieYa/releases/download/v1.0/QingSongJieYa-1.0-arm64.dmg"><strong>下载 Mac 版</strong></a> ·
  <a href="https://github.com/wasdhx/QingSongJieYa/releases/download/v1.0/QingSongJieYa-1.0-Win11-x64.zip"><strong>下载 Windows 版</strong></a> ·
  <a href="https://github.com/wasdhx/QingSongJieYa/releases/tag/v1.0">发布说明与校验文件</a>
</p>

从网盘下载的 `旅行相册.删掉我zip`，到底该删哪几个字？**一个都不用删，直接拖进来。**

有些分享者为了避免文件被网盘误删，会改掉压缩包的后缀，或把压缩包附在能正常播放的视频里。把文件或整个文件夹拖进「轻松解压」，它会根据文件内容识别压缩包。确认后点「开始解压」，原视频也会保留。

![轻松解压实测成功处理三项任务，包括跨三个文件夹的 7z 分卷、附带两层压缩包的 MP4 和改过后缀的 ZIP](docs/images/results.png)

上图是 Mac 版的实际处理结果。`海边日记.mp4` 可以正常播放。视频末尾附了一个 RAR，里面又套了一层 ZIP。一次解压就拿到了字幕和花絮照片，原视频没有改动。[查看 Windows 版界面](https://github.com/wasdhx/QingSongJieYa/tree/main/windows#界面预览)

## 主要功能

| 功能 | 能做什么 |
| --- | --- |
| 识别改过后缀的压缩包 | 按内容识别 ZIP、RAR、RAR5 和 7z，无需先猜格式、改文件名。也支持 TAR、Gzip、Bzip2、XZ 和 Zstandard。 |
| 提取视频附加包 | 在 MP4 等文件中查找附加的 ZIP、RAR 或 7z，解出内容并保留原文件。 |
| 跨文件夹查找分卷 | 拖入共同的上级文件夹，自动将分散的分卷归为一组。缺卷或卷号重复时给出提示。 |
| 连续解压 | 遇到压缩包里还有压缩包时，最多自动解开 8 层。内层中断后，可在本次结果页单独继续。 |
| 批量处理 | 同时添加多个文件或文件夹，扫描子文件夹，按名称或路径搜索，勾选要解压的项目。 |
| 预览与选择性解压 | 先查看包内清单，再按需解压勾选的文件或目录，保留原有相对路径。 |
| 筛选与整理 | 只保留视频、图片或指定扩展名，也可按内容识别媒体。支持集中存放、去掉多余目录和合并同名层级。 |
| 本地密码本 | 可填写本批密码、保存常用密码或关联来源文件夹，也能读取文件名、同目录说明和 ZIP 注释中明确标注的密码。 |
| 进度与重试 | 查看处理阶段、速度和预计剩余时间，支持暂停、继续、取消及仅重试未完成项。 |
| 原件保护 | 默认保留原件，重名时自动加序号。Windows 版始终保留原件。Mac 版批量处理时可选择将成功解压并通过检查的原包移到废纸篓。 |
| 离线使用 | 文件和密码都在本机处理，使用时无需联网、登录或订阅。Mac 版还支持深浅外观、网格、远山和自定义背景。 |

## 下载与使用

| 平台 | 下载 1.0 | 安装方法 |
| --- | --- | --- |
| macOS 14 及以上 · Apple 芯片 | [Mac 安装包（DMG）](https://github.com/wasdhx/QingSongJieYa/releases/download/v1.0/QingSongJieYa-1.0-arm64.dmg) | 打开镜像，把「轻松解压」拖到「应用程序」。 |
| Windows 11 · x64 | [Windows 便携包（ZIP）](https://github.com/wasdhx/QingSongJieYa/releases/download/v1.0/QingSongJieYa-1.0-Win11-x64.zip) | 在资源管理器中选择「全部解压」，保留同级的 `runtime` 文件夹，双击「轻松解压.exe」。 |

Mac 版使用本地临时签名，未经 Apple 公证。Windows 版未签名，已在 Wine 中测试，尚未在原生 Windows 11 上完成验收。

1. **拖入文件。** 加密包需要正确密码。分卷散落在多个文件夹时，拖入它们共同的上级文件夹。
2. **确认任务。** Mac 版拖入文件夹后先点「扫描压缩包」，Windows 版会自动扫描。勾选需要的项目，点「开始解压」。
3. **查看结果。** 点「打开文件夹」查看解出的文件。如有缺卷，请补齐后重新扫描。

两版的压缩功能目前都只统计文件数量和大小，暂不创建压缩包。

[Mac 使用指南](docs/guide.md) · [Mac 构建与测试](docs/build.md) · [Windows 使用指南与源码](https://github.com/wasdhx/QingSongJieYa/tree/main/windows)

## 问题反馈

使用中遇到问题或有功能建议，欢迎发邮件到 [cnczmo@gmail.com](mailto:cnczmo@gmail.com)。

请尽量附上系统版本、文件后缀、操作步骤和错误提示。截图前请遮住私人信息，无需发送密码或原文件。

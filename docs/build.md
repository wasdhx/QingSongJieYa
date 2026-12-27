# 轻松解压 1.0 · Mac 构建与测试

[返回项目首页](../README.md) · [使用指南](guide.md)

## 项目结构

- `Interface/` 提供本地网格、标题栏和首页，使用 [Liquid Glass](https://liquidglass.onemorethink.dev/) 组件。构建时打包为离线单页，许可随应用放在 `licenses/Interface.txt`。`Sources/GlassShell.swift` 将按钮动作交给原生界面。文件队列、密码输入、批量选择和任务执行均由原生代码处理。`Sources/WindowBackground.swift` 负责背景选择、缩图和本地存储。
- `Sources/App.swift` 和 `Sources/UI.swift` 是 macOS 原生界面。`Workflow.swift` 管理重试、搜索和开关偏好。文件识别、分卷和解压流程分别在 `ArchiveScan.swift`、`Volumes.swift`、`Engine.swift`。`OutputNames.swift` 负责输出名称校验及重名避让，`FilenamePassword.swift` 负责读取显式密码标注，`PasswordNotes.swift` 负责同目录提示，`OutputFilter.swift` 负责筛选与集中存放。
- `Runner.swift` 负责本地子进程、暂停与取消。`TaskProgress.swift` 负责进度采样和空间检查，`TaskPlans.swift` 负责预览、内包续解和压缩准备。正式解压前用 7-Zip 检查文件清单。常规 RAR 优先用 Ziplark 0.7.0，ZIP、7z、分卷、加密包、大清单及兼容回退用官方 7-Zip 26.06。每个解压进程的写入范围限制在独立临时目录。
- 依赖来自 [Ziplark](https://github.com/zhitongblog/ziplark/releases/tag/v0.7.0) 和 [7-Zip](https://github.com/ip7z/7zip/releases/tag/26.06)。应用的「关于轻松解压 → 第三方许可」和 `vendor/licenses` 中可查看上游声明。

## 在 Apple Silicon Mac 上构建

装有 Swift 命令行工具、Node.js 和 npm 时，在项目目录执行以下命令。首次从源码构建时，脚本会按锁文件安装前端依赖，联网下载指定版本的引擎、校验 SHA-256 并打包到项目根目录的「轻松解压.app」。复测另需 Python 3.9+、ffmpeg 和 zip，使用临时生成的合成数据。

```sh
./scripts/build.sh
./tests/run.sh "$PWD/轻松解压.app/Contents/Helpers"
./tests/navigation.sh
./tests/background.sh
./tests/password-book.sh
./tests/source-trash.sh
./tests/runner.sh "$PWD/轻松解压.app/Contents/Helpers"
./scripts/package.sh
(cd dist && shasum -a 256 -c 轻松解压-1.0-build15-arm64.dmg.sha256)
```

打包脚本复用刚刚测试的应用，生成 DMG 并只读挂载，核验应用签名、逐文件内容和 Applications 链接，再卸载并写入 SHA-256 校验文件。打包不会提交 Git、上传或发起公证。

## 第三方组件

应用随附 [Ziplark 和 7-Zip 的许可声明及源码链接](../vendor/licenses/ENGINES.txt)、[7-Zip 许可](../vendor/licenses/7-Zip.txt)、[GNU LGPL 2.1](../vendor/licenses/LGPL-2.1.txt)、[Ziplark 许可](../vendor/licenses/Ziplark.txt)和[相关组件声明](../vendor/licenses/Ziplark-Third-Party.md)。界面使用 [Liquid Glass](../Interface/LiquidGlass-LICENSE) 和 [Unsplash 远山背景](https://images.unsplash.com/photo-1469474968028-56623f02e42e)。构建脚本会从锁定版本的界面依赖中收集其余许可并写入应用包。

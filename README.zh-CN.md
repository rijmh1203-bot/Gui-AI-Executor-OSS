# Gui AI Executor

[English](README.md) · [MIT 许可证](LICENSE) · [下载 v0.7.0-rc.1](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/releases/download/v0.7.0-rc.1/Gui-AI-Executor-OSS-0.7.0-rc.1.zip)

Gui AI Executor 是 Windows 上的本地 AI 编程任务治理工具。它帮你确认操作对象是正确的 Git 仓库，预览本次任务会选用哪些保护措施，并将验收证据和交接信息留在项目中，方便下次会话继续。

## 五分钟试用

准备 Windows、PowerShell 7.4 或更新版本和 Git for Windows。从[发布页](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/releases/tag/v0.7.0-rc.1)同时下载 ZIP 和校验文件，按[安装说明](docs/install.md)校验并解压。在工具目录执行以下命令。

```powershell
.\gui-executor.ps1 Doctor
.\examples\run-demo.ps1 -Directory (Join-Path $env:TEMP 'gui-executor-demo-cn')
```

示例会创建一个小型 Git 仓库，预览文字改动任务，初始化项目记忆，再从另一个 PowerShell 进程读取交接记录。每次演示使用新的目录。可查看[实测终端输出](docs/demo-output.md)。

## 能力和边界

- `Plan` 校验目标 Git 仓库并生成 JSON 预览，项目和工具安装目录都不会产生状态写入。调用 `Start` 才会执行选中的本地组件。
- 阶段任务可初始化 Budget Guard 和 Context Selector。完整任务还能初始化 Model Router 和 Memory Compressor；路由是参考建议，记忆写入依据需要人工核实。
- `Init` 创建独立的 `.gui-executor` 目录并保护已有内容。`Handoff` 读取项目内的交接文档。
- L4 任务停在人工审核。工具没有接管操作系统，也没有拦截外部应用内的模型请求或工具调用。预算、费用和工具调用统计依赖调用者提供真实记录。
- `Verify` 在本机执行脚本语法、JSON 和 Windows 集成测试。项目本身的构建、业务测试和代码修改，仍由实际开发者或编程 Agent 完成。

当前是首个公开预发行版 `0.7.0-rc.1`，工具可离线使用。GitHub Actions 在 Windows Runner 上生成并解压发行包，然后从解压目录跑验证与 Worktree 回归。欢迎经常切换仓库、Worktree 或编程会话的 Windows 开发者反馈使用体验。查看[实际 CI](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/actions/workflows/windows.yml)、[发布记录](CHANGELOG.md)和[路线图](ROADMAP.md)。

[安装与更新](docs/install.md) · [快速入门](docs/quickstart.md) · [配置](docs/configuration.md) · [架构](docs/architecture.md) · [排错](docs/troubleshooting.md) · [贡献](CONTRIBUTING.md)

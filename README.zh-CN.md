> [English](./README.md) · 简体中文

# ios-vibe-harness

一个面向 Cursor / Codex / Claude Code 的 Skill，用于在 **真机 iPhone** 和 **iOS 模拟器** 上做 AI 驱动的 UI 测试与调试。

- 不引入 npm 包、MCP 服务或 Python pip 依赖；真机录屏额外使用 FFmpeg。
- 兼容任何能执行 Shell 命令的 AI Agent。
- 真机和模拟器统一通过 WebDriverAgent (HTTP) 驱动，动作语义一致。
- 内建：iOS 系统弹窗自动处置、测试会话工件归档、设备/崩溃日志抓取、屏幕录制、状态栏整理。

## 环境要求

- macOS（Apple Silicon 或 Intel 均可）。
- Xcode（必须装 App Store 的完整版，不是只装 CLI Tools）——用于构建 WebDriverAgent。
- 真机录屏还需要 FFmpeg（`brew install ffmpeg`）以及已启动的 WDA（`bin/ios-harness setup`）。
- 如果要驱动真机 iPhone，需要一个 Apple Developer 账号（免费 Apple ID 也可以，但每 7 天要重签）。
- 一台 **开启了 Developer Mode** 的 iPhone（设置 → 隐私与安全性 → 开发者模式），或者一个已启动的 iOS Simulator，二选一即可。

## 安装方式

整个 Skill 就是一个文件夹。把它（或者它的软链）放到你 Agent 的 skills 目录下：

- **Claude Code** → `~/.claude/skills/ios-vibe-harness/`
- **Cursor** → `~/.cursor/skills/ios-vibe-harness/`
- **Codex CLI** → `~/.codex/skills/ios-vibe-harness/`（并把它加进 codex 配置）
- **项目级**（以上任一种） → `<项目>/.claude/skills/ios-vibe-harness/`，依此类推

示例：一次性把当前文件夹软链到三个位置。

```bash
ln -s "$(pwd)" ~/.claude/skills/ios-vibe-harness
ln -s "$(pwd)" ~/.cursor/skills/ios-vibe-harness
ln -s "$(pwd)" ~/.codex/skills/ios-vibe-harness
```

链好之后重启 Agent 让它发现 Skill。Agent 会在用户请求语义匹配 `SKILL.md` 中的 `description` 时自动加载它。

## 验证是否生效

在任一支持的 Agent 里问：

> "列一下你能看到的 iPhone 和模拟器，告诉我连了什么。"

Agent 应该会执行 `bin/ios-harness doctor` 和 `bin/ios-harness devices`，然后总结结果。

你也可以直接在终端里跑试一下：

```bash
bin/ios-harness doctor
bin/ios-harness devices
```

## 目录结构

```
ios-vibe-harness/
├── SKILL.md                  # AI Agent 自动加载的入口文档
├── README.md / README.zh-CN.md
├── bin/
│   └── ios-harness           # 统一 CLI 分发器
├── lib/                      # 每个 verb 一个 bash 模块
├── python/                   # WDA HTTP 客户端 + 解析器（纯 stdlib）
├── data/
│   ├── popup_rules.json      # 可识别的 iOS 系统弹窗目录
│   └── coordinates.json      # iPhone 屏幕尺寸参考表
├── references/               # 按需阅读的长文档
└── examples/                 # 完整工作流示例
```

## 它跟其他方案的关系

- `**ios-vibe-harness`（本仓库）**——自包含的 Skill 文件夹，AI 直接调 `bin/ios-harness <verb>`。适合任何想让 AI Agent 原生做 iOS 测试、又不想引入额外 daemon 或为每个 Agent 单独配置的场景。
- `**appium` + `appium-xcuitest-driver`**——重量级、多语言、需要后台 server。适合已有 JS/Java/Python WebDriver 测试套件需要复用的场景。
- `**xcrun simctl` / `xcrun devicectl`**——Xcode 自带工具，做手动操作没问题，但没有 UI 扫描、没有弹窗处理、没有会话归档。

本 Skill 底层使用 WebDriverAgent（即 `appium-xcuitest-driver` 的核心），但**不依赖 Appium 本体**。

## AI 阅读顺序

1. `SKILL.md`（自动加载）。
2. 第一次驱动真机时，按需阅读 `references/TROUBLESHOOTING.md`。
3. 遇到不熟悉的弹窗时，查 `references/POPUP_CATALOG.md`。
4. 写复杂测试用例时，参考 `references/EXAMPLES.md` 和 `examples/login-flow.md`。

## 许可

MIT，与 WebDriverAgent 一致。WebDriverAgent 本体的版权归 Facebook / Apple Inc. / Appium 项目所有；我们不打包它，而是首次使用时通过 git clone 拉取。
## 验证流程更新

默认 WDA 固定为 `v16.15.3`，按源码、Xcode、平台和签名配置复用构建缓存。`scan --query Email --query Password` 从同一份快照检查多个标签；`tap-on --identifier login --wait 5s` 合并等待与点击，未命中或存在歧义时明确失败。

截图同时生成完整 PNG、长边 1280 px 的 JPEG 预览及坐标信息；支持 `--from ... --crop ...` 复用原图。优先查看 `preview_path`。会话归档前会停止所属录屏与日志采集，并验证 ZIP。真机录屏使用 WDA MJPEG + FFmpeg，输出无声 H.264 MP4，10 fps、长边 1280 px。收到编码帧才报告启动成功，录制异常时不会把残缺视频误报为归档成功。

回归测试：`python3 -m unittest discover -s tests -v`，需要本机 HTTP 端口权限；录屏集成测试还需要 FFmpeg/ffprobe。实测数据见 [验证记录](references/VALIDATION.md)。

# SystemEQ for Mac

**免费、开源的 macOS 13+ 系统级参数均衡器**

调节 Mac 上的每一种声音——Spotify、YouTube、Apple Music，任何声音都不例外。10/31 段参数均衡器，内置收录 8,666 款耳机的 AutoEQ 数据库，并配有听力校准、房间调校工具和实时可视化器。无订阅，无遥测。

[![macOS](https://img.shields.io/badge/macOS-13%2B-blue)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5.9-orange)](https://swift.org)
[![许可证：GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![下载](https://img.shields.io/github/v/release/denzam/SystemEQ-for-Mac?label=download)](https://github.com/denzam/SystemEQ-for-Mac/releases/latest)
[![网站](https://img.shields.io/badge/website-denzam.github.io-black)](https://denzam.github.io/SystemEQ-for-Mac/)
[![应用下载量（DMG 和 ZIP）](https://denzam.github.io/SystemEQ-for-Mac/app-downloads.svg)](https://github.com/denzam/SystemEQ-for-Mac/releases)

> 🇬🇧 [English](README.md) | 🇺🇦 [Українська](README.ua.md) | 🇮🇹 [Italiano](README.it.md) | 🇨🇳 **简体中文**
>
> **[跳转到安装](#installation)**

![SystemEQ for Mac — 主窗口](Docs/screenshots/01-main.jpeg)

## 📸 截图

| 主菜单 | AutoEQ 数据库 | 校准 | 可视化器 |
| :---: | :---: | :---: | :---: |
| [![主菜单](Docs/screenshots/01-main.jpeg)](Docs/screenshots/01-main.jpeg) | [![AutoEQ](Docs/screenshots/07-autoeq-library.png)](Docs/screenshots/07-autoeq-library.png) | [![校准](Docs/screenshots/02-calibration-mode.png)](Docs/screenshots/02-calibration-mode.png) | [![可视化器](Docs/screenshots/15-visualizer-active.jpeg)](Docs/screenshots/15-visualizer-active.jpeg) |

| 主观房间调校 | 共振查找器 | 外观与设置 |
| :---: | :---: | :---: |
| [![房间调校](Docs/screenshots/04-room-tuning.png)](Docs/screenshots/04-room-tuning.png) | [![共振查找器](Docs/screenshots/05-resonance-sweep.png)](Docs/screenshots/05-resonance-sweep.png) | [![设置](Docs/screenshots/10-settings-language.jpeg)](Docs/screenshots/10-settings-language.jpeg) |

### 更多截图

| 校准（滚动后） | 房间调校（滚动后） | 共振查找器（滚动后） |
| :---: | :---: | :---: |
| [![校准参考电平](Docs/screenshots/02-calibration-lower.png)](Docs/screenshots/02-calibration-lower.png) | [![房间调校共振](Docs/screenshots/04-room-tuning-lower.png)](Docs/screenshots/04-room-tuning-lower.png) | [![共振列表](Docs/screenshots/05-resonance-lower.png)](Docs/screenshots/05-resonance-lower.png) |

| 设置 — 启动与通用 | 设置 — 更新、数据库与链接 |
| :---: | :---: |
| [![设置：启动](Docs/screenshots/10-settings-middle.jpeg)](Docs/screenshots/10-settings-middle.jpeg) | [![设置：下方分区](Docs/screenshots/10-settings-lower.jpeg)](Docs/screenshots/10-settings-lower.jpeg) |

| AutoEQ — 固定频段预览 |
| :---: |
| [![AutoEQ 固定频段预览](Docs/screenshots/07-autoeq-lower.png)](Docs/screenshots/07-autoeq-lower.png) |

## 🆕 1.5.1 更新内容

- 四种外观主题：System、Light、Dark 和 Vice Neon。
- 房间调校、听力补偿、已保存的配置文件和 A/B 对比现已整合到校准窗口中。
- 原生 Process Tap 缓冲区选择器，可从“自动”一直调到 8–1024 帧。
- 支持按测量设备区分的 AutoEQ 测量数据，以及 Alpagan Barut 制作的社区 Beyerdynamic DT 770 Pro X 预设。

## ✨ 功能

### 核心功能

- **10/31 段参数均衡器** —— Biquad 滤波器音频处理（10 或 31 个频段）
- **AutoEQ 数据库** —— 8,666 款耳机型号、8,851 个预设（SQLite，18 MiB）
- **实时可视化** —— 频谱、波形、粒子、迷幻
- **校准模块** —— 听力测试 + 自定义配置文件 + A/B 对比
- **主观房间调校** —— 凭听觉调校房间响应
- **共振查找器** —— 通过正弦扫频找出轰鸣或鸣响的频率
- **原生系统音频捕获** —— macOS 14.4+ 上使用 Process Tap；BlackHole 仍作为自动回退方案
- **预设管理** —— 保存、加载并整理你的 EQ 设置
- **按输出设备自动切换预设** —— 可选择在更换物理输出设备时重新应用已保存的预设
- **登录时启动** —— 可选的 macOS 登录项
- **菜单栏模式** —— 可选择隐藏 Dock 图标，同时保留菜单栏控件
- **多语言** —— 英语、意大利语、乌克兰语、简体中文
- **外观主题** —— System、Light、Dark 和 Vice Neon，搭配玻璃质感窗口

### 音频引擎

- **音频后端** —— 原生 Process Tap 和 BlackHole（AUHAL）。在 2026 年 9 月针对 Scarlett 的 48 kHz 回环测试中，不同配置下测得原生模式约 11 ms、BlackHole 约 25 ms；这些是历史观测值，并不保证当前构建版本的表现。[测量背景](Docs/PerfBudget.md#physical-loopback-latency-2026-09-25)。
- **vDSP Biquad 滤波器** —— 批量滤波使用 Apple Accelerate vDSP。
- **峰值表** —— 实时音频电平监测
- **削波保护** —— 自动增益削减与前置增益控制
- **键盘音量** —— 所选设备支持时使用 macOS 的音量控制；对于没有硬件音量的原生输出，还可选择通过辅助功能的媒体键访问来控制软件音量
- **原生缓冲区选择器** —— 在 Process Tap 上可选“自动”或 8–1024 帧，应用时不会丢失输出音量、静音状态或前置增益

### AutoEQ 集成

- **SQLite 数据库** —— 本地离线搜索使用 SQLite FTS5。
- **离线 SQLite + 网络回退** —— 即时本地数据库搜索，并以 GitHub 作为回退
- **ParametricEQ 与 GraphicEQ** —— 完整格式支持
- **按测量设备区分的测量数据** —— 当同一耳机型号有多组测量数据时，可选择对应的测量设备；现有收藏会安全迁移

## 🚀 快速开始

### 系统要求

- macOS 13.0（Ventura）或更高版本
- Apple Silicon 或 Intel Mac
- [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole)（macOS 13–14.3 必需；macOS 14.4+ 可选作回退或手动后端）
- 4GB 内存（建议 8GB）

### 安装 <a id="installation"></a>

1. 在 ** → 关于本机** 中查看 macOS 版本。SystemEQ 需要 **macOS 13 Ventura 或更高版本**，并支持 Apple Silicon 和 Intel Mac。
2. 打开 [最新 GitHub 发布版](https://github.com/denzam/SystemEQ-for-Mac/releases/latest)。在 **Assets** 下选择名为 **SystemEQ-vX.Y.Z.dmg** 的文件，其中版本号请使用该发布版显示的编号。
3. 打开 DMG，将 **SystemEQ for Mac** 拖到 **应用程序**，然后从那里启动它。

#### 音频设置

**macOS 13–14.3**

1. 安装 [BlackHole 2ch](https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg)。仅在安装程序要求时重启 Mac；否则安装完成后退出并重新打开 SystemEQ。
2. 在 SystemEQ 中打开 **音频路由 → 音频引擎** 并选择 **BlackHole**。
3. 在 SystemEQ 中将耳机或扬声器选为输出设备。
4. 在 Mac 上打开 ** → 系统设置 → 声音 → 输出**，然后选择 **BlackHole 2ch**。
5. 点击 **启用 EQ**，如果 macOS 提示，请授予麦克风访问权限。

**macOS 14.4 或更高版本**

1. 在 SystemEQ 中打开 **音频路由 → 音频引擎**，并保持为 **自动**。
2. 在 SystemEQ 和 macOS 中都选择耳机或扬声器作为输出设备。
3. 点击 **启用 EQ**，如果 macOS 提示，请允许“系统音频录制”。

如果 SystemEQ 要求你使用 BlackHole，请按照上文 macOS 13–14.3 的步骤操作。

在 **AutoEQ** 标签页中搜索你的耳机型号，然后用 **⚡ 快速导入** 导入预设，或者在 **均衡器** 中调整频段。

#### 其他安装方式

你也可以从同一个发布页面下载 **ZIP**，解压后将应用移到 **应用程序**。自 v1.4.6 起，官方应用和 DMG 均使用 Developer ID 签名并经 Apple 公证。对于 v1.4.4 及更早的版本，请遵循对应发布版的安装说明。

如果你已经在使用 **Homebrew**，它也是一种安装方式。

```bash
brew trust denzam/systemeq
brew install --cask denzam/systemeq/systemeq
```

Homebrew 6.0 要求每台 Mac 针对此 tap 执行一次 `brew trust`。在 Homebrew 5 及更早版本上，请跳过该命令。

若要**从源代码构建**，请在 Xcode 中打开项目并按 **⌘R**。

```bash
git clone https://github.com/denzam/SystemEQ-for-Mac.git
cd SystemEQ-for-Mac
open "SystemEQ for Mac.xcodeproj"
```

### 更新

从 v1.4.6 起，通过“设置 → **应用更新** → **检查应用更新**”会打开更新窗口。当有兼容的新版本可用时，你可以在该窗口中选择下载、安装并重启 SystemEQ。更新程序会在安装前验证已签名的更新信息与安装包；自动检查默认关闭。你可以在“设置”中开启每日后台检查，在 SystemEQ 运行时执行，包括通过登录项自动启动时。下载与安装始终在你选择后才开始。EQ 设置与配置文件仍保存在本地。更新检查会联系 GitHub，并包含应用和更新程序的版本号，但不会发送你的音频、EQ 设置或系统配置信息。

对于没有内置安装程序的版本，需要手动更新一次：退出 SystemEQ，下载新的安装包，并替换 `/Applications` 中的应用。如果通过 Homebrew 安装，请改用 `brew upgrade --cask systemeq`。

## 🛠️ 架构

```text
macOS 14.4+: System Audio → Process Tap → vDSP Biquad EQ → Physical Output

Fallback:     System Audio → BlackHole 2ch → vDSP Biquad EQ → Physical Output
```

**无需使用多输出设备（Multi-Output Device）。** 自动路由会在可用时使用 macOS 原生引擎；保留 BlackHole 是为了兼容性和回退。

### 技术细节

- **CoreAudioEngine**：底层 AUHAL 双路 I/O、无锁环形缓冲区
- **BiquadFilterVDSP**：批量滤波使用 Apple Accelerate vDSP。
- **SPSCRingBuffer**：使用 C11 原子操作的无锁 SPSC 缓冲区
- **EQDatabase**：SQLite，18 MiB，8,666 款耳机型号

## 📁 项目结构

```text
SystemEQ for Mac/
├── Audio/              # Core Audio processing
│   ├── CoreAudioEngine.swift
│   ├── AudioRouter.swift
│   ├── BiquadFilterVDSP.swift
│   ├── CalibrationEngine.swift
│   └── SPSCRingBuffer.swift
├── Data/               # Data models and database
│   ├── EQDatabase.swift
│   ├── AutoEQModels.swift
│   └── PresetPersistence.swift
├── Features/           # UI views
│   ├── EqualizerView.swift
│   ├── AutoEQView.swift
│   ├── CalibrationView.swift
│   ├── VisualizerView.swift
│   └── RoutingView.swift
├── DesignSystem/       # Design tokens and components
├── Resources/          # Assets and database
│   └── EQDatabase.db
└── Docs/               # Documentation
```

## 🎯 使用方法

### 均衡器

- 使用滑块调整频段
- 在 10 段和 31 段模式之间切换
- 保存自定义预设以便快速调用
- 应用自动前置增益以防止削波

### AutoEQ 预设

1. 搜索你的耳机型号（共 8,666 款）
2. 选择一个预设（oratory1990、Crinacle 等）
3. 点击“⚡ 快速导入”
4. 如有需要，调整低音增强

你也可以在搜索中包含预设作者，例如 `Beyerdynamic DT 770 Pro X Alpagan Barut`。该社区预设适用于 2025 款标准型号（48 Ω）。

### 校准

1. 将测试频率与固定的 1000 Hz 参考音进行比较
2. 逐个调整频率的音量，使其与参考音匹配
3. 保存配置文件，打开“配置”，然后激活它
4. 使用 A/B 对比来测试不同配置文件

配置文件会保存 31 个频率调节值。实际应用哪些频率由当前启用的 EQ 模式决定：10 段模式会使用与之匹配的频率，而 31 段模式会应用全部 31 个调节值。要使用完整配置文件，请选择 31 段模式。

### 可视化器

- 从 4 种样式中选择：频谱、波形、粒子、迷幻
- 调整强度（0–100%）
- 以 60 FPS 实时执行 FFT

### 房间调校与共振查找器

打开 **校准 → 房间（扬声器）** 即可使用这些工具：

- 使用 **主观房间调校** 凭听觉调校房间响应
- 使用 **共振查找器** 扫频查找轰鸣或鸣响的频率，然后创建用于修正的陷波滤波器

> **注意**：电平匹配和共振评估由用户凭听觉完成，具体使用测试音并在扫频过程中进行。SystemEQ 不会使用校准麦克风执行自动化的房间脉冲响应或声学频率响应测量。

### 按输出设备区分的预设

在 **设置** 中启用 **按输出设备自动切换预设**。SystemEQ 会记住每个物理输出设备上应用的预设，并在你切换输出时重新应用。你也可以在那里启用 **登录时启动**。

## 🎚️ DAW 兼容性（Reaper、Logic、Ableton 等）

SystemEQ 处理的是**系统级音频输出**。DAW 通常会绕过系统输出，直接与你的音频接口通信——因此默认情况下**不会应用** EQ。

| 场景 | 是否应用 EQ？ |
| --- | --- |
| Spotify、YouTube、Apple Music | ✅ 是 |
| DAW → 系统输出（手动配置） | ✅ 是 |
| DAW → 直接连接音频接口（典型情况） | ❌ 否 |
| 通过 Scarlett/Focusrite 进行 DAW 监听 | ❌ 否 |

### 如何配合 DAW 使用 SystemEQ

1. 在 DAW 中，将**输出设备设为 BlackHole 2ch**
2. SystemEQ 应用 EQ，并将音频转发到你的物理输出设备
3. 若要恢复直接监听，请将 DAW 输出改回你的音频接口

**Reaper：** 选项 → 首选项 → 音频 → 设备 → BlackHole 2ch

**Logic：** 偏好设置 → 音频 → 输出设备 → BlackHole 2ch

**Ableton：** 偏好设置 → 音频 → 输出设备 → BlackHole 2ch

> BlackHole 路由会引入缓冲，并可能增加延迟；具体增加幅度取决于设备和配置。

## 📊 项目状态

SystemEQ 的核心 EQ、路由、校准、AutoEQ、按输出设备区分的预设和可视化器功能均已上线，并处于积极维护中。

## 🩺 故障排除

### `Error: Refusing to load cask ... from untrusted tap`

在你将该第三方 tap 标记为受信任之前，Homebrew 6.0 不会加载它，而 tap 所有者无法代你完成这一操作。每台 Mac 运行一次以下命令，然后照常安装或升级：

```bash
brew trust denzam/systemeq
brew upgrade --cask systemeq   # or: brew install --cask denzam/systemeq/systemeq
```

在 Homebrew 5 及更早版本中不存在 `trust` 命令——跳过它即可。

### 更新后应用再次请求麦克风访问权限

即使应用已经签名并公证，首次使用时仍需发起一次音频权限请求。ad-hoc 构建或签名身份变更可能导致再次请求；兼容的 Developer ID 签名可让 macOS 将更新识别为同一应用。参见 [Apple 的代码身份说明](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)。

### macOS 提示应用“无法打开”

请查看你所下载版本对应的签名与安装说明。截至 v1.4.4 的版本和本地 ad-hoc 构建采用的签名策略与 v1.4.6 的 Developer ID 发布流程不同。对于已签名并公证的安装包，请从官方发布页面重新下载；如果仍然受阻，请反馈 macOS 的确切提示信息与应用版本。

### 设置完成后没有声音

在 macOS 14.4+ 上，请先在设置 → 音频后端中选择 **自动**，然后重新启用 EQ。系统输出应保持在你的物理设备上。如果自动模式发生回退或无法启动，请安装 BlackHole 并按照下方的 BlackHole 设置步骤操作。

在 **设置 → 音频后端** 中选择 **BlackHole**，然后在 **路由** 中选择扬声器或耳机作为输出。将 **BlackHole 2ch** 设为 macOS 系统输出，点击 **启用 EQ**，并保持 SystemEQ 运行。

### 切换到 BlackHole 后声音变小

macOS 会为每个输出设备单独保存音量级别。切换到 BlackHole 后，请使用键盘音量键或在 macOS 的声音设置中调高系统音量。

## ⚠️ 安全须知

- 本应用**未启用沙盒**（与 CoreAudio/AUHAL 虚拟音频设备不兼容）
- **无遥测、分析或数据收集** —— 所有数据都保留在你的 Mac 上
- 请仅从官方 [GitHub Releases](https://github.com/denzam/SystemEQ-for-Mac/releases) 安装
- 从 v1.4.6 起的官方版本均使用 Developer ID 签名并经 Apple 公证；分发检查会在发布前验证签名和已附加的公证票据

### 安全审计

代码库会定期通过自动化安全扫描进行审计。发现的问题及其解决进展记录在 [SECURITY.md](SECURITY.md) 中；修复会随下一个版本发布，并列入 [CHANGELOG.md](CHANGELOG.md)。

发现了问题？请参阅 [SECURITY.md](SECURITY.md) 了解如何报告。

## 🤝 参与贡献

欢迎参与贡献——包括错误报告、文档、翻译、社区 EQ 预设和聚焦明确的代码改动。开始之前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。对于较大的改动或新功能，请先提交 issue 或发起 [GitHub 讨论](https://github.com/denzam/SystemEQ-for-Mac/discussions)，以便在编写代码前商定改动范围。

1. Fork 项目
2. 每次克隆后启用一次 pre-commit 钩子：
   ```bash
   git config core.hooksPath .githooks
   ```
   它会格式化已暂存的 Swift 文件，并运行与 CI 相同的 SwiftFormat 和 SwiftLint 检查，这样推送时就不会因本地本可发现的问题而失败。
3. 创建功能分支（`git checkout -b feature/AmazingFeature`）
4. 提交你的改动（`git commit -m 'Add AmazingFeature'`）
5. 推送到该分支（`git push origin feature/AmazingFeature`）
6. 向 `main` 发起 Pull Request，并说明改动了什么以及你是如何测试的。维护者会审阅每个 PR；写入权限、合并决策与发布均由维护者掌握，审阅按尽力而为的原则进行，不保证具体时限。

## 📄 许可证

**GNU General Public License v3.0** —— 详见 [LICENSE](LICENSE)。

SystemEQ 是自由软件。你可以使用、修改和再分发它，但任何再分发的版本（包括 fork 和衍生作品）也必须以 GPLv3 发布，并提供完整源代码。不允许闭源 fork；商业分发仍须遵守 GPLv3 的源代码与许可证义务。

第三方组件及其许可证列于 [THIRDPARTY.md](THIRDPARTY.md)。

## 🙏 贡献者与致谢

感谢以下报告、调查并与 SystemEQ 分享成果的贡献者：

- **Daniel Gális**（[@mstcgalis](https://github.com/mstcgalis)）—— 报告、调查并修复了多声道共振查找器扫频及测试音崩溃问题（[#37](https://github.com/denzam/SystemEQ-for-Mac/pull/37)）。
- **Alpagan Barut**（[@AlpaganB](https://github.com/AlpaganB)）—— 社区 EQ 预设支持、Beyerdynamic DT 770 Pro X（2025，48 Ω）预设、贡献者文档，以及多个社区预设的 CI 覆盖（[#39](https://github.com/denzam/SystemEQ-for-Mac/pull/39)、[#40](https://github.com/denzam/SystemEQ-for-Mac/pull/40)）。

### 项目致谢

- Jaakko Pasanen 的 [AutoEQ](https://github.com/jaakkopasanen/AutoEq) —— EQ 预设数据库
- Existential Audio 的 [BlackHole](https://github.com/ExistentialAudio/BlackHole) —— 虚拟音频驱动
- [oratory1990](https://www.reddit.com/r/oratory1990/) —— 耳机测量与研究

同时感谢 **Michel**、**Renato**、**David** 和 **Alberto** 一路以来的支持与建议。

## 💖 支持开发

- 🍺 [Buy Me a Coffee](https://buymeacoffee.com/denzam)
- 💝 [GitHub Sponsors](https://github.com/sponsors/denzam)

## 📧 联系方式

- **GitHub**：[@denzam](https://github.com/denzam)
- **问题 / 错误报告**：[GitHub Issues](https://github.com/denzam/SystemEQ-for-Mac/issues)
- **问题 / 想法**：[GitHub Discussions](https://github.com/denzam/SystemEQ-for-Mac/discussions)

---

**用 ❤️ 为音频社区打造**

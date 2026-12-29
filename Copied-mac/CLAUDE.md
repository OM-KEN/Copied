# Copied · macOS

工作目录为 `Copied-mac/`。只维护 `CLAUDE.md`，保留 `AGENTS.md → CLAUDE.md` 的符号链接。默认不改 Windows 端。

## 按任务查阅

- 产品行为与取舍见 `DESIGN.md`，视觉、尺寸和动效见 `UI_GUIDELINES.md`。
- 涉及剪贴板、弹窗、插件、快捷键或系统兼容性时，先查 `Reports/ImplementationConstraints.md` 对应章节，保留其中的防回归约束。
- 原生 Swift / AppKit / SwiftUI，无 Xcode 工程。构建需要 Xcode 26，最低系统为 macOS 14。新增源码或资源时同步 `build.sh` 的 SOURCES / RESOURCES。版本取自 `VERSION`，保留 Info.plist 中的占位符。
- 新文案使用 `String(localized:)`，同步 `Localizable.xcstrings` 的简中、英文和繁中。语言相关检测统一走 `AppLanguage`。

## 不可破坏的行为

- 启动先记录剪贴板 changeCount。启动提示不读写内容、不播放复制声，真实复制立即取代它。
- 只用 `pasteboard.types` 判断类别。访问正文、图片、文件前先核实隐私标记及 revision。敏感内容只给安全确认，临时或自动生成内容静默处理，均不得留快照或接受迟到结果。
- 不在日志、反馈或测试中暴露真实剪贴板内容、路径和设备信息。复现只用合成数据。排错时用最少的临时诊断对比正常和异常路径，验证后移除。
- 异步结果只更新对应的 revision 和展示轮次。默认、轻打扰、仅提醒的显示策略与检测开关分离。重现使用内存快照，不重复复制、不播放复制声、不延长保留时间。
- 完整卡片使用非激活的 `ToastPanel`。折叠时不抢焦点，点击走 SwiftUI Button → ToastCommand。展开后正文可选中，暂停自动关闭和快速触发。不得新增全局 Event Tap 或左键监听绕过原生点击。
- 插件只允许声明式 JSON 和有预算的正则，不执行代码。保留图片解码保护、生成标记与 Lithe 防回环校验。公式显示与复制使用同一次舍入。
- 菜单与设置共享状态。权限变更后，须确认新实例已启动再退出旧实例。问题反馈只打开可供用户检查的草稿或模板。

## 验证与交付

- 按改动选用 `run-tests.sh` 内对应的编译和运行段落，保留编译参数及依赖。跨模块或发布前运行 `./run-tests.sh`。构建用 `./build.sh`，启动用 `open .build/Copied.app`。
- 改动弹窗点击、焦点或视觉时，用合成内容实际触发相应场景，检查结果和相邻交互。系统特有现象先和原生最小示例对照。
- 修改 Git 状态或创建 Release 前读取 `git-push` 技能。默认只处理 `Copied-mac/`，根目录两份 README 须逐文件取得本次授权。提交、推送、发布分别确认授权。
- 打包用 `./create-dmg.sh`（产出 `.build/Copied-<VERSION>.dmg` 及 `.sha256`），更新 Sparkle feed 用 `./update-appcast.sh [--notes <说明.md>] [--critical]`。保留仓库中的背景原图，发布前实际检查挂载后的布局。
- Release Notes 先提供中文草稿，等 OM 确认或回传后补英文，除非明确要求跳过。保留回传的中文原文，英文只描述英文界面可用的功能。重要更新依赖正文标记，不按版本推断。发布后核对附件名称、大小和 SHA-256。

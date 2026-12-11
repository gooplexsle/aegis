---
version: 1
slug: "sources-agentpet-petappicons-swift"
primary_target: "Sources/AgentPet/PetAppIcons.swift"
related_targets: ["Sources/AgentPet/AppDelegate.swift", "Sources/AgentPet/Resources/Icons", "Packaging/Info.plist", "scripts/build_icons.py", "scripts/package.sh"]
---

# AgentPet 应用与菜单栏图标

范围：既有柴犬身份的局部扩展，Operate 模式；应用图标与菜单栏入口共用同一角色，设置控件、行为与桌宠图集保持原样。

## 图形与来源

- 应用图标复用 `Sources/AgentPet/Resources/Shiba/idle.png` 中的橙色与奶油色柴犬及青绿色围巾，裁成头像构图，配梅紫色圆角 macOS 底板；没有新的生图任务。母版 `Sources/AgentPet/Resources/Icons/AppIcon.png` 为 1024×1024，`Packaging/AppIcon.iconset/` 与 `Packaging/AppIcon.icns` 覆盖 16–1024 像素规格。
- 菜单栏头像源自原创矢量 `artwork/app-icons/MenuBarTemplate.svg`，以尖耳、脸颊与笑脸延续柴犬辨识度。黑色透明底 PNG 提供 18/36/54 像素表示，统一 18 pt；`NSImage.isTemplate = true` 由 macOS 自动着色。仅替换原菜单栏爪印。
- `PetAppIcons.swift` 共享加载资源，`AppDelegate` 在启动时设置图标。打包脚本复制 ICNS 与 PNG，`Packaging/Info.plist` 的 `CFBundleIconFile` 指向 `AppIcon`。

## 重建与证据

在工程目录执行 `/usr/bin/python3 scripts/build_icons.py`，再执行 `./scripts/package.sh`。重建依赖 Pillow、ImageMagick 与 macOS `iconutil`，仅供开发使用。来源、源文件哈希和规格记录在 `artwork/app-icons/manifest.json`；尺寸及浅深底预览为 `artwork/app-icons/icon-preview.png`。

`.impeccable/review/icons-native.png` 是从打包 ICNS 与模板资源经 AppKit 离屏渲染的原生证明，展示浅深底下的 18 pt 模板着色；不是桌面截图或真实菜单栏视觉验收。已有 `.impeccable/review/icon-release-verification.json` 与 `icon-swift-test.log` 记录运行进程、打包资源一致性、签名验证及 36 项测试通过。本次文档更新只读取这些证据，未重跑生成、构建或测试。

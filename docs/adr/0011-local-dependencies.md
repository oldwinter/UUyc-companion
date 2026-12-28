# ADR-0011　用本地 Swift 包支持仅装命令行工具的构建环境

## 状态

已采用

## 背景

项目使用的 macOS 27 SDK 中，SwiftUI 的 `@State` 依赖完整 Xcode 才提供的宏插件。另一个依赖 AboutKit 无法公开获取。

## 决策

将 PermissionFlow 和 TourKit 作为本地 SwiftPM 包维护，替换依赖该宏的状态声明。移除 AboutKit，改由仓库内的 SwiftUI 代码提供「关于」窗口。

## 后果

这几项依赖不再要求开发者安装完整 Xcode 或取得私有包访问权。升级内置副本时，需要核对各自 `VENDORED.md` 记录的本地改动。

## 依据

- 文件　[Package.swift](../../Package.swift)、[Vendor/PermissionFlow/VENDORED.md](../../Vendor/PermissionFlow/VENDORED.md)、[Vendor/TourKit/VENDORED.md](../../Vendor/TourKit/VENDORED.md)、[AboutWindow.swift](../../Sources/UUDisplay/AboutWindow.swift)
- 提交　[2126057](https://github.com/oldwinter/UUyc-companion/commit/2126057e2bdbb408c5d9c8340aa73c8a83b9f29d) 内置 PermissionFlow、[e59e3d6](https://github.com/oldwinter/UUyc-companion/commit/e59e3d6bb31ccdbedc2b2c3fb344393894f3d5a2) 内置 TourKit、[07d52c9](https://github.com/oldwinter/UUyc-companion/commit/07d52c9a79166ee46d4de66670664bb9a44e6a74) 移除 AboutKit

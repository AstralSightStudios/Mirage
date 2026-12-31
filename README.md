# Mirage

**Mirage** 是专为 **qemu-miwear** 设计的一站式原生 macOS 模拟器管理器与调试工作台。

参考 Apple Xcode **Devices & Simulators** / **Device Hub** 的交互范式构建，深度融合 QEMU 模拟核心与伴侣端（companion core）的设备管理能力，让固件导入、镜像构建、模拟运行、外设交互、应用安装与 NSH 调试无缝汇聚在单一的原生界面中。

---

### 设备 Profile
- 内置的预设 Profile：
  - **Xiaomi Watch S5**
  - **REDMI Watch 6**
  - **Xiaomi Smart Band 9**
  - **Xiaomi Smart Band 10**
  - **Xiaomi Smart Band 11**
  - **Xiaomi Smart Band 9 Pro**
  - **Xiaomi Smart Band 10 Pro**
- 支持自定义 Profile，灵活配置屏幕分辨率、圆角、芯片架构、按键映射与闪存分区布局。

## 编译与运行

### 环境要求
- macOS 14.0+ (推荐 macOS 15+)
- Xcode 16+
- Rust 1.80+ (`cargo`)
- Homebrew 工具：`brew install xcodegen glib pixman meson ninja pkgconf`

### 快速开始
1. **初始化并拉取 Git 子模块**：
   ```bash
   git submodule update --init
   ```
   （构建不需要递归拉取 `External/qemu-miwear` 内部的嵌套 `roms/*` 子模块；在 Windows 上使用 `--recursive` 可能会因 `edk2` 路径过长导致检出失败。）

2. **编译 QEMU 模拟核心**：
   ```bash
   make qemu
   ```
   `Mirage.app` 的构建阶段会把 `qemu-system-arm` 及其动态库打包进应用。

3. **生成 Xcode 工程并编译**：
   ```bash
   xcodegen generate
   xcodebuild -project Mirage.xcodeproj -scheme Mirage -configuration Debug build
   ```

4. **运行**：
   直接在 Xcode 打开 `Mirage.xcodeproj` 运行，或运行构建产物：
   ```bash
   open .build-xcode/Build/Products/Debug/Mirage.app
   ```

5. **CLI 工具**：
   也可以使用随附的命令行工具 `miragectl`：
   ```bash
   swift run --package-path Packages/MirageKit miragectl --help
   ```

### Windows

需要 Swift 6.3、MSVC Build Tools、Windows SDK 和 Rust。在 VS Developer PowerShell 中构建：

```powershell
.\Scripts\build-companion-core.ps1
.\Scripts\build-windows.ps1 -c release
```

如需同步编译最新版 QEMU，可在 MSYS2 UCRT64 环境中运行：

```bash
Scripts/build-qemu-windows.sh "$PWD/.build/windows/qemu"
```

打包分发时可将 `.build/windows/qemu` 放到 `Mirage.exe` 同级的 `qemu/` 目录（同时附带 Swift 运行时 DLL、`*.resources` 目录和 `WindowsAppRuntimeInstaller.exe`）。

companion core 使用同级 `AstroBox-NG` 的组件源码，路径见 `AstroBoxBridge/Cargo.toml`。

Windows 构建脚本自动应用 `Scripts/Patches/` 中的 WinUI 补丁，修复主线程初始化、窗口与对话框
生命周期、文件夹选择及 Win10 缺少 Win11 包依赖 API 时的加载问题。补丁可重复应用，不影响
macOS/Linux 构建。运行需安装 Windows App Runtime 1.5；Win10 实机验证仍待完成。

---

### Mirage-Windows-WPF

为Mirage Windows WPF 维护独立分支,针对 Windows 环境的 Qemu 与UI进行了单独适配.

[Mirage-Windows-WPF](https://github.com/SXM081115/Mirage-Windows-WPF)


## 使用 AstroBox 连接

启动设备后，在设备界面或工作区卡片点击「使用 AstroBox 连接」。需要安装支持此连接入口的 AstroBox 版本。

Mirage 会释放目标设备的内置伴侣连接，通过以下链接传递本次运行的蓝牙桥地址、AuthKey 和设备 MAC：

```text
astrobox://mirage/connect?address=<host:port>&authkey=<32位十六进制密钥>&mac=<蓝牙MAC>
```

三个参数依次为 `address`、`authkey`、`mac`，由 URL 构造器编码。AstroBox 接入蓝牙桥后，仅连接指定 MAC 的设备。首次连接时，按模拟器画面的提示确认配对。

连接进度和结果在 AstroBox 的 Mirage Connect 页面查看。每次只接入一台模拟器；连接另一台时会切换桥接。恢复 Mirage 内置应用管理前，应当先在 AstroBox 断开桥接。

## Q64GL 开发配置

Xiaomi Watch Q64 的 Q64GL 本地实验配置、构建和隔离启动步骤见 [Q64GL.md](Q64GL.md)。

## 许可证

Mirage 项目遵循 AGPL-v3 许可证。引用的 QEMU 与 LittleFS 遵循各自的开源许可证（GPL-2.0 / BSD-3-Clause）。

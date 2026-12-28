<div align="center">

<img src="assets/logo.png" width="160" height="160" alt="Logo" />

# Android Mirroring（安卓镜像）

**🚧 Under Development（开发中）**

<a href="README.md">English</a>

</div>

在 Mac 上镜像并操控你的 Android 手机，使用类似「iPhone 镜像」的原生窗口。基于
[scrcpy](https://github.com/Genymobile/scrcpy)。

当前版本 0.1，属于早期版本，主要在一台手机（一加 15，Android 17）上测试过。

## 功能

 - 手机外形的窗口，带工具栏，以及 Material 3 风格的设置
 - 支持 Wi-Fi 和 USB；手机的地址或端口变了，也能在网络里重新找到
 - 触控板滚动、滑动和甩动，手感和在手机上一样
 - 直接用 Mac 的输入法（拼音等）在手机的任何 App 里打字
 - 双向拖放文件、照片和文字，共享剪贴板
 - 在 Mac 上用 Touch ID 解锁手机（密码保存在钥匙串里）
 - 闲置时自动暂停，节省手机电量
 - 可选：镜像时暂停 AirDrop，让 Wi-Fi 下的动画更流畅
 - 中文和英文界面

不需要 Root。手机已 Root 时，还可以镜像受保护的画面（锁屏密码页、银行 App 等），以及
通过手机热点镜像。

## 要求

 - macOS 13 及以上
 - 使用 Wi-Fi 和手机端 App 需要 Android 11 及以上
 - 在手机的开发者选项里打开 USB 调试或无线调试

## 编译

暂时没有可下载的安装包：App 依赖 Homebrew 的库，只能在编译它的那台 Mac 上运行。

```bash
brew install sdl3 ffmpeg libusb pkg-config meson openjdk@17
brew install --cask android-platform-tools android-commandlinetools
export JAVA_HOME="$(brew --prefix)/opt/openjdk@17"
export ANDROID_HOME="$(brew --prefix)/share/android-commandlinetools"
sdkmanager --licenses

meson setup build
ninja -C build
release/build_macos_app.sh
```

编译结果是 `dist/Android Mirroring.app`，把它拷贝到「应用程序」里。

如果你有 “Developer ID Application” 或 “Apple Development” 证书，会自动用它签名。没有
证书时使用临时签名：「暂停 AirDrop」不可用，每次重新编译后也要重新输入保存过的密码。

### 手机端 App（可选）

它会自动打开无线调试。用 Mac 输入法打字、把文件拖进手机 App 也需要它：

```bash
companion/build_apk.sh
adb install companion/android-mirroring.apk
```

## 第一次连接

 - USB：打开 USB 调试，插上手机，点「连接」。
 - Wi-Fi：打开无线调试，然后在「设置 › 设备」里用二维码或配对码配对。

## 文档（英文）

 - [工作原理](doc/mirror-ui.md)
 - [用 AI 操控手机](doc/ai-ipc.md)（`--ai-ipc`，MCP 服务器）
 - [scrcpy 的 README](README.scrcpy.md)：它的命令行参数都可以使用

## 许可证

本项目自己的代码使用 [MIT 许可证](LICENSE-MIT)。scrcpy 的代码（Copyright (C) 2018
Genymobile，Copyright (C) 2018-2026 Romain Vimont）仍然使用
[Apache License 2.0](LICENSE-APACHE)。详见 [NOTICE.md](NOTICE.md)。

本项目与 scrcpy 的作者、Google 和 Apple 均无关联。遇到问题请不要反馈给 scrcpy。

Ktan Launcher
=============

Ktan Launcher is an iOS launcher for Minecraft: Java Edition published by
**Ktan Labs**. It is a modified build of the open-source **NCLR** project, which
builds on **Horizon**, an independent Minecraft client written in Rust and wgpu.

This repository is not the upstream NCLR repository and Ktan Labs is not its
maintainer. Everything here that comes from NCLR or Horizon keeps its original
copyright and licence; the changes Ktan Labs made are listed in `NOTICE`.

## Licence and attribution

Ktan Launcher is distributed under the **GNU Lesser General Public License
v3.0**, the licence NCLR uses. See `LICENSE`.

Because this is a modified version, LGPL-3.0 section 5 applies:

- the original copyright notices are kept, and `NOTICE` names the upstream
  project, its authors (**ZRXMAXLNX** and **可心**) and the engine (**Horizon**);
- `NOTICE` lists what Ktan Labs changed, so nobody mistakes this build for the
  upstream one;
- the full source of this build is this repository, published under the same
  licence;
- the branding changed, the code did not become proprietary: every right the
  LGPL grants over this work stays in place.

Internal identifiers (`NCLR` class and file prefixes, the `nclr` URL scheme,
`NCLR*` preference keys) keep their names. Renaming them would have made the
diff against upstream unreadable for the people who have to review it.

---

# Ktan Launcher（中文）

Ktan Launcher 是一个面向 iOS 的独立 Minecraft 启动器，由 **Ktan Labs** 发布，以开源项目 NCLR 为基础，并使用开源项目 Horizon 的 Rust 与 wgpu 客户端实现作为游戏引擎。

> **本仓库是 NCLR 的修改版本，不是上游仓库，Ktan Labs 也不是 NCLR 的维护者。**
> 来自 NCLR 与 Horizon 的内容继续适用其原有版权与许可证；Ktan Labs 的改动列在 `NOTICE` 中。

项目由 NCLR 原作者 **ZRXMAXLNX** 与 **可心** 创建；本版本在其基础上更换品牌名称与发行信息，并加入启动诊断与签名流程。

## 关于 Horizon

Horizon 是使用 Rust 与 wgpu 构建 Minecraft: Java Edition 客户端实现的开源项目。Horizon 及其贡献者完成了游戏引擎架构、世界渲染、游戏逻辑、资源格式、网络协议以及大量底层功能。

Ktan Launcher 建立在 Horizon 的工作之上。启动器界面、iOS 平台适配、触控与键盘映射、资源导出链整合、设备端资源组装由 NCLR 完成；本仓库负责品牌、发行、启动诊断与签名流程。

谨向 Horizon 项目、NCLR 项目及所有贡献者致以诚挚敬意。第三方组件继续适用各自的许可证与版权声明。

> **仓库、CI 构建目录和发布的 IPA 不包含任何 Mojang 或 Microsoft 的 Minecraft 专有游戏资源，也不提供游戏资源镜像。**
>
> **No Mojang or Microsoft proprietary Minecraft assets are bundled or redistributed by this repository or its CI artifacts.**

## 版权与资源分发原则

Ktan Launcher 与 Mojang Studios、Microsoft 及其关联公司没有隶属、授权或背书关系。Minecraft 名称、游戏内容、商标及相关权利归各自权利人所有。

本仓库只维护项目自行编写的启动器代码、iOS 适配代码、构建脚本、测试和文档，不分发 Minecraft 客户端 JAR、服务端 JAR、资源索引、纹理、音效、音乐、语言文件、字体、官方库、Realms 或 Xbox 相关二进制，也不附带由官方文件生成的 `ship.hzr3` 等数据束。

仓库通过以下方式避免提交或打包官方游戏资源。

- `.gitignore` 排除 `*.jar`、`.local/`、`horizon-client/`、`assets/objects/` 与 `*.ipa`
- CI 构建使用空的 `SHIP_BUNDLE` 与 `RESOURCE_DIR`
- 发布 IPA 不包含 `horizon-client/26.3` 资源树
- 发布 IPA 不包含 `ship.hzr3`
- Pull Request、Issue 附件和构建缓存不得包含 Mojang 专有资源

## 游戏文件如何获得

玩家启动游戏时，启动器以 Mojang 官方版本清单为准，默认使用官方源和 64 路并发下载。可在「设置 → 资源下载」改用 BMCLAPI 国内源或调整并发数。国内源文件缺失、超时或校验失败时自动使用官方源。设备直接下载并校验文件，已验证的文件留在本地供下次继续使用。首次准备资源时请将 Ktan Launcher 留在前台。

本项目不运营 Minecraft 文件镜像、网盘、种子、代理下载池或资源分发 API，不向其他人转售、转存或分享下载得到的游戏内容。

在线登录、正版验证与 Minecraft 服务访问由 Microsoft 和 Mojang 的官方服务处理。启动器不绕过账号验证、所有权检查、付费流程或数字版权管理。用户需要自行确保自己拥有使用相关游戏内容与在线服务所需的合法资格，并遵守 Minecraft 最终用户许可协议、Microsoft 服务条款及适用法律。

## 作者移植的 Rust 资源导出与设备端组装链

项目包含作者移植并整合的 Rust 资源导出与设备端组装链路。这条链路让 iPhone 使用玩家自己下载的 `client.jar` 在设备上生成 Horizon 所需的数据表，不再依赖预先生成的 `ship.hzr3`，也不需要在电脑上运行资源准备工具。

资源准备流程如下。

1. 从 Mojang 官方版本清单获取当前版本的 `client.jar` 与资源索引
2. `hzr-export` 在设备上读取 JAR 字节码和 Minecraft 数据文件
3. 生成方块、物品、命令、碰撞、生物、渲染、结构、创造模式等 38 组数据表
4. `hzr-device` 将数据表组装为本地资源目录
5. 生成 `horizon-resources.json` 和准备完成标记
6. 所有原始文件与生成结果只保存在当前设备

## TouchController 触控模组

`mods/touch-controller/` 是 [TouchController](https://github.com/TouchController/TouchController) 核心触控操作的 `.hmod` 移植（LGPL-3.0-or-later）。细节、配置项与已知限制见 [docs/touch-controller.md](docs/touch-controller.md)。

## 功能

- iOS 15 及以上，arm64，横屏
- 界面语言支持跟随系统、中文、English 与 Türkçe，可在「设置 → 语言」切换
- Microsoft 与 Minecraft 官方账号登录
- Mojang 官方版本清单与运行资源准备
- 版本、模组、光影与资源包管理
- 触控布局编辑、按键大小与位置调整
- 常驻系统键盘按钮，可通过触控编辑器调整位置和尺寸
- 点按与切换触发方式
- 陀螺仪视角、灵敏度及 X/Y 轴反转
- 外接键盘与鼠标
- 局域网与服务器联机
- Metal 渲染与高刷新率显示
- WASM 模组内存上限可调（设置 → WASM 模组内存，256–4096 MB）
- TouchController 触控模组：`touch_controller.hmod`

## 环境要求

- iOS 或 iPadOS 15.0 及以上
- arm64 设备
- 安装应用需要用户自己的签名证书或有效的侧载环境
- 在线功能需要可用的 Microsoft 账号与 Minecraft: Java Edition 访问资格

## 启动诊断（LiveContainer 等宿主环境）

启动器会在 `Documents/nclr-startup.log` 记录启动阶段、运行宿主与信号信息；引擎在 `Documents/engine.log` 记录逐行日志，崩溃报告位于 `Documents/crash-reports/`。这些文件可在「文件」App 中打开，用于反馈问题。

- `env:` 行记录实际运行的 bundle、主线程栈大小与设备内存。以 LiveContainer 等宿主启动时，宿主决定 Info.plist、主线程栈与内存额度，应用自身的 `-stack_size` 不生效。
- 信号处理运行在独立的信号栈上，并只使用 `open`/`write`，因此栈溢出或任意崩溃都会留下信号号、故障地址与 PC/LR，而不会静默退出。
- 引擎的每一行日志都会写入 `engine.log`（未缓冲），进程被系统终止时仍能看到最后一步。

## 安装

Ktan Launcher 发布的是**未签名**开发构建（`KtanLauncher-unsigned.ipa`），应用需要由使用者使用自己的 Apple 开发者证书或侧载工具重新签名。LiveContainer 等宿主需要未签名包，签名、设备授权和安装过程由使用者自行完成。

安装包只包含启动器代码，不包含 Minecraft 游戏文件。首次准备版本时，应用会从所选下载源获取所需文件。

如需直接安装到自己的设备，可在构建时签名：

```bash
CODESIGN_IDENTITY="Apple Distribution: Your Name (TEAMID)" \
PROVISIONING_PROFILE="/path/to/profile.mobileprovision" \
HORIZON_DIR="$PWD/.local/horizon" PROFILE=fast bash scripts/build-launcher.sh
```

CI 中也支持签名：在仓库 Secrets 中设置 `SIGNING_CERTIFICATE_P12`（base64）、`SIGNING_CERTIFICATE_PASSWORD` 与 `PROVISIONING_PROFILE_BASE64`，工作流会额外产出 `KtanLauncher-signed`。

## WASM 模组内存

Horizon 运行时为每个 wasm 依赖组分配一块共享线性内存。此前该内存类型不设上限（`maximum = None`），wasmtime 会按 wasm32 的整个 4 GiB 地址空间预留，在 iOS/LiveContainer 上挤占进程余量，导致加载任何 wasm 模组后闪退或卡死。

现在引擎把 `horizon-mods.txt` 中的 `wasm.memory_cap_mib` 作为该内存的硬上限：

- 默认 1024 MB。启动器「设置 → WASM 模组内存」可在 256–4096 MB 之间按 256 MB 调节，写入同一文件的 `wasm.memory_cap_mib` 行。
- 模组在 `horizon-mod.toml` 中声明的 `wasm_memory_mib` 超过上限时按上限加载，不再整组拒绝。
- 调低可缓解 iOS 内存压力；调高只放宽上限，不会预占内存。修改在下次启动游戏时生效。

## 从源码构建

构建环境需要 macOS、Xcode、Rust 1.100 工具链以及 iOS 编译目标。

```bash
rustup target add aarch64-apple-ios wasm32-unknown-unknown
HORIZON_DIR="$PWD/.local/horizon" bash scripts/prepare-horizon.sh
```

```bash
RESOURCE_DIR="" \
SHIP_BUNDLE="" \
bash ios/build.sh
```

发布前使用统一构建脚本。它会先检查新版入口的关键实现，再构建并验证 IPA 内的符号，最后写出带提交号、工作区改动和 SHA-256 的清单文件。

```bash
HORIZON_DIR="$PWD/.local/horizon" PROFILE=fast bash scripts/build-launcher.sh
```

产物位于 `dist/`，同时生成同名的 `.manifest.json`。源码检查可以单独运行 `bash scripts/check-launcher-source.sh`，已有 IPA 可以运行 `bash scripts/verify-launcher-ipa.sh dist/<文件名>.ipa` 复核。

默认构建参数：`APP_NAME=KtanLauncher`、`DISPLAY_NAME=Ktan Launcher`、
`BUNDLE_ID=dev.ktanlabs.ktanlauncher`、`IPA_NAME=KtanLauncher-unsigned.ipa`。
所有参数都可以用环境变量覆盖。

## 开发与贡献

提交代码前请确认改动只涉及项目源码、脚本、测试和文档。以下内容不接收。

- Minecraft 客户端或服务端 JAR
- 官方资源索引与 Objects
- 官方纹理、音效、音乐、语言文件和字体
- `ship.hzr3` 或其他由官方文件生成的数据束
- Mojang、Microsoft 或第三方账户令牌
- 用于绕过登录、所有权验证或付费流程的代码

涉及第三方模组、光影、资源包或库时，请同时遵守对应项目的许可证。

## 许可证

Ktan Launcher 使用 GNU Lesser General Public License v3.0。仓库中的第三方组件继续适用各自的许可证与版权声明。修改说明见 `NOTICE`。

Minecraft、Mojang 与 Xbox 是各自权利人的商标或注册商标。本项目不声称拥有这些名称、商标或游戏内容的任何权利。

## 致谢

- Horizon 项目及全体贡献者
- NCLR 项目作者 **ZRXMAXLNX** 与 **可心**
- winit 与 Rust 社区
- Ktan Labs

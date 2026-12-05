# TouchController for Ktan Launcher

[TouchController](https://github.com/TouchController/TouchController) 的触控系统移植成 Ktan Launcher 的 `.hmod`（LGPL-3.0-or-later，与上游一致）。

上游是 Java 版模组（Fabric/NeoForge/Forge，依赖 Combine 与 Jetpack Compose），Horizon 是 Rust 引擎，所以这里是**按功能重写**：控件、手势、图层、预设、贴图与游戏内设置界面都重做在模组 API 上。

## 功能

- **19 种控件**：摇杆、D-Pad、攻击、使用、跳跃、潜行、疾跑、背包、换手、菜单、聊天、上升、下降、左/右划船、隐藏 HUD、切换视角、前进、自定义按钮
- **属性**：位置、大小、独立不透明度、锁定、名称、文字与颜色、贴图类型（空/填充/精灵）、按下表现、动作、D-Pad 中心附加键、摇杆头大小与推到底疾跑、物品图标
- **手势**：按下持续、双击、四向滑动（含滑动锁定）、抓取、长按（时间/距离阈值）
- **图层**：按条件显示，可增删（准星对准方块/实体可用；玩家状态类条件受限，见下）
- **预设**：3 个内置 + 自定义，存成 JSON 可手改，可切换/另存/删除
- **游戏内界面**：General / Layout / Presets / Layers / About；Layout 页可拖动控件、改动作、锚点吸附、复制删除、输入文字与物品 id

不支持（受 API 与生态限制）：截图、全景截图、玩家列表按钮、JEI/REI/EMI 物品列表、读不到本地玩家状态的图层条件（恒 false）、任意第三方按键注入、上游的顶栏容器与 Compose 风格界面。详见仓库 `docs/touch-controller.md`。

## 构建

```sh
# 需要本仓库的 Horizon 检出（带 touch_input 钩子）与 .local/rustup 里的 1.99.1
HORIZON_DIR="$PWD/.local/horizon" bash scripts/prepare-horizon.sh
bash mods/touch-controller/build.sh     # → touch_controller.hmod
```

`Cargo.toml` 里的 `horizon-mod-api` 指向 `.horizon/sdk/api/crates/horizon-mod-api`：由 `cargo horizon-mod new` 拉取的 SDK，或（本仓库做法）指到本地检出——因为需要带 `touch_input` 的自定义 API。`build.sh` 会把它指到 `$HORIZON_DIR/crates/horizon-mod-api`。

## 数据

- 预设：`horizon-mod-data/touch_controller/presets/<name>.json`
- 当前预设：`horizon-mod-data/touch_controller/state.json`

预设格式见 `src/model.rs` 的 `Layout::to_text`，一个文件就是一份完整布局（选项 + 图层 + 控件）。

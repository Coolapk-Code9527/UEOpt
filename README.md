# UEOpt — UE / UE4SS FPS & Streaming Stutter Optimization Preset

A lightweight UE4SS Lua performance preset for Unreal Engine (UE4 / UE5) games. Keeping a clean, low-overhead structure, it automatically applies rendering and streaming optimization commands during level/cell loads to reduce GPU load and ease performance pressure and streaming stutters on lower- or mid-range hardware while preserving as much of the vanilla look as possible.

> Status: Nexus Mods currently hosts **v1.3**. This repository holds the current development version after v1.3 (further AI-assisted fixes and optimization, not yet released on Nexus). The default preset is `LEVEL = 3` (100 commands, 24 of them in follow-up passes).

## Highlights

- **Ready out of the box, clear comments**: parameters in `UEOpt/Scripts/main.lua` include bilingual (Chinese/English) notes, making it easy to comment/uncomment toggles or fine-tune individual CVar values.
- **Zero `.pak` conflicts**: pure UE4SS Lua script; it does not modify game archive files, staying compatible with character, cosmetic, and gameplay mods.
- **Anti-burst level streaming protection**: built-in debouncing and single-batch serial queueing reduce command congestion during rapid sub-level or open-world cell streaming.
- **Readback & drift watchdog**: after dispatch, CVar values are read back to count what actually applied; a watchdog replays only entries the game later overrides, and gives up on entries a game keeps hard-overriding instead of fighting it.
- **Three quality levels + feature removal switches**: `LEVEL` 1 (light) / 2 (balanced) / 3 (aggressive, default), plus `REMOVE.gi / atmosphere / distortion` to switch whole features off.

## Installation

1. Make sure [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) is properly installed and enabled for the game.
2. Copy the `UEOpt` folder from this repository into `...\Binaries\Win64\ue4ss\Mods\`, so you end up with `ue4ss\Mods\UEOpt\Scripts\main.lua` and `ue4ss\Mods\UEOpt\enabled.txt`.
3. To switch quality level, open `UEOpt/Scripts/main.lua`, set `LEVEL` in the top config section to `1`, `2`, or `3`, save, and restart the game.

## Configuration

All options live at the top of `UEOpt/Scripts/main.lua`, each with bilingual comments:

- `LEVEL` — quality level (default `3`).
- `REMOVE` — whole-feature removal switches (Lumen/RT GI, fog & volumetric clouds, distortion); all off by default.
- `READBACK` / `WATCHDOG` — readback verification and drift correction (on by default; the watchdog needs readback).
- `DEBUG_LOG` / `DRY_RUN` — verbose logging / preview the command list without dispatching.

## Notes

- UE4 / UE5 titles vary in CVar support and restrictions; a small number of commands may have no effect or be overridden by the game's own settings in certain games. Unsupported CVars are silently ignored.
- This is a general-purpose optimization preset for standard UE4 / UE5 games rather than a game-specific reverse-engineered patch. Some commercial releases lock CVars or override them via their own graphics systems, so some or all settings may not produce the expected changes in certain titles — always test against your specific game and hardware setup.
- View-distance and foliage-density reductions can affect fairness in multiplayer/PvP games; raise `LEVEL` down (or comment those entries out) if that matters to you.

## Development

- `dev/mock_harness.lua` — local mock UE4SS environment that loads `main.lua` on a virtual clock and asserts scheduling/readback/watchdog behavior: `lua dev/mock_harness.lua UEOpt/Scripts/main.lua readback` (or `plain`).
- `dev/level_audit.lua` — prints dispatch counts per `LEVEL` / `REMOVE` combination: `lua dev/level_audit.lua UEOpt/Scripts/main.lua`.
- `docs/handover.md` — design decisions, tested facts, and development history (Chinese).
- `docs/review-and-optimization.md` — external review and optimization analysis (Chinese).

## AI disclosure

This mod was developed with AI assistance (code and documentation), and is tested in real games by the author.

---

# UEOpt — UE / UE4SS 帧率优化与流送防卡顿性能预设补丁

面向虚幻引擎（UE4 / UE5）游戏的轻量级 UE4SS Lua 性能预设脚本。在保持结构简洁、零冗余的前提下，于切图加载时自动应用渲染与流送优化指令，尽量保住原版画质观感的同时压低显卡负载，缓解中低配设备的性能压力与流送卡顿。

> 状态：N 网（Nexus Mods）当前发布版为 **v1.3**；本仓库为 v1.3 之后经 AI 辅助调整修复优化的开发版，尚未在 N 网发布。默认 `LEVEL = 3`（下发 100 条，其中 24 条参与收尾补刷）。

## 脚本亮点

- **开箱即用、注释清晰**：`UEOpt/Scripts/main.lua` 内参数均附有中英文作用说明，方便按需注释开关或微调单条 CVar 数值。
- **零 `.pak` 冲突**：纯 UE4SS Lua 脚本，不修改游戏封包文件，兼容各类角色、外观及功能性 Mod。
- **防切图并发冲击**：内置防抖合并与单批次串行队列，降低开放世界多子关卡高频加载时的指令拥堵风险。
- **回读校验与漂移看门狗**：下发后回读 CVar 实际值统计生效数；游戏事后改写的条目只定向重放，被游戏硬覆盖的条目有限重试后单独放弃，不持续对抗。
- **三档画质 + 功能移除开关**：`LEVEL` 1 轻量 / 2 平衡 / 3 激进（默认），另有 `REMOVE.gi / atmosphere / distortion` 整类功能开关。

## 安装方法

1. 确保游戏已正确安装并启用 [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS)。
2. 将本仓库的 `UEOpt` 文件夹复制到 `...\Binaries\Win64\ue4ss\Mods\` 目录下，最终应为 `ue4ss\Mods\UEOpt\Scripts\main.lua` 与 `ue4ss\Mods\UEOpt\enabled.txt`。
3. 可根据自身配置调整档位：打开 `UEOpt/Scripts/main.lua`，修改顶部配置区的 `LEVEL` 为 `1`、`2` 或 `3`，保存后重启游戏生效。

## 配置说明

所有开关都在 `UEOpt/Scripts/main.lua` 顶部，均带中英双语注释：`LEVEL` 画质档位（默认 3）；`REMOVE` 整类功能移除（Lumen/光追 GI、雾与体积云、扭曲，默认全关）；`READBACK` / `WATCHDOG` 回读校验与漂移纠偏（默认开启，看门狗依赖回读）；`DEBUG_LOG` / `DRY_RUN` 调试日志 / 只预览不下发。

## 使用提示

- 不同 UE4 / UE5 游戏对控制台变量（CVar）的支持与锁定程度不同，少数参数在特定游戏中可能无效或被游戏自身设置接管；不支持的 CVar 命令会被静默忽略。
- 本脚本为面向常规 UE4 / UE5 游戏的通用优化预设，并非针对特定游戏的深度逆向补丁。部分商业发行版游戏会锁定控制台变量（CVar）、或由游戏自身画质系统接管设置，因此在个别游戏中部分或全部参数可能不会产生预期变化，实际效果仍需结合具体游戏与硬件环境测试验证。
- 视距、植被密度类削减在多人/PvP 游戏中可能影响公平性，介意时请调低档位或注释掉对应条目。

## 开发

- `dev/mock_harness.lua`：本地 mock 测试台，虚拟时钟驱动调度/回读/看门狗断言，`lua dev/mock_harness.lua UEOpt/Scripts/main.lua readback`（或 `plain`）。
- `dev/level_audit.lua`：实算各 `LEVEL` / `REMOVE` 组合的下发条数。
- `docs/handover.md`：设计决定、实测事实与开发进展记录。
- `docs/review-and-optimization.md`：外部审查与优化方案分析。

## AI 说明

本 Mod 由 AI 辅助开发（代码与文档），并经作者在真实游戏中实测。

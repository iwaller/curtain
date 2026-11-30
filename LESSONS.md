# 开发经验

## 2026-11-04：应用截图和桌面截图需分别验证

在 macOS 26.7.1、CUA App 1001641 下，普通 `.readOnly` 黑色覆盖窗口运行时，Computer Use 的 Safari 应用截图仍能看见页面并完成坐标点击；同一时段 `screencapture -x` 桌面截图近乎全黑。不能据此推断其他截图路径，也不能替代实体屏幕连续观察。复现步骤与证据见 [验证记录](docs/verification.md)。

## 2026-11-04：GUI 动作的即时状态可能早于页面加载

Safari 打开本地 HTML 的原生确认框后，Computer Use 点击“打开”即时返回起始页，随后重新 `get_app_state` 才读到测试页。导航后应重新核对目标页面再取坐标，不能将动作返回当作加载完成。

## 2026-11-04：采样黑帧不能否定远程观察到的露出

UU 远程复测中，普通和全屏采样桌面帧近乎全黑，但用户后半段报告自动恢复前已看见测试页。Timer 日志只能确认进程退出时刻，不能证明全程遮挡；远程观察也不能替代实体观察。该异常尚未定位，后续需拆开稳定态、进入全屏、退出全屏与超时退出分别观察。

## 2026-11-04：稳定态覆盖不能保证原生全屏过渡

120 秒分阶段复测中，每秒桌面采样捕获退出 Safari 原生全屏动画露出测试页，当时遮罩进程仍在运行，之后稳定态重新变黑。用户通过 UU 远程也观察到闪烁。当前窗口层级和 Space 属性组合不能保证动画覆盖；修复时需单独核验进入/退出动画，不能仅在切换完成后取状态。证据与时序见 [验证记录](docs/verification.md)。

## 2026-11-04：遮罩存活且 onscreen 仍可能随 Space 滑走

窗口轨迹显示进入全屏时遮罩仍是同一 window ID、alpha=1、layer=1000、onscreen=true，但 x 从 0 变成 -827，随后返回；桌面采样同步露出页面。不能以进程存活、静态 frame 或窗口层级证明过渡遮挡。跨应用角色/NSPanel/独立角色均未消除问题，CoreGraphics 显示器捕获也未通过本机实验，均已回退，详见 [验证记录](docs/verification.md)。

## 2026-11-05：agent 后台启动的进程可能随 shell 一起结束

Codex 用 `cmd &` 启动 gamma 进程后，启动命令返回，进程随即消失且没有任何退出日志；gamma 被系统恢复，用户看到“没有黑屏”，但 Codex 那一轮截图仍全部“可读”。截图可读不能证明遮罩在运行；每一步都要确认进程存活，并让启动方式独立于短命 shell（程序忽略 SIGHUP，使用 `scripts/start-detached.sh`）。详见 [验证记录](docs/verification.md)。

## 重启 Curtain 前先看状态

2026-11-05 为换新版本直接 `pkill -TERM Curtain`，当时用户刚拉上幕布，进程退出后显示自动恢复，用户以为幕布“自己消失”。重启前先看 `~/Library/Logs/Curtain/curtain.log` 最后一条 `state` 行：处于 closed/unlocking 时先告诉用户，等用户同意或拉开后再重启。

## 2026-11-25: A black gamma readback does not mean the panel is black

On macOS 26.7.1 a gamma write can return success and read back as zero while the built-in panel stays lit for seconds (26 s in one run); restoration can be late too. Frames were being submitted meanwhile, so a plausible "no new frame" explanation was wrong, and a fix built on it shipped to the user without effect. Measure the panel (power, camera or on-site observation) before choosing a mechanism. See [verification](docs/verification.md#2026-11-25-delayed-blackout-after-the-menu-action).

# Toasty — MacBook 电池保温（菜单栏 App）

冬天插电时让 CPU 低优先级地干点活，把电池温度维持在 21°C 左右（目标死区 20.5–21.5°C）。

## 用法

双击 `Toasty.app`（已安装到 `/Applications/Toasty.app`），菜单栏显示紧凑的单色温度计小图标 + 整数温度（如 `21°`，约 52pt 宽），没有 Dock 图标、不弹窗。

菜单内容：
- 电池温度 / 目标 / 状态 / CPU 占空比 / 供电状态（只读）
- **设定温度**：子菜单选 16–28°C（默认 21°C，选择会记住；±0.5°C 死区随目标移动）
- **电池供电时也加热**：默认关闭（拔掉电源立刻停火）
- **暂停加热**：手动停火
- **退出 Toasty**

## 行为

- 每 2 秒读一次供电和电池温度（SMC 键 TB0T，回退 TB2T / TB1T）。
- 默认仅 AC 供电时加热；电池供电时占空比直接归零。
- 温度闭环：低于目标 0.5°C 以上每 16 秒加 5%（起步 15%，上限 50%）；高于目标 0.5°C 以上减 5%，减到 0 就待机；目标 ±0.5°C 内保持。达到 32°C 立即停（高温保护）。
- 温度读不到时按保守 20% 跑，并在日志里每分钟记一次传感器失败。
- 加热线程用 utility QoS，每核按占空比跑 100ms 周期（干活 + 睡），共 `activeProcessorCount` 个线程。

## 日志

`~/Library/Logs/Toasty/toasty.log`（可用环境变量 `TOASTY_LOG=/path` 覆盖；启动时若超过 256KB 自动清零）。
只记状态变化（供电、占空比、控制决策、阻断、传感器错误、线程启停）+ 每 5 分钟一条心跳。

## 安装与开机启动

- `./build.sh` 只在工作区生成 `Toasty.app` 构建产物（源码目录不必保留它）。
- 安装：`ditto Toasty.app /Applications/Toasty.app`。
- 开机启动：`~/Library/LaunchAgents/com.zzzyy.toasty.plist`（LaunchAgent，`RunAtLoad`，登录后启动 `/Applications/Toasty.app/Contents/MacOS/Toasty`；`KeepAlive=false`，菜单「退出 Toasty」后本次登录内不会自动拉起）。
- 取消开机启动：`launchctl bootout gui/$(id -u)/com.zzzyy.toasty && rm ~/Library/LaunchAgents/com.zzzyy.toasty.plist`。

## 自检 / 调参

```bash
./build.sh                      # 重新编译 Toasty.app（swiftc 直编）
Toasty.app/Contents/MacOS/Toasty --once          # 看当前供电 + 电池温度
Toasty.app/Contents/MacOS/Toasty --selftest      # 控温逻辑 + 真实传感器自检
Toasty.app/Contents/MacOS/Toasty --bench 30 30   # 限时 30s × 每核 30% 压测，自动退出
```

可调常量都在 `main.swift` 顶部：`kDefaultTargetTemp`（默认目标温度，菜单可改 16–28°C 存在 UserDefaults 的 `targetTemp`）、`kMaxDuty`（占空比上限）、`kHighTempCutoff`、`kStepDuty` 等。
实测（M4 Air，10 线程，utility QoS）：每核 50% 占空比 ≈ 活动监视器 335%（3.35 核当量，整机 33.5%）。

# Shiori 0.3.0

## 简体中文

- 新增繁體中文和日本語。标题栏可在简体中文、繁體中文、日本語和 English 之间即时切换。全新安装默认英语，更新会保留原有语言。
- 改善 Wine Steam 游戏兼容性，提供 DXMT、DXVK 和 WineD3D 图形后端、按游戏设置、兼容设置回滚及诊断日志。内置 Wine 更新了 Media Foundation 视频输出，改善部分游戏播放片头或过场时的黑屏和绿屏。
- 减少 Steam 库后台扫描和进程探测开销。Shiori 为游戏启动的 Wine Steam 可在游戏退出后自动关闭，检测到云存档同步、下载、更新或验证时会延后退出。
- 新增只读资源占用测量工具。真实游戏中的耗电对比和自动退出流程仍待验证。

现有游戏配置、封面和存档继续保留。手动更新时退出 Shiori 后替换应用即可。

## English

- Added Traditional Chinese and Japanese. Switch instantly between Simplified Chinese, Traditional Chinese, Japanese, and English from the toolbar. Fresh installs default to English, and upgrades preserve the existing language.
- Improved Wine Steam compatibility with DXMT, DXVK, and WineD3D graphics backends, per-game settings, compatibility rollback, and diagnostic logs. The bundled Wine includes a Media Foundation video-output fix for black or green screens in some intro videos and cutscenes.
- Reduced background Steam library scanning and process-detection overhead. Shiori can close Wine Steam after a game exits if it started the client for that game. It waits when cloud saves are syncing or Steam is downloading, updating, or verifying files.
- Added a read-only resource monitoring tool. In-game power comparisons and the end-to-end automatic shutdown flow still need verification.

Existing game configurations, artwork, and saves are preserved. To update manually, quit Shiori and replace the app.

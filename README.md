<div align="center">
<img src="icon.png" alt="桌面壁纸助手" height="120" width="120">

<h1>桌面壁纸助手</h1>

  <p>🔗 我的其他工具：<a href="https://kele551-apps.pages.dev/">工具合集</a> · <a href="https://github.com/kele551">作者主页</a></p>

<a href="https://github.com/kele551/ms-wallpaper-assistant/releases" title="点击去下载（GitHub 发行版 · 实时）"><img alt="Downloads" src="https://img.shields.io/endpoint?url=https%3A%2F%2Fkele551-badge.kele551.workers.dev%2F%3Frepo%3Dms-wallpaper-assistant%26kind%3Ddownloads&style=flat-square" height="30"></a>
<a href="https://github.com/kele551/ms-wallpaper-assistant" title="浏览量 · GitHub 访问计数 · 实时"><img alt="浏览量" src="https://img.shields.io/endpoint?url=https%3A%2F%2Fkele551-badge.kele551.workers.dev%2F%3Frepo%3Dms-wallpaper-assistant%26kind%3Dviews&style=flat-square" height="30"></a>

<img alt="Platform" src="https://img.shields.io/badge/platform-Windows-blue?style=flat-square">
<a href="https://github.com/kele551/ms-wallpaper-assistant/releases"><img alt="Release" src="https://img.shields.io/github/v/release/kele551/ms-wallpaper-assistant?style=flat-square&label=release&color=blue"></a>
<img alt="Last Commit" src="https://img.shields.io/github/last-commit/kele551/ms-wallpaper-assistant?style=flat-square&label=last%20commit&color=blue">

海风（kele551）  https://github.com/kele551
</div>

一款自动更换 Windows 桌面壁纸的小工具：后台按节拍换图，托盘常驻，原生控制面板一点即开。

---

## 公告：仓库已清空，老版本停止更新

感谢大家一直以来的使用与支持。

因作者决定收回源码、保护原创设计与实现，本仓库已清空全部源码与历史内容，不再公开代码。

- 老版本（PowerShell / WebView 版，v2.5.x 及更早）**不再提供更新与升级支持**，自动检查更新已失效；已安装的老版本仍可在本机继续使用。
- **仓库地址保持不变**，后续版本仅通过本仓库的 Releases 发布。
- 未经作者许可，禁止搬运、复制、二次分发本项目程序与界面设计，禁止用于任何商业或衍生项目。

---

## 新版：用 Rust 全新开发，不是老版换壳

现在的「桌面壁纸助手」是作者用 **Rust 从零重写**的全新版本，不是把老版打包换个皮：

- **完全原生**：界面用原生控件方式直接绘制，程序是编译好的原生二进制；不启动浏览器内核、不加载任何网页、不依赖 PowerShell 或 WebView 运行时。
- **单文件免安装**：一个 exe 就包含全部功能，连字体和图标都内嵌在程序里；下载解压、双击即用，不往系统里装运行库。
- **体积小**：完整程序约 **14MB**（对比老版需要整套 PowerShell 7 + WebView2 运行环境）。
- **内存省**：常驻托盘内存约 **20–30MB**；换图解码时先把大图缩到界面所需尺寸再显示，4K 壁纸也不会吃内存。
- **启动快**：原生程序秒开，托盘常驻几乎无感。
- **界面重做**：透明玻璃质感，随壁纸明暗自动切换深浅文字，换成任何壁纸都看得清；分组卡片、下拉菜单、悬停光影整套统一。
- **细节打磨**：
  - 顶部导航与「换一张 / 收藏 / 打开图库」一行动手可达；底部信息区显示当前壁纸名、分辨率、来源与下次换图倒计时，另配累计 / 队列 / 图库三项统计；
  - 点「当前」会切回桌面正在用的壁纸，和「换一张」各司其职，不会误换；
  - 设置页可直接选图库位置，换目录时把已有图片一起搬过去；
  - 托盘图标、任务管理器小图标按系统实际尺寸取帧，清晰不发糊；
  - 托盘右键菜单可一键换一张、打开数据目录、切换开机自启，并带作者与项目地址。
- **功能完整**：多图源（必应 / 聚焦 / 精选壁纸 / 万象 / 随拍）、自动补货、换图间隔、填充方式（填充 / 适应 / 拉伸 / 居中 / 平铺 / 跨区 / 智能 / 跟随系统）、出图模式、收藏、打开图库、全屏程序时暂停、电池供电时暂停、系统启动后自动换、开机自启、立即补货、在线升级与错误上报一键关闭。

---

## 界面截图

当前壁纸：

![当前壁纸](screenshots/main.jpg)

设置页：

![设置页](screenshots/settings.jpg)

---

## 下载与使用

- 前往本仓库 **Releases** 下载最新版本压缩包，解压后运行 `桌面壁纸.exe` 即可，无需安装。
- 首次运行会在系统托盘常驻，左键托盘唤出面板、右键弹出菜单。
- 数据（配置、状态、日志、图库）保存在 `%LOCALAPPDATA%\壁纸助手`，图库目录可在设置页更改。
- 自动升级只从本仓库 Releases 拉取；离线或不需要时可直接关闭。

---

<a id="sponsor"></a>

## 支持项目

如果 **桌面壁纸助手** 帮到了你，**给仓库点个 Star ⭐** 就是最好的支持 —— 它能让更多人看到这个项目。

如果想再进一步，也可以请作者喝杯咖啡（**完全自愿，不影响任何功能**）：

<p align="center">
  <img src="docs/qr-sponsor.png" alt="海风的微信赞赏码" width="260">
  <br>
  <sub>微信扫一扫 · 金额随缘</sub>
</p>

> 本程序免费使用，**没有付费版、也没有付费功能**；捐赠纯属自愿，
> 与功能开放、版本更新、问题响应**没有任何关系**。

---

## 版权声明

Copyright (c) 2026 海风（kele551）. All rights reserved.

未经作者许可，禁止搬运、复制、二次分发本项目程序、截图与界面设计，禁止用于任何商业或衍生项目。

—— 海风（kele551）

LiveBatch — 免费把视频批量存成相册 LIVE（不花一分钱）
====================================================

原理（零费用）：
  1) 我写好的 iPhone App（开源，装你自己手机）
  2) GitHub Actions 免费云 Mac 帮你编译出 IPA（不用买 Mac）
  3) Windows 免费软件 Sideloadly + 你的免费 Apple ID 装到手机
  4) 免费账号签名大约每 7 天要在电脑上点一次「重新安装」续期
     （苹果免费政策如此；要一年不用续才需要付费开发者账号——你说不花钱，就走 7 天续一次）

电脑侧继续用现有「Live 图转换」扫码下 MOV；手机用 LiveBatch 一键进相册。


你要做的（一次性）
----------------
A. 有 GitHub 账号（免费注册 github.com）
B. 把本仓库推到 GitHub（或只推 tools/ios_live_importer）
C. 打开 Actions，等打出 LiveBatch.ipa，下载到电脑
D. 安装 Sideloadly（免费）：https://sideloadly.io/
E. 数据线连 iPhone，Sideloadly 里：
   - IPA = 下好的 LiveBatch.ipa
   - Apple 账号 = 你登录 App Store 的那个（英国区也行）
   - Start → 手机上信任开发者：设置 → 通用 → VPN与设备管理
F. 打开 LiveBatch → 允许访问照片 → 选下好的 MOV → 批量保存


日常使用
--------
1. 电脑批量转 Live，开扫码
2. 手机下 MOV
3. LiveBatch 导入 → 相册出现 LIVE

7 天后续期：再用 Sideloadly 装同一 IPA 点一下即可（免费）。

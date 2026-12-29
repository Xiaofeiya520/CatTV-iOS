# CatTV iOS 版

独立实现的 SwiftUI iOS 播放器（iPhone / iPad，iOS 15+），不内置任何片源。

## 功能
- 自定义添加苹果CMS JSON API 源：分类、列表、搜索、详情、选集播放
- 自定义添加 M3U 直播源：分组频道列表、搜索、播放
- AVPlayer 播放 HLS / m3u8
- 源的增删与本地持久化
- TVBox/FongMi JSON 配置订阅：命名分组、批量链接导入、自动更新、失效标记
- 当前源持久化与锁定，回前台自动重试
- 聚合搜索、收藏、继续观看、弹幕、画中画、分辨率探测
- 外观：主题色、深浅模式、海报圆角与大小、奶牛图标/备用图标、开机画面自定义
- v1.5：修复分享页线路导致加载不出来（直链优先、失败自动换线路、错误提示）、源测速、截图/GIF、台词搜索、语音搜索、Siri 继续看、网盘源（设置单独分类：WebDAV/Alist 浏览播放，阿里/夸克分享链接限制提示）、本地导入、下载缓存、字幕、儿童/青少年模式、搜索热词历史、AirPlay/后台播放锁屏控制、豆瓣榜单

## 构建
需要 macOS + Xcode + XcodeGen：

```bash
brew install xcodegen
xcodegen generate --spec project.yml
open CatTV.xcodeproj
```

云端打包见 `.github/workflows/build-ipa.yml`，产出未签名 IPA，需用 AltStore / SideStore 自签安装。

<!-- v1.2 build retry -->
<!-- retry 2 -->
<!-- retry 3 -->

<!-- v1.4 build retry -->

<!-- v1.5 build retry -->

<!-- v1.5 retry 2 -->

<!-- v1.5 retry 3 -->

<!-- build retry v1.5 -->
<!-- retry2 -->


<!-- v1.6 retry -->
<!-- v1.6 retry 2 -->

<!-- v1.7 retry -->
<!-- v1.7 retry 2 -->

<!-- v1.8 build retry -->
<!-- v1.8 build retry 2 -->
<!-- v1.8 build retry 3 -->

<!-- v1.8.1 rebuild -->
<!-- retry2 -->
<!-- retry3 -->
<!-- retry4 -->

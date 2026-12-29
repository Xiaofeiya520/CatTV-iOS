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
- 外观：主题色、深浅模式、海报圆角与大小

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

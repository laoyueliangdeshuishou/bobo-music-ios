# bobo-music-ios
BOBO MUSIC – 3D album carousel player powered by NetEase Cloud Music

## 结构
- `project.yml` – XcodeGen 工程描述
- `Sources/` – Swift 源码（3D 轮播、网易云登录、播放）
- `Assets.xcassets/` – 资源目录（AppIcon 清单已入仓，CI 只拷入已确认的 bobo_icon_gray8.png 并校验 1024）
- `.github/workflows/build-ipa.yml` – 自动打包 IPA 并发布 Release

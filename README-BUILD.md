# AirPlayRemote — GitHub Actions 构建

设备是 A14（arm64e），SpringBoard 是 arm64e 进程，注入器只认 arm64e slice。
**必须用 macOS（Xcode 工具链）编译**——Linux 交叉工具链编出的 arm64e
PAC ABI 不兼容（ld 会直接警告 "incompatible arm64e ABI compiler"），
装到设备上一调 objc_msgSend 就崩进安全模式。

## 使用方法

1. 在 GitHub 新建一个仓库（Public 即可）
2. 把本目录的**全部内容**上传（保持目录结构，包括 `.github/` 隐藏目录）
   - 网页端：仓库页 → "uploading an existing file" → 把解压后的所有文件拖进去
   - 命令行：
     ```
     unzip AirPlayRemote-source-1.2.5.zip -d AirPlayRemote
     cd AirPlayRemote
     git init && git add -A && git commit -m "1.2.5"
     git remote add origin https://github.com/<你的用户名>/<仓库名>.git
     git push -u origin main
     ```
3. 推送后 Actions 自动开始构建（Build AirPlayRemote workflow）
4. 构建完成后：Actions → 对应运行 → Artifacts → 下载 `AirPlayRemote-deb`
5. 里面有 `AirPlayRemote_1.2.5_iphoneos-arm64e.deb`

构建带自检：workflow 里会断言 dylib 是 thin arm64e、plist 是二进制，
不对会直接红叉，不会产出坏包。

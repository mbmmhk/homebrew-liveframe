# LiveFrame

LiveFrame 使用 Mac 的 VideoToolbox 在本机给视频超分、补帧。输入一个 MP4，可以得到宽高各增至 2 倍、60 fps 的 HEVC MP4，并保留第一条原声音轨。

## 安装

需要 Apple Silicon Mac、macOS 26 或更新版本，以及含 macOS 26 或更新 SDK 的 Xcode 命令行工具。已安装 Homebrew 后，在终端运行以下命令。

```sh
brew install mbmmhk/liveframe/liveframe
```

首次处理视频时，LiveFrame 会自动编译并缓存原生引擎。系统首次使用超分模型时可能需要联网下载。

## 使用

```sh
liveframe "旅行.mp4"
```

默认在原片旁生成 `旅行_增强.mp4`。同名文件已经存在时会自动追加编号。终端会显示处理进度，完成后打印成片路径。

加上 `--iphone-look` 可启用略暖的色调、轻微锐化和细颗粒。用 `-o` 可以指定输出位置。

```sh
liveframe "旅行.mp4" --iphone-look -o "成片/旅行 60fps.mp4"
```

超分输入上限为横屏 1920×1080、竖屏 1080×1920。1080p 横屏素材可输出 3840×2160。也可以直接在源码目录运行 `python3 liveframe.py "旅行.mp4"`。

## 发布新版本

将下列命令中的版本号替换为新版本，生成安装包和含 SHA-256 校验值的 Homebrew Cask。

```sh
version=0.1.0
python3 CLI/package_homebrew.py "$version" --repository mbmmhk/homebrew-liveframe
mkdir -p Casks dist
cp "build/homebrew/$version/Casks/liveframe.rb" Casks/liveframe.rb
```

将 Cask、安装包和对应源码提交到 `main`，创建带发行说明的注释标签（例如 `v0.1.0`），然后推送分支和标签。GitHub Actions 会核对 Cask 中的校验值，并把同一份安装包发布为该版本的 Release 附件。

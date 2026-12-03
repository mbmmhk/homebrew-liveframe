cask "liveframe" do
  version "0.1.0"
  sha256 "73f4b9140d4909b837bf0b2b4a86cd45659b491e7bd42ed5e3a9d8e77b4a5d57"

  url "https://github.com/mbmmhk/homebrew-liveframe/releases/download/v0.1.0/liveframe-0.1.0-macos-arm64.tar.gz"
  name "LiveFrame"
  desc "Upscale video and interpolate to 60 fps with Apple VideoToolbox"
  homepage "https://github.com/mbmmhk/homebrew-liveframe"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  binary "liveframe.py", target: "liveframe"
end

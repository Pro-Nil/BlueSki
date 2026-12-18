cask "blueski" do
  version "1.0.0"
  sha256 "212b5b06f66a654947f74f55d48059b4489a4fd1d75a18155e58fc1b5041064c"

  url "https://github.com/gvbytes/BlueSki/releases/download/V#{version}/Blueski-#{version}-Mac.dmg"
  name "Blueski"
  desc "Native macOS voice and screen assistant in Swift and Rust"
  homepage "https://blueski.gvbytes.com/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sonoma
  depends_on arch: :arm64

  app "Blueski.app"

  postflight_steps do
    run "/usr/bin/xattr",
        args:         ["-dr", "com.apple.quarantine", "{{appdir}}/Blueski.app"],
        must_succeed: false
  end

  caveats <<~EOS
    First launch: grant Accessibility, Screen Recording, Microphone, and Speech
    Recognition permissions to Blueski.app in System Settings -> Privacy & Security.
    Verify anytime with:
      #{appdir}/Blueski.app/Contents/MacOS/Blueski --doctor
  EOS

  zap trash: [
    "~/Library/Application Support/Blueski",
    "~/Library/Caches/local.blueski.desktop",
    "~/Library/Logs/Blueski",
    "~/Library/Preferences/local.blueski.desktop.plist",
  ]
end

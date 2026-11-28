# 只编 arm64，不编 arm64e，更不编 fat。
#
# ── 为什么编 arm64e、为什么必须在 macOS 上编 ──────────────────────────
#
# 设备是 A14（arm64e），SpringBoard 是 arm64e 进程，注入器只认 arm64e slice：
#   thin arm64  → 注入器直接跳过，不加载也不报错（1.2.4 的诊断证实：
#                 加载标记永远不出现，SpringBoard 从没碰过这个 dylib）
#   Linux 工具链编的 arm64e → 能被加载，但 ptrauth 的 key/discriminator
#                 和 iOS 运行时 ABI 对不上，一调 objc_msgSend 就 PAC 失败，
#                 SpringBoard 连崩进安全模式（1.2.2 / 1.2.3 的死法）
#
# 唯一可行的组合：macOS/Xcode 工具链编的 arm64e thin。
# 能在这台设备上正常工作的 ZXTouch（epic0001/zxtouchrootless）
# 用的正是这条编译路径。
#
# 本地 Linux 环境编不了，必须走 GitHub Actions 的 macos runner。
export ARCHS = arm64e
export TARGET = iphone:clang:latest:15.0
export THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

# ── 注入 SpringBoard 的部分：触摸注入 + 亮屏/常亮 + TCP 服务 ────────────────
TWEAK_NAME = AirPlayRemote

AirPlayRemote_FILES = src/ARMain.m \
                      src/ARHID.m \
                      src/ARPower.m \
                      src/ARServer.m \
                      src/ARPrefs.m \
                      src/ARLog.m

AirPlayRemote_CFLAGS = -fobjc-arc \
                       -Wno-deprecated-declarations \
                       -Wno-unused-function \
                       -Wno-nullability-completeness \
                       -Wno-objc-multiple-method-names

AirPlayRemote_FRAMEWORKS = Foundation UIKit
AirPlayRemote_LDFLAGS = -undefined dynamic_lookup

# 必须显式签名。
# 不签名的 dylib 在有些注入器里会被直接跳过；带 platform-application
# 这组 entitlements 签名则和 ZXTouch 的 pccontrol 完全一致。
AirPlayRemote_CODESIGN_FLAGS = -Sentitlements-tweak.plist

include $(THEOS_MAKE_PATH)/tweak.mk

# ── 手机上的控制界面：开关 / 设置 / 实时日志 ───────────────────────────────
APPLICATION_NAME = AirPlayRemoteUI

AirPlayRemoteUI_FILES = AirPlayRemoteUI/main.m \
                        AirPlayRemoteUI/ARLink.m \
                        AirPlayRemoteUI/ARBuiltin.m \
                        AirPlayRemoteUI/ARKeepAlive.m \
                        AirPlayRemoteUI/ARDiag.m \
                        AirPlayRemoteUI/ARDiagController.m \
                        AirPlayRemoteUI/ARControlController.m \
                        AirPlayRemoteUI/ARLogController.m \
                        src/ARServer.m \
                        src/ARHID.m \
                        src/ARPower.m \
                        src/ARPrefs.m \
                        src/ARLog.m

AirPlayRemoteUI_FRAMEWORKS = UIKit Foundation AVFoundation AudioToolbox
AirPlayRemoteUI_CFLAGS = -fobjc-arc \
                         -Wno-deprecated-declarations \
                         -Wno-nullability-completeness \
                         -I$(THEOS_PROJECT_DIR)/src

# Info.plist 与图标都放 Resources，会原样拷进 .app 根目录
AirPlayRemoteUI_RESOURCE_DIRS = AirPlayRemoteUI/Resources
# no-container：和 SpringBoard 读写同一份 preferences
AirPlayRemoteUI_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/application.mk

# ── 独立 daemon：降级方案，不依赖 SpringBoard 注入 ────────────────────────
#
# 架构更正（对着 ZXTouch 源码确认过）：
#   ZXTouch 的触摸注入引擎是 pccontrol.dylib —— 注入 SpringBoard 的 tweak，
#   socket 服务和 HID 注入都在 SpringBoard 进程里，靠继承 SpringBoard 的
#   权限工作；zxtouchd 那个 daemon 只是跑 Python 脚本的，跟触摸无关。
#
#   所以主路是插件（AirPlayRemote.dylib），daemon 只是备胎：
#   插件没加载时 daemon 顶上，至少端口能应答、状态能查。
#   但 daemon 自己发不出 HID 事件（没有 platform 签名，
#   com.apple.private.hid.client.event-dispatch 不生效），
#   触摸必须靠插件。
#
TOOL_NAME = airplayremoted

airplayremoted_FILES = daemon/main.m \
                       src/ARServer.m \
                       src/ARHID.m \
                       src/ARPower.m \
                       src/ARPrefs.m \
                       src/ARLog.m

airplayremoted_CFLAGS = -fobjc-arc \
                        -DAR_DAEMON=1 \
                        -Wno-deprecated-declarations \
                        -Wno-unused-function \
                        -Wno-nullability-completeness \
                        -Wno-objc-multiple-method-names \
                        -I$(THEOS_PROJECT_DIR)/src

airplayremoted_FRAMEWORKS = Foundation UIKit CoreGraphics
airplayremoted_INSTALL_PATH = /usr/bin
airplayremoted_CODESIGN_FLAGS = -Sentitlements-daemon.plist

include $(THEOS_MAKE_PATH)/tool.mk

after-install::
	install.exec "killall -9 SpringBoard"

TARGET := iphone:clang:latest:14.0
ARCHS = arm64

THEOS_PACKAGE_NAME = com.starthex.yixinqrhook
THEOS_PACKAGE_AUTHOR = StartHex

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YiXinQRHook
YiXinQRHook_FILES = Tweak.x
YiXinQRHook_CFLAGS = -fobjc-arc
YiXinQRHook_FRAMEWORKS = UIKit Foundation

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 OnconNBC 2>/dev/null || true"

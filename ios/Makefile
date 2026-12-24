TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = FreeFire

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Phantom
Phantom_FILES = entry.mm license.mm netgate.mm clock.mm il2cpp.mm esp.mm aim.mm menu.mm
Phantom_CFLAGS = -fobjc-arc -I. -DPHANTOM_PANEL_URL=@"http://127.0.0.1:8080" -DNDEBUG
Phantom_FRAMEWORKS = UIKit Foundation Security
Phantom_LDFLAGS = -Lvendor/dobby/lib -ldobby
Phantom_INSTALL_PATH = /Library/TweakInject

include $(THEOS_MAKE_PATH)/tweak.mk


export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

INSTALL_TARGET_PROCESSES = TIDAL

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YouLyPlusTidal

# Mixed Logos + ObjC + Swift.
# YLPSubtitleBridge.swift materializes the native [LyricsSubtitle] value type;
# YLPSyllableRenderer drives word-by-word sync on the native cells.
YouLyPlusTidal_FILES = Tweak.xm \
                       YLPModel.m \
                       YLPFetcher.m \
                       YLPController.m \
                       YLPSyllableRenderer.m \
                       YLPSubtitleBridge.swift

YouLyPlusTidal_CFLAGS  = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
YouLyPlusTidal_SWIFTFLAGS = -swift-version 5
YouLyPlusTidal_FRAMEWORKS = UIKit Foundation CoreFoundation MediaPlayer QuartzCore
YouLyPlusTidal_LIBRARIES  = objc

include $(THEOS_MAKE_PATH)/tweak.mk
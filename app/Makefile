# StoneVPNManager — Xcode-проєкт у StoneVPNManager/, ядро — локальний пакет Packages/StoneVPNKit.
#   make build     Release-збірка → build/DerivedData/Build/Products/Release/StoneVPNManager.app
#   make install   скопіювати в /Applications (потрібно для helper-демона) і запустити
#   make test      unit-тести ядра (swift test у Packages/StoneVPNKit)
#   make status    діагностика без UI: --dump-status (порівнювати з ../main-vpn-manager.sh status)
#   make test-ui   самоперевірка застосунку у фоні: вікна під усіма іншими, без фокуса, без змін у мережі;
#                  PNG вікон (інкогніто) → build/selftest/. TestMode.swift
#
# Фонові цілі — з низьким пріоритетом, щоб не заважати роботі за цим Mac.

PROJECT := StoneVPNManager/StoneVPNManager.xcodeproj
DERIVED := build/DerivedData
APP     := $(DERIVED)/Build/Products/Release/StoneVPNManager.app

BG      := nice -n 15 taskpolicy -c utility
DEBUGAPP := $(DERIVED)/Build/Products/Debug/StoneVPNManager.app

.PHONY: build install test test-ui status clean

build:
	xcodebuild -project $(PROJECT) -scheme StoneVPNManager -configuration Release \
		-destination 'platform=macOS,arch=arm64' -derivedDataPath $(DERIVED) build -quiet

install: build
	-pkill -x StoneVPNManager
	rm -rf /Applications/StoneVPNManager.app
	ditto $(APP) /Applications/StoneVPNManager.app
	open /Applications/StoneVPNManager.app

test:
	cd Packages/StoneVPNKit && swift test

test-ui:
	$(BG) xcodebuild -project $(PROJECT) -scheme StoneVPNManager -configuration Debug ONLY_ACTIVE_ARCH=YES \
		-destination 'platform=macOS,arch=arm64' -derivedDataPath $(DERIVED) build -quiet
	$(DEBUGAPP)/Contents/MacOS/StoneVPNManager --test-mode --self-test build/selftest

status: build
	$(APP)/Contents/MacOS/StoneVPNManager --dump-status

clean:
	rm -rf build Packages/StoneVPNKit/.build

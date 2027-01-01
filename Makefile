# Run from the repository root. The default target only lists commands.
SHELL := /bin/bash
.DEFAULT_GOAL := help
.PHONY: help setup generate check project-check build test install firmware-test firmware clean
export PYTHONDONTWRITEBYTECODE := 1
export SIMULATOR_UDID XCODE_DEVICE_ID CORE_DEVICE_ID
APP := xcodebuild -project CatRobot.xcodeproj -scheme CatRobot -configuration Debug
SIM := $(APP) -derivedDataPath .build/carot/simulator -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES

help:
	@printf '%s\n' 'make setup           音声資産の準備と検証' \
	  'make generate        アプリと顔調整ツールのプロジェクト再生成' \
	  'make check           文書リンクと開発スクリプトの試験' \
	  'make project-check   Xcodeプロジェクトの再生成と差分チェック' \
	  'make build / test    iOSシミュレータでビルド / 全体試験' \
	  'make install         指定したiPhoneに通常版を入れて起動（XCODE_DEVICE_ID が必要）' \
	  'make firmware-test   ESP32のホスト試験' \
	  'make firmware        XIAO ESP32C3用ビルド（書き込みなし）' \
	  'make clean           このMakefile用のiOSビルド出力を削除'

setup:
	python3 scripts/setup_assets.py

generate:
	ruby scripts/generate_project.rb
	ruby scripts/generate_face_size_tuner_project.rb

check:
	python3 scripts/check_docs.py
	python3 -m unittest discover -s scripts -p 'test_*.py'

project-check:
	bash scripts/check_projects.sh

build test:
	@id="$${SIMULATOR_UDID:-}"; \
	if [[ -z "$$id" ]]; then id="$$(python3 scripts/select_simulator.py)" || exit 1; fi; \
	$(SIM) -destination "platform=iOS Simulator,id=$$id" $@

install:
	@test -n "$$XCODE_DEVICE_ID" || { echo 'XCODE_DEVICE_ID を指定してください。docs/guides/device-testing.md を参照' >&2; exit 2; }
	$(APP) -destination "platform=iOS,id=$$XCODE_DEVICE_ID" -derivedDataPath .build/carot/device -allowProvisioningUpdates -allowProvisioningDeviceRegistration clean build
	xcrun devicectl device install app --device "$${CORE_DEVICE_ID:-$$XCODE_DEVICE_ID}" .build/carot/device/Build/Products/Debug-iphoneos/CatRobot.app
	xcrun devicectl device process launch --device "$${CORE_DEVICE_ID:-$$XCODE_DEVICE_ID}" com.kamby.CatRobot

firmware-test:
	uv run --no-project --with pyserial==3.5 --with bleak==3.0.2 python -m unittest discover -s firmware/tools -p 'test_*.py'
	python3 firmware/tools/test_servo_driver.py
	cd firmware && pio test -e native

firmware:
	cd firmware && pio run -e xiao

clean:
	@test ! -L .build && test ! -L .build/carot
	rm -rf -- .build/carot/simulator .build/carot/device

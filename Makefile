SCHEMAS := $(wildcard protocol/schema/*.json)
BUNDLE := dist/EgoliteCast.app

.PHONY: doctor check protocol capture capture-list relay app viewer bundle run install

relay:
	@cd relay && go build -o egolite-relay .

capture:
	@cd capture && swift build -c release

capture-list: capture
	@capture/.build/release/egolite-capture --list

app:
	@cd app && swift build -c release

# 观众端：Vite + Vue 3。有 node_modules 且 lock 没变时直接 build，否则先装（CI 用 npm ci）。
viewer:
	@cd viewer && if [ ! -d node_modules ] || [ package-lock.json -nt node_modules/.package-lock.json ]; then npm ci; fi
	@cd viewer && npm run build

# 组装可双击的 .app：菜单栏程序 + relay + viewer，ad-hoc 签名。
bundle: relay capture app viewer
	@rm -rf $(BUNDLE)
	@mkdir -p $(BUNDLE)/Contents/MacOS $(BUNDLE)/Contents/Resources
	@cp app/.build/release/EgoliteCast $(BUNDLE)/Contents/MacOS/EgoliteCast
	@cp relay/egolite-relay $(BUNDLE)/Contents/Resources/egolite-relay
	@cp -R viewer/dist $(BUNDLE)/Contents/Resources/viewer
	@cp app/Info.plist $(BUNDLE)/Contents/Info.plist
	@cp app/AppIcon.icns $(BUNDLE)/Contents/Resources/AppIcon.icns
	@codesign --force --deep --sign "EgoliteCast Dev" $(BUNDLE) 2>/dev/null \
		|| codesign --force --deep --sign - $(BUNDLE)
	@echo "打包完成: $(BUNDLE)"

run: bundle
	@open $(BUNDLE)

# 装到 ~/Applications 并挂 LaunchAgent（登录自启）。
install: bundle
	@mkdir -p "$$HOME/Applications"
	@rm -rf "$$HOME/Applications/EgoliteCast.app"
	@cp -R $(BUNDLE) "$$HOME/Applications/EgoliteCast.app"
	@mkdir -p "$$HOME/Library/LaunchAgents"
	@sed "s|__HOME__|$$HOME|g" packaging/com.egolitecast.host.plist > "$$HOME/Library/LaunchAgents/com.egolitecast.host.plist"
	@launchctl unload "$$HOME/Library/LaunchAgents/com.egolitecast.host.plist" 2>/dev/null || true
	@launchctl load "$$HOME/Library/LaunchAgents/com.egolitecast.host.plist"
	@echo "已安装到 ~/Applications/EgoliteCast.app 并加载 LaunchAgent"


doctor:
	@zsh scripts/doctor.sh

check:
	@for f in $(SCHEMAS); do \
		python3 -I -c "import json,sys; json.load(open(sys.argv[1]))" "$$f" || exit 1; \
		echo "  ok  $$f"; \
	done

protocol:
	@echo "TODO: 从 protocol/schema 生成各端类型"
	@exit 1

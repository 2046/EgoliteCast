SCHEMAS := $(wildcard protocol/schema/*.json)

.PHONY: doctor check protocol capture capture-list relay

relay:
	@cd relay && go build -o appcast-relay .

capture:
	@cd capture && swift build -c release

capture-list: capture
	@capture/.build/release/appcast-capture --list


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

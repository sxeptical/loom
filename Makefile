NVIM ?= nvim
FILES ?=

.PHONY: test helptags

test:
	$(NVIM) --headless -u NONE -l tests/run.lua $(FILES)

helptags:
	$(NVIM) --headless -u NONE -i NONE -c "if isdirectory('doc') | helptags doc | endif" -c "qa"

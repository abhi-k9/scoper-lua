NVIM      ?= nvim
LUACHECK  ?= luacheck
STYLUA    ?= stylua
LUA_DIRS  := lua/ plugin/ cli/ tests/ validation/

.PHONY: test lint format fmt-check check all clean

all: lint test

test:
	$(NVIM) --headless --noplugin -u NONE -l tests/run.lua

lint:
	$(LUACHECK) $(LUA_DIRS)

format:
	$(STYLUA) $(LUA_DIRS)

fmt-check:
	$(STYLUA) --check $(LUA_DIRS)

check: lint fmt-check

# --clean: no user config or plugins (they could install things, or print
# messages). The path never leaves nvim, so output can't corrupt it.
clean:
	$(NVIM) --clean --headless \
		-c "lua vim.fn.delete(vim.fn.stdpath('cache') .. '/config-tests/cache/nvim/test-deps', 'rf')" -c qa

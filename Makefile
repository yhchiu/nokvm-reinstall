.PHONY: check test lint
check: lint test
lint:
	@find . -type f -name '*.sh' -not -path './.git/*' -print0 | xargs -0 -n1 bash -n
	@if command -v shellcheck >/dev/null 2>&1; then find . -type f -name '*.sh' -not -path './.git/*' -print0 | xargs -0 shellcheck -S warning; else echo 'shellcheck not installed; skipped'; fi
test:
	python3 -m unittest discover -s tests -p 'test_*.py' -v

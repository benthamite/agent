EMACS ?= emacs
# Dependencies are loaded from an Elpaca builds directory.  Set ELPACA to
# yours (for example ELPACA=~/.emacs.d/elpaca); by default it is the
# running Emacs's profile when that Emacs names one, else ~/.emacs.d/elpaca.
PROFILE ?= $(shell emacsclient -e 'init-current-profile' 2>/dev/null | tr -d '"')
ifneq ($(PROFILE),)
ELPACA ?= $(HOME)/.config/emacs-profiles/$(PROFILE)/elpaca
else
ELPACA ?= $(HOME)/.emacs.d/elpaca
endif
LOAD_PATH := --eval '(setq load-prefer-newer t)' --eval '(dolist (dir (file-expand-wildcards "$(ELPACA)/builds/*/")) (add-to-list (quote load-path) dir))' --eval '(push default-directory load-path)'
SRC := agent-util.el agent.el agent-decision.el agent-account.el agent-usage.el agent-doom-modeline.el agent-capture.el agent-slack.el agent-snippet.el agent-forge.el agent-todo.el agent-claude-cli.el agent-claude.el agent-codex.el agent-project.el agent-mu4e.el agent-telega.el agent-org-linear.el agent-auto.el agent-remote.el agent-dashboard.el agent-report.el agent-setup.el
TEST_FILES := test/agent-util-test.el test/agent-decision-test.el test/agent-directory-test.el test/agent-test.el test/agent-new-session-test.el test/agent-account-test.el test/agent-usage-test.el test/agent-doom-modeline-test.el test/agent-capture-test.el test/agent-slack-test.el test/agent-snippet-test.el test/agent-forge-test.el test/agent-todo-test.el test/agent-claude-cli-test.el test/agent-claude-test.el test/agent-codex-test.el test/agent-project-test.el test/agent-mu4e-test.el test/agent-telega-test.el test/agent-org-linear-test.el test/agent-auto-test.el test/agent-remote-test.el test/agent-mobile-task-test.el test/agent-dashboard-test.el test/agent-report-test.el test/agent-setup-test.el test/agent-reload-test.el

.PHONY: compile test test-python clean

compile:
	$(EMACS) --batch $(LOAD_PATH) -f batch-byte-compile $(SRC)
	rm -f *.elc

test:
	$(EMACS) --batch $(LOAD_PATH) --eval '(require (quote ert))' $(foreach f,$(TEST_FILES),-l $(f)) -f ert-run-tests-batch-and-exit

test-python:
	python3 -m unittest discover -s test/python -p 'test_*.py'

clean:
	rm -f *.elc test/*.elc

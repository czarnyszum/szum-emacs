# szum-emacs

EMACS ?= emacs
LISP_FILES := $(wildcard lisp/*.el)
CATALOG ?= $(or $(SZUM_CATALOG),../szum-dsh/resources/kz-pure-models.json)

.PHONY: all test compile catalog smoke clean

all: compile test

## Byte-compile every package.
compile:
	$(EMACS) -Q --batch -L lisp -f batch-byte-compile $(LISP_FILES)

## Run the ERT suite.  No network access is needed.
test:
	$(EMACS) -Q --batch -L lisp -l test/run-tests.el

## Regenerate lisp/szum-llm-catalog.el from the shared szum-dsh catalog.
catalog:
	SZUM_CATALOG=$(CATALOG) $(EMACS) -Q --batch -l scripts/generate-catalog.el

## Make one real request to confirm answers arrive complete.  This is not part
## of `make test' and never runs in CI; it skips cleanly without a credential.
smoke:
	$(EMACS) -Q --batch -L lisp -l scripts/smoke-test.el

clean:
	rm -f lisp/*.elc test/*.elc

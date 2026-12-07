# szum-emacs

EMACS ?= emacs
LISP_FILES := $(wildcard lisp/*.el)

.PHONY: all test compile clean

all: compile test

## Byte-compile every package.
compile:
	$(EMACS) -Q --batch -L lisp -f batch-byte-compile $(LISP_FILES)

## Run the ERT suite.  No network access is needed.
test:
	$(EMACS) -Q --batch -L lisp -l test/run-tests.el

clean:
	rm -f lisp/*.elc test/*.elc

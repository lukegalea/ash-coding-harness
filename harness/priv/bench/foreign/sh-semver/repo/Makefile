.PHONY: test lint

test:
	@sh tests/run.sh tests/cases.txt

lint:
	@sh -n bin/semver && sh -n tests/run.sh

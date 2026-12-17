.PHONY: build install test test-ui bridge-test model-test navigation-test bench ci dmg doctor verify clean

build:
	./scripts/build.sh

install:
	./scripts/install.sh --install-applications --open

test:
	./scripts/test.sh

test-ui:
	./scripts/test.sh --ui

bridge-test:
	./scripts/bridge-test.sh

model-test:
	./scripts/model-test.sh

navigation-test:
	./scripts/navigation-test.sh --compile-only

bench:
	./scripts/bench.sh

ci:
	./scripts/ci-check.sh

dmg:
	./scripts/build-dmg.sh

doctor:
	@if [ -x /Applications/Blueski.app/Contents/MacOS/Blueski ]; then \
		/Applications/Blueski.app/Contents/MacOS/Blueski --doctor; \
	else \
		../Blueski.app/Contents/MacOS/Blueski --doctor; \
	fi

verify:
	python3 ./scripts/verify_clients.py

clean:
	rm -rf dist engine/target ../Blueski.app

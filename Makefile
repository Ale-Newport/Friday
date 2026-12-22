# Friday — developer entry points. Thin wrappers over swift / uv / xcodegen / xcodebuild.
SHELL := /bin/bash
DERIVED = build/DerivedData

.PHONY: help bootstrap project test test-sidecar app run release install package-sidecar personaplex bench measure clean

help:
	@echo "make bootstrap       fetch the speech library + models and the Obscura browser (checksum-verified), set up the Python sidecar, generate Friday.xcodeproj"
	@echo "make test            Swift package tests (no microphone, key or network needed)"
	@echo "make test-sidecar    Python sidecar unit tests"
	@echo "make app             build Friday.app (Debug; also builds and embeds Friday Condition Agent.app and fridayctl)"
	@echo "make run             build and launch Friday.app (Debug; uses Sidecar/.venv for the browser agent)"
	@echo "make release         build a Release Friday.app (embeds the packaged sidecar when Sidecar/dist exists)"
	@echo "make package-sidecar package the Python sidecar with PyInstaller for the Release app"
	@echo "make personaplex     build the optional PersonaPlex helper (experimental English conversation engine; needs Xcode's Metal Toolchain)"
	@echo "make install         copy the Release app to /Applications"
	@echo "make bench           build the friday-bench measurement tool (Release)"
	@echo "make measure         measure the Release app's idle cost with Scripts/measure-app.sh (needs make release + make bench)"

bootstrap:
	Scripts/fetch-sherpa.sh
	Scripts/fetch-speech-models.sh
	Scripts/fetch-neural-wakeword.sh
	Scripts/fetch-obscura.sh
	cd Sidecar && uv sync
	$(MAKE) project

project:
	xcodegen generate

test:
	swift test

test-sidecar:
	cd Sidecar && uv run pytest tests --ignore=tests/integration -q

app: project
	set -o pipefail; xcodebuild -project Friday.xcodeproj -scheme Friday -configuration Debug -derivedDataPath $(DERIVED) build | tail -5

run: app
	open $(DERIVED)/Build/Products/Debug/Friday.app

release: project
	set -o pipefail; xcodebuild -project Friday.xcodeproj -scheme Friday -configuration Release -derivedDataPath $(DERIVED) build | tail -5

package-sidecar:
	Scripts/package-sidecar.sh

personaplex:
	Scripts/build-personaplex.sh

install: release
	ditto $(DERIVED)/Build/Products/Release/Friday.app /Applications/Friday.app
	@echo "Installed. Open Friday from /Applications; enable Open at Login in Settings ▸ General."

bench:
	swift build -c release --product friday-bench

measure: bench
	Scripts/measure-app.sh

clean:
	rm -rf .build build Friday.xcodeproj

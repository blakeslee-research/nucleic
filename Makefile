# Nucleic build channels.
#
# Each target sets NUCLEIC_CHANNEL, which Package.swift reads to pick the app
# executable's product (== process) name and the compile-time channel define that
# drives BuildChannel / the warning banner:
#
#   channel  process name     banner                  built from   how
#   -------  ---------------  ----------------------  -----------  ----------------
#   dev      nucleic-local    red "Local Build"       dev          make dev / run
#   beta     nucleic-beta     blue "Beta"             staging      make beta
#   rc       nucleic-rc       gold "Release Candidate"  rc         make rc
#   stable   nucleic          none                    main         make stable
#
# `--build-system native` is required in this repo (iCloud + SwiftBuild codesign
# workaround). dev is a debug build; beta/rc/stable are release-optimized.

BUILDSYS := --build-system native

.PHONY: dev run beta rc stable test clean app-dev app-beta app-rc app-stable apps \
        dmg-beta dmg-rc dmg-stable release-beta release-rc release-stable ios-release

## dev: build the dev channel (process: nucleic-local)
dev:
	NUCLEIC_CHANNEL=dev swift build $(BUILDSYS) --product nucleic-local

## run: build + launch the dev channel
run:
	NUCLEIC_CHANNEL=dev swift run $(BUILDSYS) nucleic-local

## beta: build the beta channel, release-optimized (process: nucleic-beta)
beta:
	NUCLEIC_CHANNEL=beta swift build -c release $(BUILDSYS) --product nucleic-beta

## rc: build the release-candidate channel, release-optimized (process: nucleic-rc)
rc:
	NUCLEIC_CHANNEL=rc swift build -c release $(BUILDSYS) --product nucleic-rc

## stable: build the stable/prod channel, release-optimized (process: nucleic)
stable:
	NUCLEIC_CHANNEL=stable swift build -c release $(BUILDSYS) --product nucleic

## app-dev: package the dev channel as dist/Nucleic Dev.app
app-dev:
	./scripts/package-app.sh dev

## app-beta: package the beta channel as dist/Nucleic Beta.app
app-beta:
	./scripts/package-app.sh beta

## app-rc: package the release-candidate channel as dist/Nucleic RC.app
app-rc:
	./scripts/package-app.sh rc

## app-stable: package the stable channel as dist/Nucleic.app
app-stable:
	./scripts/package-app.sh stable

## apps: package all channels
apps: app-dev app-beta app-rc app-stable

## test: run the test suite
test:
	swift test $(BUILDSYS)

## clean: remove build products
clean:
	swift package clean

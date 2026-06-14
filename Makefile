# Nucleic build channels.
#
# Each target sets NUCLEIC_CHANNEL, which Package.swift reads to pick the app
# executable's product (== process) name and the compile-time channel define that
# drives BuildChannel / the warning banner:
#
#   channel  process name     banner              built from   how
#   -------  ---------------  ------------------  -----------  ----------------
#   dev      nucleic-local    red "Local Build"   dev          make dev / run
#   beta     nucleic-tf       blue "TestFlight"   staging      make beta
#   stable   nucleic          none                main         make stable
#
# `--build-system native` is required in this repo (iCloud + SwiftBuild codesign
# workaround). dev is a debug build; beta/stable are release-optimized.

BUILDSYS := --build-system native

.PHONY: dev run beta stable test clean

## dev: build the dev channel (process: nucleic-local)
dev:
	NUCLEIC_CHANNEL=dev swift build $(BUILDSYS) --product nucleic-local

## run: build + launch the dev channel
run:
	NUCLEIC_CHANNEL=dev swift run $(BUILDSYS) nucleic-local

## beta: build the beta/TestFlight channel, release-optimized (process: nucleic-tf)
beta:
	NUCLEIC_CHANNEL=beta swift build -c release $(BUILDSYS) --product nucleic-tf

## stable: build the stable/prod channel, release-optimized (process: nucleic)
stable:
	NUCLEIC_CHANNEL=stable swift build -c release $(BUILDSYS) --product nucleic

## test: run the test suite
test:
	swift test $(BUILDSYS)

## clean: remove build products
clean:
	swift package clean

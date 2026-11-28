# Production build of Fire TV Remote Studio and installation into /Applications.
#   make            build FireTVRemoteBridge.app (release)
#   make install    build, quit the running app, and move the bundle to /Applications
#   make clean      remove the built bundle

APP     := FireTVRemoteBridge.app
DEST    := /Applications/$(APP)
APPNAME := FireTVRemoteBridge

.PHONY: all build install clean

all: build

build:
	./build-app.sh

install: build
	@if pgrep -x $(APPNAME) >/dev/null; then killall $(APPNAME) 2>/dev/null; sleep 1; fi
	@if pgrep -x $(APPNAME) >/dev/null; then echo "error: $(APPNAME) is still running; quit it and retry"; exit 1; fi
	rm -rf "$(DEST)"
	mv "$(APP)" "$(DEST)"
	@echo "installed $(DEST)"

clean:
	rm -rf "$(APP)"

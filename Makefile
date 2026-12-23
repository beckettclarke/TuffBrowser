.PHONY: gen build test test-full run release install install-fast size icon clean shared-check mobile-gen mobile-build mobile-device mobile-test mobile-archive mobile-testflight mobile-clean web website website-assets social-card

## Desktop app (macOS) — delegates to desktop/Makefile
gen build test test-full run release install install-fast size icon clean:
	@$(MAKE) -C desktop $@

## iPhone / iPad app — delegates to mobile/Makefile (builds and tests on this Mac, no simulator;
## mobile-device DEVICE="<name>" installs on a phone or iPad; mobile-testflight uploads a build)
mobile-gen mobile-build mobile-device mobile-test mobile-archive mobile-testflight mobile-clean:
	@$(MAKE) -C mobile $(patsubst mobile-%,%,$@)

## Type-check shared/TuffKit on its own, for iOS and macOS (no Mac-only or app-only code)
shared-check:
	@shared/check.sh

## Serve the website locally on http://127.0.0.1:4173
web website:
	@echo "Serving website/ at http://127.0.0.1:4173"
	@python3 -m http.server 4173 --bind 127.0.0.1 --directory website

## Sync shared branding artwork into website/assets/
website-assets:
	@mkdir -p website/assets
	@cp "branding/TuffBrowser Logo.svg" website/assets/logo.svg
	@cp "branding/TuffBrowser Icon 556p.png" website/assets/icon.png
	@cp branding/favicon.png website/assets/favicon.png
	@echo "Synced branding assets → website/assets/"

## Render the link preview image (og:image) from branding/social-card.html with Chrome
social-card:
	@mkdir -p build/social-card
	@"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --hide-scrollbars \
		--allow-file-access-from-files --user-data-dir="$(CURDIR)/build/social-card/chrome" --force-device-scale-factor=2 \
		--window-size=1200,630 --virtual-time-budget=3000 --screenshot="$(CURDIR)/build/social-card/card.png" \
		"file://$(CURDIR)/branding/social-card.html" 2>/dev/null
	@sips -s format jpeg -s formatOptions 82 build/social-card/card.png --out website/assets/social-card.jpg >/dev/null
	@echo "Wrote website/assets/social-card.jpg"

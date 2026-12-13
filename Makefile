.PHONY: gen build test test-full run release install install-fast size icon clean web website website-assets

## Desktop app (macOS) — delegates to desktop/Makefile
gen build test test-full run release install install-fast size icon clean:
	@$(MAKE) -C desktop $@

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

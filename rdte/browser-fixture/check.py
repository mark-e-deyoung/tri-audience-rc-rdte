"""Public synthetic browser smoke; no actual assistive product or account."""
import hashlib
import json
from pathlib import Path
from playwright.sync_api import sync_playwright

FIXTURE = Path(__file__).with_name("fixture.html")


def require(ok, message):
    if not ok:
        raise AssertionError(message)


def session(browser):
    context = browser.new_context(accept_downloads=False, service_workers="block")
    attempted = []
    try:
        def deny(route):
            attempted.append("blocked")
            route.abort()
        context.route("**/*", deny)
        page = context.new_page()
        page.set_default_timeout(3000)
        page.set_content(FIXTURE.read_text(), wait_until="domcontentloaded")
        require(page.get_by_role("heading", name="Accessible training fixture").count() == 1, "heading")
        page.keyboard.press("Tab")
        require(page.get_by_role("button", name="Review details").evaluate(
            "(element) => document.activeElement === element"), "keyboard focus")
        page.keyboard.press("Enter")
        require(page.get_by_role("heading", name="Training details").is_visible(), "activation")
        ax1 = page.locator("body").aria_snapshot()
        require("Training details" in ax1, "semantic state")
        page.keyboard.press("Tab")
        require(page.get_by_role("button", name="Stop training").evaluate(
            "(element) => document.activeElement === element"), "stop focus")
        page.keyboard.press("Enter")
        require(page.get_by_role("button", name="Review details").is_disabled(), "stop")
        ax2 = page.locator("body").aria_snapshot()
        require("Training stopped" in ax2 and "Training details" not in ax2, "stopped semantic state")
        require(not attempted, "page network attempted")
        return {"keyboard":"PASS", "semantic_snapshot_proxy":"PASS",
                "stop":"PASS", "page_network_requests":len(attempted),
                "state_sha256":hashlib.sha256((ax1+"\n"+ax2).encode()).hexdigest()}
    finally:
        context.close()


with sync_playwright() as p:
    browser = p.chromium.launch(headless=True, args=["--disable-background-networking","--disable-sync"], timeout=10000)
    try:
        a, b = session(browser), session(browser)
        require(a == b, "repeatability")
        print(json.dumps({"evidence_class":"PUBLIC_SYNTHETIC_BROWSER_SUBSTRATE",
                          "browser":browser.version,"runs":2,**a,
                          "native_product":"NOT_RUN","screen_reader":"NOT_RUN","switch":"NOT_RUN","voice":"NOT_RUN"},
                         sort_keys=True))
    finally:
        browser.close()

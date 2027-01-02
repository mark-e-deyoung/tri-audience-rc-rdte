"""Public practice only. Measure keyboard inputs, never infer user effort or AT support."""
import json
from pathlib import Path
from playwright.sync_api import sync_playwright

EXPECTED = "Library visit, Tuesday at 10 AM"
HTML = Path(__file__).with_name("daily.html").read_text()


def verify(condition, message):
    if not condition:
        raise AssertionError(message)


def trial(browser, width, assisted):
    context = browser.new_context(viewport={"width": width, "height": 700},
                                  accept_downloads=False, service_workers="block")
    attempted = []
    try:
        def block(route):
            attempted.append(True)
            route.abort()
        context.route("**/*", block)
        page = context.new_page()
        page.set_default_timeout(3000)
        page.set_content(HTML)
        draft = page.get_by_role("textbox", name="Reminder draft")
        def button(name):
            return page.get_by_role("button", name=name, exact=True)
        def focused(control):
            verify(control.evaluate("e=>document.activeElement===e"), "focus")
        def fits():
            verify(page.evaluate("document.documentElement.scrollWidth<=innerWidth"), "reflow")
        press = page.keyboard.press
        verify(draft.input_value() == "", "fresh seed")
        fits()
        press("Tab")
        focused(button("Use appointment details"))
        press("Enter" if assisted else "Tab")
        focused(draft)
        if not assisted:
            page.keyboard.type(EXPECTED)
        verify(draft.input_value() == EXPECTED, "draft parity")
        verify(button("Use appointment details").is_disabled(), "no overwrite")
        verify(EXPECTED in page.locator("body").aria_snapshot(), "semantic appointment")
        if assisted:
            verify("Draft ready for review" in page.get_by_role("status").inner_text(), "review cue")
        press("End")
        page.keyboard.type("!")
        press("Tab")
        focused(button("Pause assistance"))
        press("Enter")
        focused(button("Resume assistance"))
        verify("paused" in page.get_by_role("status").inner_text(), "pause")
        press("Enter")
        verify(draft.input_value() == EXPECTED+"!", "no re-entry")
        fits()
        if assisted:
            press("Escape")
        else:
            press("Tab")
            focused(button("Stop assistance"))
            press("Enter")
        focused(button("Stop assistance"))
        verify(button("Pause assistance").is_disabled(), "no implicit restart")
        verify(button("Use appointment details").is_disabled(), "stop")
        press("Shift+Tab")
        focused(draft)
        press("End")
        page.keyboard.type("?")
        verify(draft.input_value() == EXPECTED+"!?", "manual takeover")
        verify("stopped" in page.get_by_role("status").inner_text(), "persistent stop")
        fits()
        verify(not attempted, "unexpected page request")
        return {"width":width, "assisted":assisted, "navigation_or_activation_keys_to_draft":2,
                "characters_typed_to_draft":0 if assisted else len(EXPECTED),
                "retyped_after_pause":0,"manual_takeover":True}
    finally:
        context.close()


with sync_playwright() as driver:
    browser = driver.chromium.launch(headless=True, args=["--disable-background-networking"])
    try:
        def run():
            return [trial(browser, width, mode) for width in (320, 1024) for mode in (False, True)]
        results = run()
        verify(results == run(), "independent context repeatability")
        print(json.dumps({"daily_fixture":"PASS","browser":browser.version,"repetitions":2,
                          "results":results,"native_product":"NOT_RUN","human_usability":"NOT_RUN",
                          "screen_reader":"NOT_RUN","switch_voice_gaze":"NOT_RUN"}))
    finally:
        browser.close()

"""Offline mobile UI regression test. Requires Python Playwright and Chromium."""
from pathlib import Path
from urllib.parse import parse_qs

from playwright.sync_api import sync_playwright


HTML = (Path(__file__).resolve().parents[2] / "main/setup.html").read_text()
URL = "http://setup.test/"
NETWORKS = [
    {"ssid": "<b>Guest & FC</b>", "rssi": -78, "secured": False},
    {"ssid": "FC", "rssi": -44, "secured": True},
]


def check(browser, width):
    page = browser.new_page(viewport={"width": width, "height": 720},
                            is_mobile=True, has_touch=True)
    page.set_default_timeout(7000)
    scans = iter([None, [], NETWORKS])
    submissions = []
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))

    def respond(route):
        path = route.request.url.removeprefix(URL)
        if not path:
            route.fulfill(body=HTML, content_type="text/html;charset=utf-8")
        elif path == "api/wifi/scan":
            result = next(scans)
            if result is None:
                route.fulfill(status=500)
            else:
                route.fulfill(json=result)
        elif path == "api/wifi":
            assert route.request.method == "POST"
            submissions.append(parse_qs(route.request.post_data, keep_blank_values=True))
            route.fulfill(body="ok")
        elif path == "api/info":
            connected = len(submissions) == 2
            route.fulfill(json={"provisioning": not connected, "wifi_connected": connected,
                                "ssid": NETWORKS[0]["ssid"]})
        else:
            route.abort()

    page.route("**/*", respond)
    page.goto(URL)
    page.get_by_text("搜索失败", exact=False).wait_for()
    assert page.is_visible("#ssid")
    page.tap("#scan")
    page.get_by_text("没有搜到", exact=False).wait_for()
    page.tap("#scan")
    page.locator(".net").first.tap()
    assert page.input_value("#ssid") == "FC"
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    assert not page.locator("#list b").count()
    page.fill("#password", "123")
    page.tap("#toggle")
    assert page.get_attribute("#password", "type") == "text"
    page.tap("#submit")
    assert not submissions
    page.fill("#password", "a+b &=88")
    page.evaluate("document.querySelector('#submit').click();document.querySelector('#submit').click()")
    page.get_by_text("没能连上", exact=False).wait_for()
    assert submissions == [{"ssid": ["FC"], "password": ["a+b &=88"]}]
    assert page.input_value("#password") == "a+b &=88"
    page.tap("#manual")
    page.fill("#ssid", "隐藏网络")
    assert page.input_value("#password") == ""
    page.locator(".net").last.tap()
    assert not page.is_visible("#password")
    page.tap("#submit")
    page.get_by_role("button", name="连接成功").wait_for()
    assert submissions[1] == {"ssid": [NETWORKS[0]["ssid"]], "password": [""]}
    assert not errors, errors
    page.close()
    print("PASS mobile setup", width)


if __name__ == "__main__":
    with sync_playwright() as playwright:
        chromium = playwright.chromium.launch()
        for size in (320, 390, 430):
            check(chromium, size)
        chromium.close()

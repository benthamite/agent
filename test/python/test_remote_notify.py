"""Tests for the phone page's notification bell, with a fake Agents app bridge."""
import json
import unittest
from pathlib import Path

try:
    from playwright.sync_api import sync_playwright
except ImportError:
    sync_playwright = None

PAGE = Path(__file__).resolve().parents[2] / "etc/agent-remote.html"
SESSIONS = [
    {"id": "s1", "name": "one", "backend": "claude-code", "account": "a",
     "state": "waiting", "changed": 0, "snoozed": False},
    {"id": "s2", "name": "two", "backend": "claude-code", "account": "a",
     "state": "busy", "changed": 0, "snoozed": False},
]
# What the app's bridge does, minus Android: it records the calls and
# grants modes at once unless told to wait for a permission answer.
FAKE_APP = """
window.appCalls = [];
window.appMode = "off";
window.appAsks = false;
window.AgentApp = {
  notifyMode: () => window.appMode,
  setNotifyMode: (m) => {
    window.appCalls.push(["mode", m]);
    if (window.appAsks && m !== "off") return window.appMode;
    window.appMode = m;
    return m;
  },
  setViewing: (id) => window.appCalls.push(["viewing", id]),
};
"""


@unittest.skipIf(sync_playwright is None, "playwright is not installed")
class RemoteNotifyTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.playwright = sync_playwright().start()
        cls.browser = cls.playwright.chromium.launch(headless=True)

    @classmethod
    def tearDownClass(cls):
        cls.browser.close()
        cls.playwright.stop()

    def setUp(self):
        self.default = True
        self.off = set()
        self.posts = []
        self.fail = False

    def notify(self, body):
        """Do what Emacs does with a choice, and return the answer."""
        ids = {s["id"] for s in SESSIONS}
        if "id" not in body:
            self.default, self.off = body["on"], set() if body["on"] else set(ids)
        elif body.get("only"):
            self.default, self.off = False, ids - {body["id"]}
        else:
            (self.off.discard if body["on"] else self.off.add)(body["id"])
        return {"ok": True, "any": self.off != ids}

    def open(self, with_app):
        context = self.browser.new_context(
            viewport={"width": 390, "height": 780}, has_touch=True, is_mobile=True)
        self.addCleanup(context.close)
        if with_app:
            context.add_init_script(FAKE_APP)
        page = context.new_page()
        page.route("**/*", self.handle)
        page.goto("http://phone.test/")
        page.wait_for_selector(".card")
        return page

    def handle(self, route):
        url = route.request.url
        if url == "http://phone.test/":
            route.fulfill(body=PAGE.read_text(encoding="utf-8"), content_type="text/html")
        elif "/api/sessions" in url:
            route.fulfill(json={"notify": self.default, "sessions": [
                dict(s, notify=s["id"] not in self.off) for s in SESSIONS]})
        elif "/api/notify" in url:
            body = json.loads(route.request.post_data)
            self.posts.append(body)
            if self.fail:
                route.fulfill(status=500, json={"error": "no"})
            else:
                route.fulfill(json=self.notify(body))
        elif "/api/output" in url:
            sid = url.split("id=")[1].split("&")[0]
            name = next(s["name"] for s in SESSIONS if s["id"] == sid)
            route.fulfill(json={"id": sid, "name": name, "state": "waiting",
                                "notify": sid not in self.off, "output": "screen"})
        elif "/api/history" in url:
            route.fulfill(json={"available": False})
        else:
            route.fulfill(status=404, json={"error": "not found"})

    @staticmethod
    def bell(page, selector):
        return page.evaluate("""(s) => { const b = document.querySelector(s);
          return { hidden: b.hidden, on: b.classList.contains('on'), label: b.title,
                   paths: b.querySelector('path').getAttribute('d').split('M').length }; }""",
                             selector)

    def test_bell_hidden_in_a_browser(self):
        page = self.open(with_app=False)
        self.assertTrue(self.bell(page, "#list-notify")["hidden"])
        self.assertTrue(self.bell(page, "#notify")["hidden"])
        self.assertEqual(page.locator(".card-bell").count(), 0)

    def tap(self, page, selector):
        page.click(selector)
        page.wait_for_timeout(80)

    def cards(self, page):
        return page.evaluate("""() => [...document.querySelectorAll('.card-bell')].map(
          (b) => b.classList.contains('on'))""")

    def test_main_bell_cycles_for_all_sessions(self):
        page = self.open(with_app=True)
        self.assertEqual(self.bell(page, "#list-notify")["label"], "Notifications off")
        self.assertEqual(self.cards(page), [False, False])
        self.tap(page, "#list-notify")
        visual = self.bell(page, "#list-notify")
        self.assertIn("no sound", visual["label"])
        self.assertEqual(self.cards(page), [True, True])
        self.assertEqual(self.posts, [{"on": True}])
        self.tap(page, "#list-notify")
        sound = self.bell(page, "#list-notify")
        self.assertIn("and sound", sound["label"])
        self.assertGreater(sound["paths"], visual["paths"])
        self.tap(page, "#list-notify")
        self.assertEqual(self.bell(page, "#list-notify")["label"], "Notifications off")
        self.assertEqual(self.cards(page), [False, False])
        self.assertEqual(page.evaluate("appCalls.filter((c) => c[0] === 'mode')"),
                         [["mode", "visual"], ["mode", "sound"], ["mode", "off"]])

    def test_session_bell_from_off_turns_on_that_session_alone(self):
        page = self.open(with_app=True)
        page.click(".card")
        page.wait_for_selector("#session-view.active")
        self.tap(page, "#notify")
        self.assertTrue(self.bell(page, "#notify")["on"])
        self.assertEqual(self.posts, [{"id": "s1", "on": True, "only": True}])
        page.evaluate("history.back()")
        page.wait_for_selector("#list-view.active")
        page.wait_for_timeout(80)
        self.assertEqual(self.cards(page), [True, False])
        main = self.bell(page, "#list-notify")
        self.assertEqual((main["on"], main["label"]),
                         (True, "Notifications on for some sessions"))
        self.assertEqual(page.locator("#list-notify .half").count(), 1)
        self.tap(page, "#list-notify")
        self.assertEqual(self.cards(page), [True, True])
        self.assertTrue(self.bell(page, "#list-notify")["on"])
        self.assertEqual(page.locator("#list-notify .half").count(), 0)

    def test_main_bell_is_in_line_with_the_cards_bells(self):
        page = self.open(with_app=True)
        for width in (390, 360):
            page.set_viewport_size({"width": width, "height": 780})
            middles = page.evaluate("""() => ['#list-notify svg', '.card-bell svg'].map((s) => {
              const r = document.querySelector(s).getBoundingClientRect();
              return (r.left + r.right) / 2; })""")
            self.assertAlmostEqual(*middles, delta=0.6)
            self.assertLessEqual(page.evaluate(
                "document.querySelector('.list-tools').scrollWidth"), width)

    def test_card_bell_silences_one_session_and_does_not_open_it(self):
        page = self.open(with_app=True)
        self.tap(page, "#list-notify")
        self.tap(page, ".card-bell")
        self.assertEqual(self.cards(page), [False, True])
        self.assertTrue(page.is_visible("#list-view"))
        self.assertEqual(page.evaluate("appMode"), "visual")
        self.tap(page, ".slot:nth-child(2) .card-bell")
        self.assertEqual(self.cards(page), [False, False])
        self.assertEqual(page.evaluate("appMode"), "off")

    def test_session_bell_keeps_the_sound_last_chosen(self):
        page = self.open(with_app=True)
        for _ in range(3):
            self.tap(page, "#list-notify")
        self.tap(page, ".card-bell")
        self.assertEqual(page.evaluate("appMode"), "sound")

    def test_failed_choice_is_undone(self):
        page = self.open(with_app=True)
        self.tap(page, "#list-notify")
        self.fail = True
        self.tap(page, ".card-bell")
        self.assertEqual(self.cards(page), [True, True])

    def test_card_bell_is_at_the_top_right_clear_of_the_text(self):
        page = self.open(with_app=True)
        self.assertEqual(page.evaluate("""() => {
          const box = (s) => document.querySelector(s).getBoundingClientRect();
          document.querySelector('.name').textContent = 'long name '.repeat(20);
          const bell = box('.card-bell svg'), card = box('.card'), name = box('.name');
          const pad = parseFloat(getComputedStyle(document.querySelector('.name')).paddingRight);
          return [name.right - pad <= bell.left, bell.bottom <= box('.age').top,
                  bell.top > card.top, bell.right < card.right]; }"""), [True] * 4)

    def test_bell_waits_for_permission(self):
        page = self.open(with_app=True)
        page.evaluate("appAsks = true")
        page.click("#list-notify")
        self.assertFalse(self.bell(page, "#list-notify")["on"])
        page.evaluate("appMode = 'visual'; agentNotifyModeChanged('visual')")
        self.assertTrue(self.bell(page, "#list-notify")["on"])

    def test_app_hears_the_session_on_show(self):
        page = self.open(with_app=True)
        page.click(".card")
        page.wait_for_selector("#session-view.active")
        page.evaluate("history.back()")
        page.wait_for_selector("#list-view.active")
        viewing = [c[1] for c in page.evaluate("appCalls") if c[0] == "viewing"]
        self.assertEqual(viewing, ["s1", ""])

    def test_tapped_notification_opens_its_session(self):
        page = self.open(with_app=True)
        page.evaluate("agentOpenSession('s2', 'two')")
        page.wait_for_selector("#session-view.active")
        self.assertEqual(page.evaluate("current"), "s2")
        page.evaluate("agentOpenSession('s1', 'one')")
        page.wait_for_function("document.querySelector('#session-title .name').textContent === 'one'")
        self.assertEqual(page.evaluate("current"), "s1")
        # Opening one session over another replaces it, so Back reaches the list.
        page.evaluate("history.back()")
        page.wait_for_selector("#list-view.active")


if __name__ == "__main__":
    unittest.main()

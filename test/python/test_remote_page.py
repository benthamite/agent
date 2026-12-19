"""Tests for the phone page's session view, in headless Chromium with a fake API."""
import json
import unittest
from pathlib import Path

try:
    from playwright.sync_api import sync_playwright
except ImportError:
    sync_playwright = None

PAGE = Path(__file__).resolve().parents[2] / "etc/agent-remote.html"
SESSION = {"id": "s1", "name": "fixture", "backend": "claude-code", "account": "a",
           "state": "waiting", "changed": 0, "snoozed": False}
GEOMETRY = """() => {
  const rect = (id) => { const r = document.getElementById(id).getBoundingClientRect();
                         return [r.top, r.height]; };
  const message = document.querySelectorAll('.msg')[5];
  return { output: rect('output'), status: rect('status'),
           message: message ? message.getBoundingClientRect().top : null }; }"""


def history():
    messages = []
    for i in range(30):
        messages.append({"role": "user", "text": "question %d" % i, "time": None})
        messages.append({"role": "assistant", "text": "answer **%d** " % i + "words " * 40, "time": None})
    return {"available": True, "session": "x", "redacted": True, "messages": messages,
            "before": 0, "after": 1000, "size": 1000, "gap": False}


def output(state="waiting", screen=None, new=None):
    data = dict(SESSION, state=state, output="terminal **text**\nline two")
    if screen is not None:
        data["screen"] = dict({"status": None, "mode": None, "running": False,
                               "writing": None, "card": None, "options": []}, **screen)
    data["history"] = {"available": True, "session": "x", "redacted": True,
                       "messages": new or [], "before": 0, "after": 1000 + len(new or []),
                       "size": 1000, "gap": False}
    return data


@unittest.skipIf(sync_playwright is None, "playwright is not installed")
class RemotePageTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.playwright = sync_playwright().start()
        cls.browser = cls.playwright.chromium.launch(headless=True)

    @classmethod
    def tearDownClass(cls):
        cls.browser.close()
        cls.playwright.stop()

    def setUp(self):
        self.output = output(screen={"mode": "auto mode on"})
        self.history = history()
        self.older = []
        self.keys = []
        self.sent = []
        self.sessions = [SESSION]
        self.settings = {"models": [{"name": "opus", "label": "Opus"},
                                    {"name": "fable", "label": "Fable"}],
                         "model": "opus", "modelName": "Opus 5.5",
                         "efforts": ["low", "medium", "high"], "effort": "high",
                         "fast": False, "locked": None, "note": "Default too.",
                         "fastNote": "Costs."}
        self.changes = []
        self.change_error = None
        self.sent_to = []
        self.send_error = None
        self.bookmarks = [{"path": "~/emacs/sources/", "name": "sources", "removable": False}]
        self.bookmarked = []
        self.browsed = []
        context = self.browser.new_context(
            viewport={"width": 390, "height": 780}, has_touch=True, is_mobile=True)
        self.addCleanup(context.close)
        self.page = context.new_page()
        self.page.route("**/*", self.handle)
        self.page.goto("http://phone.test/")
        self.page.wait_for_selector(".card")
        self.page.evaluate("clearInterval(timer)")
        self.page.click(".card")
        self.page.wait_for_function("document.querySelectorAll('#output .msg, #live').length > 0")
        self.page.wait_for_timeout(100)
        self.page.evaluate("clearInterval(timer)")

    def handle(self, route):
        url = route.request.url
        if url == "http://phone.test/":
            route.fulfill(body=PAGE.read_text(encoding="utf-8"), content_type="text/html")
        elif "/api/sessions" in url:
            route.fulfill(json={"sessions": self.sessions})
        elif "/api/history" in url:
            older = self.older if "before=" in url else None
            route.fulfill(json=older.pop(0) if older else self.history)
        elif "/api/output" in url:
            data = self.output
            if "after=" not in url:
                data = {k: v for k, v in data.items() if k != "history"}
            route.fulfill(json=data)
        elif "/api/settings" in url:
            if route.request.method == "GET":
                route.fulfill(json=self.settings)
                return
            body = json.loads(route.request.post_data)
            self.changes.append((body["id"], body["setting"], body["value"]))
            if self.change_error:
                route.fulfill(status=400, json={"error": self.change_error})
            else:
                route.fulfill(json={"ok": True})
        elif "/api/backends" in url:
            route.fulfill(json={"directory": "~/repos/", "bookmarks": self.bookmarks,
                                "choices": [{"name": "claude", "label": "Claude",
                                             "accounts": []}]})
        elif "/api/directories" in url:
            path = url.split("path=")[1].replace("%2F", "/").replace("%7E", "~")
            self.browsed.append(path)
            route.fulfill(json={"path": path, "parent": "~/",
                                "folders": [{"name": "agent", "modified": 0}]})
        elif "/api/bookmark" in url:
            body = json.loads(route.request.post_data)
            self.bookmarked.append(body)
            mine = {"path": body["path"], "name": "agent", "removable": True}
            route.fulfill(json={"bookmarks": self.bookmarks + ([mine] if body["bookmarked"] else [])})
        elif "/api/key" in url:
            self.keys.append(json.loads(route.request.post_data)["key"])
            route.fulfill(json={"ok": True})
        elif "/api/send" in url:
            if self.send_error:
                route.fulfill(status=400, json={"error": self.send_error})
                return
            body = json.loads(route.request.post_data)
            self.sent.append(body["text"])
            self.sent_to.append(body["id"])
            route.fulfill(json={"ok": True})
        else:
            route.fulfill(status=404, json={"error": "not found"})

    def poll(self, data=None):
        if data is not None:
            self.output = data
        self.page.evaluate("refreshSession(false)")
        self.page.wait_for_timeout(50)

    def geometry(self):
        return self.page.evaluate(GEOMETRY)

    def text(self, selector):
        return self.page.evaluate(
            "(s) => document.querySelector(s).textContent", selector)

    def visible(self, selector):
        return self.page.evaluate(
            "(s) => getComputedStyle(document.querySelector(s)).display !== 'none'", selector)

    def scroll_to(self, top):
        self.page.evaluate("(t) => { document.getElementById('output').scrollTop = t; }", top)
        self.page.wait_for_timeout(30)

    def at_bottom(self):
        return self.page.evaluate("isOutputAtBottom()")

    def test_no_terminal_mirror_in_the_normal_state(self):
        self.poll()
        self.assertFalse(self.visible("#live"))
        self.assertFalse(self.visible("#card"))
        self.assertIsNone(self.page.query_selector("#panel"))
        self.assertEqual(self.text("#status-text"), "auto mode on")

    def test_status_line_never_wraps(self):
        self.poll(output("busy", {"status": "Forging… " + "very long status " * 20,
                                  "running": True}))
        height = self.page.evaluate("document.getElementById('status-text').offsetHeight")
        self.assertLess(height, 24)
        self.assertEqual(self.geometry()["status"][1], 44)
        self.assertEqual(self.page.evaluate("document.documentElement.scrollWidth"), 390)

    def test_nothing_shifts_across_states(self):
        """The conversation's place and size hold through every state change."""
        self.scroll_to(1000)
        self.poll()
        before = self.geometry()
        states = [
            output("busy", {"status": "Forging… 1s", "running": True}),
            output("busy", {"status": "Forging… 2s · 1k tokens", "running": True,
                            "writing": "text still being written " * 30}),
            output("waiting", {"card": "A dialog\n❯ 1. Yes\n  2. No", "options": ["1", "2"]}),
            output("waiting", {"card": "tall\n" * 200, "options": []}),
            output("waiting", {"mode": "auto mode on"}),
            output("waiting", {}),
            output("busy", {"status": "x", "running": True}),
            output("waiting", {"card": "unknown"}),
            output("waiting", {"mode": "manual mode on"}),
        ]
        for state in states:
            self.poll(state)
            with self.subTest(state["screen"]):
                self.assertEqual(self.geometry(), before)

    def test_new_message_follows_only_at_the_bottom(self):
        self.page.evaluate("scrollOutputToBottom()")
        self.poll()
        message = {"role": "assistant", "text": "a new one " * 40, "time": None}
        self.poll(output(new=[message], screen={}))
        self.assertTrue(self.at_bottom())
        self.scroll_to(1000)
        place = self.geometry()
        self.poll(output(screen={}, new=[dict(message, text="another")]) | {
            "history": dict(output(new=[dict(message, text="another")])["history"], after=1002)})
        self.assertEqual(self.geometry(), place)

    def test_provisional_message_is_replaced_in_place(self):
        self.page.evaluate("scrollOutputToBottom()")
        text = "This is being written and goes on " * 6
        self.poll(output("busy", {"status": "F…", "running": True, "writing": text}))
        self.assertIn("being written", self.text("#writing"))
        self.assertTrue(self.at_bottom())
        top = self.page.evaluate("document.querySelector('#writing .msg').getBoundingClientRect().top")
        self.poll(output("busy", {"status": "F…", "running": True, "writing": text},
                         new=[{"role": "assistant", "text": text, "time": None}]))
        self.assertEqual(self.text("#writing"), "")
        self.assertEqual(self.page.evaluate(
            "document.querySelector('#messages').lastElementChild.getBoundingClientRect().top"), top)
        self.assertEqual(self.page.evaluate(
            "[...document.querySelectorAll('.msg')].filter(e => e.textContent.includes('being written')).length"), 1)

    def test_written_text_is_not_provisional(self):
        self.poll(output("busy", {"running": True, "writing": "answer 29 words words words"}))
        self.assertEqual(self.text("#writing"), "")

    def test_no_provisional_when_not_busy(self):
        self.poll(output("waiting", {"writing": "something else entirely"}))
        self.assertEqual(self.text("#writing"), "")

    def test_card_shows_all_of_a_tall_dialog(self):
        lines = ["dialog line %d" % i for i in range(200)]
        self.poll(output("waiting", {"card": "\n".join(lines), "options": []}))
        self.assertTrue(self.visible("#card"))
        self.assertEqual(self.text("#card-text"), "\n".join(lines))
        fits = self.page.evaluate("""() => {
          const c = document.getElementById('card').getBoundingClientRect();
          const o = document.getElementById('output').getBoundingClientRect();
          const t = document.getElementById('card-text');
          return [c.height <= 0.75 * o.height, c.bottom <= o.bottom,
                  t.scrollTop + t.clientHeight >= t.scrollHeight - 2]; }""")
        self.assertEqual(fits, [True, True, True])

    def test_under_a_card_the_conversation_can_be_read(self):
        self.page.evaluate("scrollOutputToBottom()")
        self.poll()
        self.poll(output("waiting", {"card": "tall\n" * 200}))
        self.assertTrue(self.at_bottom())
        visible = self.page.evaluate("""() => {
          const o = document.getElementById('output');
          o.scrollTop = o.scrollHeight;
          const last = document.querySelector('#messages').lastElementChild.getBoundingClientRect();
          return last.bottom <= document.getElementById('card').getBoundingClientRect().top; }""")
        self.assertTrue(visible)
        self.assertTrue(self.at_bottom())

    def test_card_rejoins_lines_the_terminal_wrapped(self):
        card = ("\u2500" * 40 + "\n"
                "\u2726 Heads up \u00b7 Rejecting it drops the outreach that was\n"
                "  promised to Max.\n"
                "  1: Learn more   0: Dismiss")
        data = output("waiting", {"card": card, "options": ["1", "0"]})
        data["columns"] = 60
        self.poll(data)
        self.assertEqual(self.text("#card-text"),
                         "\u2500" * 30 + "\n"
                         "\u2726 Heads up \u00b7 Rejecting it drops the outreach that was"
                         " promised to Max.\n"
                         "  1: Learn more   0: Dismiss")

    def test_card_rejoins_a_wrapped_block_quote(self):
        card = ("\u2502 When you delete an issue, what should happen? The plan\n"
                "\u2502 said keep it.\n"
                "\n"
                "\u276f 1. Mark CANCELLED\n"
                "     The heading stays with all its text, gets CANCELLED and\n"
                "     loses its id.")
        data = output("waiting", {"card": card, "options": ["1"]})
        data["columns"] = 60
        self.poll(data)
        self.assertEqual(self.text("#card-text"),
                         "\u2502 When you delete an issue, what should happen? The plan"
                         " said keep it.\n"
                         "\n"
                         "\u276f 1. Mark CANCELLED\n"
                         "     The heading stays with all its text, gets CANCELLED and"
                         " loses its id.")
        # A wrapped description continues under its text, not at the edge.
        lefts = self.page.evaluate("""() => {
          const line = document.querySelectorAll('#card-text .line')[3];
          const range = document.createRange();
          range.selectNodeContents(line);
          const rows = [...range.getClientRects()].map(r => Math.round(r.left));
          const first = line.textContent.indexOf('The');
          range.setStart(line.firstChild, first);
          range.setEnd(line.firstChild, first + 1);
          return [Math.round(range.getBoundingClientRect().left), rows.length > 1 ? Math.min(...rows.slice(1)) : null]; }""")
        self.assertEqual(lefts[0], lefts[1])

    def test_card_keeps_its_lines_without_a_width(self):
        self.poll(output("waiting", {"card": "a full line\n  and the next"}))
        self.assertEqual(self.text("#card-text"), "a full line\n  and the next")

    def jump(self, direction):
        self.page.click("#%s-prompt" % direction)
        self.page.wait_for_function(
            "!document.getElementById('previous-prompt').disabled")
        self.page.wait_for_timeout(30)

    def prompt_at_top(self):
        """Return the text of the message a jump left at the top of the view."""
        return self.page.evaluate("""() => {
          const top = document.getElementById('output').getBoundingClientRect().top;
          const el = [...document.querySelectorAll('.msg')].find(
            (m) => Math.abs(m.getBoundingClientRect().top - top - 10) <= 2);
          return el ? el.textContent : null; }""")

    def test_arrows_go_through_the_prompts(self):
        self.page.evaluate("scrollOutputToBottom()")
        self.jump("previous")
        last = int(self.prompt_at_top().split()[1])
        self.jump("previous")
        self.assertEqual(self.prompt_at_top(), "question %d" % (last - 1))
        self.poll()
        self.assertEqual(self.prompt_at_top(), "question %d" % (last - 1))
        self.jump("next")
        self.assertEqual(self.prompt_at_top(), "question %d" % last)
        for _ in range(30):
            self.jump("next")
        self.assertTrue(self.at_bottom())

    def test_previous_from_inside_an_answer_goes_to_its_prompt(self):
        self.page.evaluate("""() => { const o = document.getElementById('output');
          const m = document.querySelectorAll('.msg')[21];
          o.scrollTop += m.getBoundingClientRect().top - o.getBoundingClientRect().top + 30; }""")
        self.jump("previous")
        self.assertEqual(self.prompt_at_top(), "question 10")

    def test_an_image_is_part_of_its_prompt(self):
        time = "2026-12-18T10:00:00Z"
        messages = history()["messages"]
        messages[20:21] = [{"role": "user", "text": "with image", "time": time},
                           {"role": "user", "text": "[image]", "time": time}]
        self.page.evaluate("(m) => appendMessages(m, true)", messages)
        self.scroll_to(0)
        for _ in range(11):
            self.jump("next")
        self.assertIn("with image", self.prompt_at_top())
        self.jump("next")
        self.assertEqual(self.prompt_at_top(), "question 11")
        self.jump("previous")
        self.assertIn("with image", self.prompt_at_top())

    def test_previous_loads_history_until_a_prompt(self):
        long_answer = {"role": "assistant", "text": "words " * 2000, "time": None}
        base = dict(history(), messages=[long_answer])
        self.older = [dict(base, before=500), dict(base, before=200, messages=[]),
                      dict(base, before=0, messages=[
                          {"role": "user", "text": "the first", "time": None}, long_answer])]
        self.page.evaluate("(m) => { appendMessages(m, true); past.before = 900;"
                           " scrollOutputToBottom(); }", [long_answer])
        self.jump("previous")
        self.assertEqual(self.prompt_at_top(), "the first")
        self.assertEqual(self.older, [])

    def test_previous_stops_at_the_start(self):
        self.scroll_to(0)
        self.jump("previous")
        self.assertEqual(
            self.page.evaluate("document.getElementById('output').scrollTop"), 0)

    def test_header_is_a_title_bar_over_a_toolbar(self):
        self.page.evaluate("""() => { renderSessionHead({ name: 'a long name '.repeat(9),
            project: 'project', account: 'account', state: 'busy' });
          const b = document.getElementById('notify');
          b.hidden = false;
          b.innerHTML = '<svg viewBox="0 0 24 24"></svg>';
          showSessionTrouble('Offline'); }""")
        for width, least in ((390, 44), (360, 44), (320, 36)):
            self.page.set_viewport_size({"width": width, "height": 780})
            with self.subTest(width):
                boxes = self.page.evaluate("""() => Object.fromEntries(
                  ['back', 'session-title', 'session-status', 'previous-prompt', 'next-prompt',
                   'new', 'restart', 'exit', 'notify'].map((id) => {
                    const r = document.getElementById(id).getBoundingClientRect();
                    return [id, { left: r.left, right: r.right, top: r.top, bottom: r.bottom,
                                  width: r.width, height: r.height }]; }))""")
                back = boxes["back"]
                self.assertEqual(back["left"], 0)
                self.assertGreaterEqual(back["width"], 56)
                tools = ["back", "previous-prompt", "next-prompt", "new", "restart", "exit", "notify"]
                for row in (["session-title", "session-status"], tools):
                    for one, other in zip(row, row[1:]):
                        self.assertLessEqual(boxes[one]["right"], boxes[other]["left"] + 0.5)
                    self.assertLessEqual(boxes[row[-1]]["right"], width + 0.5)
                for tool in tools:
                    self.assertGreaterEqual(boxes[tool]["top"],
                                            boxes["session-title"]["bottom"])
                    self.assertGreaterEqual(boxes[tool]["width"], least)
                    self.assertGreaterEqual(boxes[tool]["height"], 44)

    def test_back_button_returns_to_the_list(self):
        self.page.click("#back")
        self.page.wait_for_selector("#list-view.active")

    def open_settings(self):
        self.page.click("#session-title")
        self.page.wait_for_selector("#set-fast button")

    def picked(self):
        return [self.text("#set-%s .picked" % s) for s in ("model", "effort", "fast")]

    def test_settings_change_once_the_session_reports_it(self):
        self.open_settings()
        self.assertEqual(self.picked(), ["Opus", "high", "Off"])
        self.assertEqual(self.labels("#set-effort"), ["low", "medium", "high"])
        self.page.click("#set-model button:text('Opus')")
        self.page.click("#set-model button:text('Fable')")
        self.poll()
        self.assertEqual(self.changes, [("s1", "model", "fable")])
        self.assertEqual(self.picked(), ["Fable", "high", "Off"])
        self.assertTrue(self.page.is_disabled("#set-effort button"))
        self.settings.update(model="fable", modelName="Fable 5.2")
        self.poll()
        self.assertTrue(self.page.is_enabled("#set-effort button"))
        self.assertEqual(self.page.evaluate("document.querySelectorAll('.changing').length"), 0)
        self.page.click("#set-fast button:text('On')")
        self.page.wait_for_timeout(50)
        self.assertEqual(self.changes[-1], ("s1", "fast", True))

    def test_refused_setting_goes_back_and_says_why(self):
        self.change_error = "Not changed: a dialog is open"
        self.open_settings()
        self.page.click("#set-effort button:text('low')")
        self.page.wait_for_timeout(100)
        self.assertEqual(self.text("#settings-error"), self.change_error)
        self.assertEqual(self.picked(), ["Opus", "high", "Off"])

    def test_setting_the_session_never_makes_is_given_up(self):
        self.open_settings()
        self.page.click("#set-effort button:text('low')")
        self.page.evaluate("settingWanted.until = 0")
        self.poll()
        self.page.wait_for_timeout(50)
        self.assertIn("has not made the change", self.text("#settings-error"))
        self.assertEqual(self.picked(), ["Opus", "high", "Off"])

    def test_locked_settings_show_but_do_not_change(self):
        self.settings.update(models=[], model=None, modelName="gpt-6.2-sol",
                             efforts=[], locked="Only there")
        self.open_settings()
        self.assertEqual(self.text("#settings-error"), "Only there")
        self.assertEqual(self.picked(), ["gpt-6.2-sol", "high", "Off"])
        self.assertEqual(self.page.evaluate(
            "document.querySelectorAll('.options button:not(:disabled)').length"), 0)

    def test_summary_names_the_model(self):
        names = self.page.evaluate("""() => ["Opus 5.5", "Fable 5.2 (1M context)",
          "gpt-6.2-sol", "", null].map((model) =>
            summary({ ...listSessions[0], model }).querySelector('.model').textContent)""")
        self.assertEqual(names, ["Opus 5.5", "Fable 5.2", "gpt-6.2-sol", "claude", "claude"])

    def long_press(self, selector):
        box = self.page.locator(selector).first.bounding_box()
        self.page.mouse.move(box["x"] + 10, box["y"] + 10)
        self.page.mouse.down()
        self.page.wait_for_timeout(600)
        self.page.mouse.up()
        self.page.wait_for_timeout(50)

    def panel(self, sheet):
        return self.page.evaluate("""(s) => {
          const r = document.querySelector(s + ' .panel').getBoundingClientRect();
          return { top: r.top, bottom: r.bottom }; }""", sheet)

    def test_sheets_hang_from_the_bar_that_opens_them(self):
        bar = "document.querySelector('.view.active header').getBoundingClientRect().bottom"
        for button, sheet in (("#exit", "#exit-sheet"), ("#restart", "#restart-sheet"),
                              ("#new", "#new-sheet"), ("#session-title", "#settings-sheet")):
            with self.subTest(sheet):
                self.page.click(button)
                self.page.wait_for_timeout(50)
                panel = self.panel(sheet)
                self.assertAlmostEqual(panel["top"], self.page.evaluate(bar), delta=0.5)
                self.assertLess(panel["bottom"], 780)
                self.page.mouse.click(200, 20)
                self.assertFalse(self.visible(sheet))

    def test_exit_from_a_swipe_opens_by_its_card(self):
        self.page.go_back()
        self.page.wait_for_selector("#list-view.active")
        for top in (150, 700):
            with self.subTest(top):
                card = self.page.evaluate("""(top) => {
                  const el = document.querySelector('.slot');
                  el.style.marginTop = '';
                  el.style.marginTop = top - el.getBoundingClientRect().top + 'px';
                  openExitFor(el.session, el);
                  return el.getBoundingClientRect().bottom; }""", top)
                panel = self.panel("#exit-sheet")
                self.assertLessEqual(panel["bottom"], 780 - 13)
                if top == 150:
                    self.assertAlmostEqual(panel["top"], card, delta=0.5)
                self.page.evaluate("closeSheets()")

    def test_new_sheet_bookmarks(self):
        self.page.click("#new")
        self.page.wait_for_selector(".folder")
        self.assertEqual(self.labels("#bookmarks"), ["★ sources"])
        self.long_press(".folder")
        self.assertEqual(self.browsed, ["~/repos/"])
        self.assertTrue(self.visible("#bookmark-ask"))
        self.assertIn("~/repos/agent/", self.text("#bookmark-ask-text"))
        self.page.click("#bookmark-ask-go")
        self.page.wait_for_timeout(50)
        self.assertEqual(self.bookmarked, [{"path": "~/repos/agent/", "bookmarked": True}])
        self.assertEqual(self.labels("#bookmarks"), ["★ sources", "★ agent"])
        self.assertFalse(self.visible("#bookmark-ask"))
        self.long_press("#bookmarks button")
        self.assertFalse(self.visible("#bookmark-ask"))
        self.assertIn("remove it there", self.text("#new-note"))
        self.page.click("#bookmarks button")
        self.page.wait_for_timeout(50)
        self.assertEqual(self.browsed[-1], "~/emacs/sources/")

    def test_card_goes_away(self):
        self.poll(output("waiting", {"card": "A dialog"}))
        self.poll(output("waiting", {}))
        self.assertFalse(self.visible("#card"))
        self.assertEqual(self.page.evaluate("document.getElementById('output').style.paddingBottom"), "")

    def test_terminal_text_stays_unrendered(self):
        self.poll(output("waiting", {"card": "**not bold** ⏵⏵ mode"}))
        self.assertEqual(self.page.evaluate(
            "document.querySelectorAll('#card-text :not(span.line), #card-text .line *').length"), 0)
        self.assertIn("**not bold** >> mode", self.text("#card-text"))

    def labels(self, selector):
        return self.page.evaluate(
            "(s) => [...document.querySelectorAll(s + ' button')]"
            ".filter(b => b.offsetParent).map(b => b.textContent)", selector)

    def test_no_keys_at_the_input_box(self):
        self.poll()
        self.assertEqual(self.labels("#session-view #conversation"), [])
        self.assertEqual(self.labels("#status"), ["···"])
        self.assertTrue(self.visible(".compose"))

    def test_stop_while_a_turn_runs(self):
        self.poll(output("busy", {"status": "Forging…", "running": True}))
        self.assertEqual(self.labels("#status"), ["Stop", "···"])
        self.page.click("#stop")
        self.page.wait_for_timeout(100)
        self.assertEqual(self.keys, ["esc"])
        self.poll(output("waiting", {}))
        self.assertEqual(self.labels("#status"), ["···"])

    def test_dialog_keys_with_the_options_on_screen(self):
        self.poll(output("waiting", {"card": "A dialog", "options": ["1", "2", "3"]}))
        self.assertEqual(self.labels("#card"), ["1", "2", "3", "↑", "↓", "Enter", "Esc"])
        self.page.click("#card-keys button:has-text('2')")
        self.page.wait_for_timeout(100)
        self.assertEqual(self.keys, ["2"])
        before = self.page.query_selector("#card-keys button")
        self.poll(output("waiting", {"card": "A dialog", "options": ["1", "2", "3"]}))
        self.assertTrue(before.evaluate("b => b.isConnected"))
        self.poll(output("waiting", {"card": "A notice", "options": ["1", "0"]}))
        self.assertEqual(self.labels("#card"), ["0", "1", "↑", "↓", "Enter", "Esc"])

    def test_more_keys_are_always_there_and_shift_nothing(self):
        self.scroll_to(1000)
        self.poll()
        before = self.geometry()
        self.assertFalse(self.visible("#more"))
        self.page.click("#more-toggle")
        self.assertTrue(self.visible("#more"))
        labels = self.labels("#more")
        for key in ["^C", "y", "n", "Shift Tab", "Tab", "Esc", "↑", "↓", "Enter"]:
            self.assertIn(key, labels)
        self.assertEqual(self.geometry(), before)
        self.page.click("#more button:has-text('^C')")
        self.page.wait_for_timeout(350)
        self.assertEqual(self.keys, ["ctrl-c"])
        self.assertEqual(self.geometry(), before)
        self.page.click("#more-toggle")
        self.assertFalse(self.visible("#more"))
        self.assertEqual(self.geometry(), before)

    def test_keys_do_not_jump_the_view(self):
        self.scroll_to(1000)
        self.poll(output("waiting", {"card": "A dialog", "options": ["1"]}))
        before = self.geometry()
        self.page.click("#card-keys button:has-text('Esc')")
        self.page.wait_for_timeout(400)
        self.assertEqual(self.geometry(), before)

    def test_send_still_works(self):
        self.page.fill("#text", "hello")
        self.page.click("#send")
        self.page.wait_for_timeout(100)
        self.assertEqual(self.sent, ["hello"])

    def open_session(self, name):
        self.page.go_back()
        self.page.wait_for_selector(".card:has-text('%s')" % name)
        self.page.evaluate("clearInterval(timer)")
        self.page.click(".card:has-text('%s')" % name)
        self.page.wait_for_timeout(100)
        self.page.evaluate("clearInterval(timer)")

    def test_each_session_keeps_its_own_draft(self):
        self.sessions = [SESSION, dict(SESSION, id="s2", name="second")]
        self.page.fill("#text", "a reply to the first")
        self.open_session("second")
        self.assertEqual(self.page.input_value("#text"), "")
        self.page.fill("#text", "a reply to the second")
        self.open_session("fixture")
        self.assertEqual(self.page.input_value("#text"), "a reply to the first")
        self.open_session("second")
        self.assertEqual(self.page.input_value("#text"), "a reply to the second")
        self.page.click("#send")
        self.page.wait_for_timeout(100)
        self.assertEqual(self.sent, ["a reply to the second"])
        self.assertEqual(self.sent_to, ["s2"])
        self.open_session("fixture")
        self.assertEqual(self.page.input_value("#text"), "a reply to the first")
        self.open_session("second")
        self.assertEqual(self.page.input_value("#text"), "")

    def test_drafts_survive_a_reload(self):
        self.page.fill("#text", "half a thought")
        self.page.reload()
        self.page.wait_for_selector(".card")
        self.page.evaluate("clearInterval(timer)")
        self.page.click(".card")
        self.page.wait_for_timeout(100)
        self.assertEqual(self.page.input_value("#text"), "half a thought")

    def test_refused_send_keeps_the_draft(self):
        self.send_error = "The session shows a dialog; answer it first"
        self.page.fill("#text", "a long reply")
        self.page.click("#send")
        self.page.wait_for_timeout(100)
        self.assertEqual(self.page.input_value("#text"), "a long reply")
        self.assertIn("answer it first", self.text("#messages"))
        self.open_session("fixture")
        self.assertEqual(self.page.input_value("#text"), "a long reply")

    def test_snoozed_cards_keep_their_state_colors(self):
        colors = self.page.evaluate("""() => {
          listSessions = ["waiting", "background-waiting", "busy"].map(
            (state) => ({ id: state, name: state, backend: "claude-code", account: "a",
                          state, changed: 0, snoozed: true }));
          renderSessions();
          return [...document.querySelectorAll('.card.snoozed')].map(
            (c) => getComputedStyle(c).borderLeftColor); }""")
        self.assertEqual(len(colors), 3)
        self.assertEqual(len(set(colors)), 3)

    def test_each_project_has_its_own_color_on_every_card(self):
        colors = self.page.evaluate("""() =>
          ["forethought", "agent", "forethought", "tangodb", undefined].map((project, i) => {
            const el = card({ id: "s" + i, name: "n" + i, project, backend: "b",
                              account: "a", state: i % 2 ? "busy" : "waiting" });
            document.body.append(el);
            const style = getComputedStyle(el.querySelector('.meta'));
            const muted = getComputedStyle(el.querySelector('.age')).color;
            return [style.color, style.fontWeight, style.color !== muted]; })""")
        self.assertEqual(colors[0], colors[2])
        self.assertEqual(len({c[0] for c in colors[:4]}), 3)
        for color in colors[:4]:
            self.assertEqual(color[1:], ["600", True])

    def test_cards_put_project_left_and_time_right(self):
        cards = self.page.evaluate("""() => {
          const now = Date.now() / 1000;
          show('list-view');
          listSessions = [["p:fix", "p", "a", 5], ["p:x:y", "p", "long ".repeat(40), 59 * 60 + 5],
                          ["p", "p", "bb", 864060], ["q:z", "q".repeat(90), "ccc", 365 * 86400 + 60],
                          ["r:w", "r", "d", null]].map(
            ([name, project, account, ago], i) => ({ id: "s" + i, name, project, account,
              backend: i % 2 ? "codex" : "claude-code", state: ["waiting", "background-waiting", "busy", "unknown"][i % 4],
              changed: now, prompted: ago && now - ago }));
          return listSessions.map((s) => {
            const el = card(s);
            $('list').append(el);
            const part = (c) => el.querySelector(c);
            const box = (c) => part(c).getBoundingClientRect();
            return { name: part('.name').textContent, project: part('.meta').textContent,
                     text: el.textContent, age: part('.age').textContent,
                     left: box('.meta').left, nameLeft: box('.name').left,
                     modelLeft: box('.model').left, modelRight: box('.model').right,
                     below: box('.model').top >= box('.name').bottom,
                     ageRight: box('.age').right, cardRight: el.getBoundingClientRect().right,
                     apart: box('.meta').right <= box('.age').left,
                     badge: !!part('.badge') }; }); }""")
        self.assertEqual([c["name"] for c in cards], ["fix", "x:y", "p", "q:z", "w"])
        self.assertEqual([c["age"] for c in cards], ["5s", "59m", "10d", "365d", ""])
        self.assertNotIn("bb", cards[2]["text"])
        self.assertEqual(cards[0]["project"], "p")
        for edge in ("modelLeft", "left", "ageRight"):
            self.assertEqual(len({c[edge] for c in cards}), 1, edge)
        for c in cards:
            self.assertTrue(c["apart"])
            self.assertTrue(c["below"])
            self.assertEqual(c["modelLeft"], c["nameLeft"])
            self.assertLess(c["modelRight"], c["left"])
            self.assertFalse(c["badge"])
            self.assertLess(c["ageRight"], c["cardRight"])

    def test_cards_show_the_effort_as_bars(self):
        stacks = self.page.evaluate("""() => {
          show('list-view');
          return ["low", "medium", "high", "xhigh", "max", "ultra", "minimal", "", "odd"].map((effort) => {
            const el = card({ ...listSessions[0], project: "p", effort });
            $('list').append(el);
            const box = (c) => el.querySelector(c).getBoundingClientRect();
            const bars = [...el.querySelectorAll('.effort i')].map((b) => ({
              lit: b.classList.contains('lit'), left: b.getBoundingClientRect().left, width: b.getBoundingClientRect().width,
              top: b.getBoundingClientRect().top }));
            return { effort, bars, label: el.querySelector('.effort').getAttribute('aria-label'),
                     between: box('.model').right < box('.effort').left &&
                              box('.effort').right < box('.meta').left,
                     project: box('.meta').left }; }); }""")
        lit = {s["effort"]: [b["lit"] for b in s["bars"]] for s in stacks}
        for effort, count in (("low", 1), ("medium", 2), ("high", 3), ("xhigh", 4),
                              ("max", 5), ("ultra", 5), ("minimal", 0)):
            self.assertEqual(lit[effort], [True] * count + [False] * (5 - count), effort)
        self.assertEqual((lit[""], lit["odd"]), ([], []))
        self.assertEqual(stacks[0]["label"], "Effort: low")
        bars = stacks[0]["bars"]
        for lower, upper in zip(bars, bars[1:]):
            self.assertGreater(upper["width"], lower["width"])
            self.assertLess(upper["top"], lower["top"])
            self.assertEqual(upper["left"], lower["left"])
        self.assertTrue(all(s["between"] for s in stacks))
        self.assertEqual(len({s["project"] for s in stacks}), 1)

    def test_cards_color_the_effort_and_mark_fast_mode(self):
        cards = self.page.evaluate("""() => {
          show('list-view');
          return [true, false, null].map((fast) => {
            const el = card({ ...listSessions[0], project: "p", effort: "max", fast });
            $('list').append(el);
            const mark = el.querySelector('.fast'), box = mark.getBoundingClientRect();
            return { label: mark.getAttribute('aria-label'), drawn: !!mark.querySelector('svg'),
                     color: getComputedStyle(mark).color, width: box.width,
                     between: el.querySelector('.effort').getBoundingClientRect().right < box.left &&
                              box.right < el.querySelector('.meta').getBoundingClientRect().left,
                     bars: [...el.querySelectorAll('.effort i')].map(
                       (b) => getComputedStyle(b).backgroundColor) }; }); }""")
        on, off, unknown = cards
        self.assertEqual([c["label"] for c in cards], ["Fast mode on", "Fast mode off", None])
        self.assertEqual([c["drawn"] for c in cards], [True, True, False])
        self.assertNotEqual(on["color"], off["color"])
        self.assertEqual(len(set(on["bars"])), 5)
        self.assertEqual(len({c["width"] for c in cards}), 1)
        self.assertTrue(all(c["between"] for c in cards))

    def test_open_session_is_headed_by_its_summary(self):
        head = """() => ({ html: $('session-title').innerHTML.replace(
            /<span class="opens">.*?<\\/span>/, ''),
          className: $('session-head').className, status: $('session-status').textContent,
          line: getComputedStyle($('session-head')).borderBottomColor })"""
        session = {"name": "p:fix", "project": "p", "account": "b", "effort": "high",
                   "fast": True, "changed": 0}
        for state in ("waiting", "background-waiting", "busy", "unknown"):
            self.poll(dict(output(state=state), **session))
            shown = self.page.evaluate(head)
            listed = self.page.evaluate(
                """(s) => { const el = card(s); document.body.append(el);
                  const line = getComputedStyle(el).borderLeftColor; el.remove();
                  return { html: el.innerHTML, line,
                           className: el.className.replace('card ', '') }; }""",
                dict(SESSION, state=state, **session))
            self.assertEqual(shown, dict(listed, status=""))
            self.assertIn(state, shown["className"])
        self.assertEqual(self.text("#session-title .name"), "fix")
        self.assertEqual(self.page.evaluate("document.querySelectorAll('.badge').length"), 0)
        self.page.click("#exit")
        self.assertEqual(self.text("#exit-note"), "p:fix")

    def test_unreachable_session_says_so_and_recovers(self):
        self.poll(output(state="busy"))
        self.page.evaluate("() => { api = ((real) => (path) => path.includes('/api/output')"
                           " && window.down ? Promise.reject(new Error('gone')) : real(path))(api); }")
        self.page.evaluate("window.down = true")
        self.poll()
        self.assertEqual(self.text("#session-status"), "Offline")
        self.assertNotIn("busy", self.page.evaluate("$('session-head').className"))
        self.assertEqual(self.text("#session-title .name"), "fixture")
        self.page.evaluate("window.down = false")
        self.poll()
        self.assertEqual(self.text("#session-status"), "")
        self.assertIn("busy", self.page.evaluate("$('session-head').className"))

    def test_names_have_the_whole_first_row(self):
        card = self.page.evaluate("""() => {
          const box = (el) => el.getBoundingClientRect();
          show('list-view');
          const c = document.querySelector('.card');
          return { name: box(c.querySelector('.name')),
                   age: box(c.querySelector('.age')), card: box(c) }; }""")
        self.assertGreaterEqual(card["age"]["top"], card["name"]["bottom"])
        self.assertGreater(card["name"]["width"], card["card"]["width"] * 0.8)

    def test_no_glyph_a_phone_font_lacks(self):
        page = self.page.evaluate("document.getElementById('session-view').textContent"
                                  " + MORE_KEYS.flat(2).join() + CARD_KEYS.flat().join()")
        for glyph in "⏵⏸⇧⋯":
            self.assertNotIn(glyph, page)

    def test_session_without_a_transcript_keeps_the_whole_screen(self):
        self.page.go_back()
        self.history = {"available": False}
        self.output = dict(SESSION, output="whole screen ⏵ here " + "wide " * 40)
        self.page.wait_for_selector(".card")
        self.page.click(".card")
        self.page.wait_for_function("document.getElementById('live').textContent.includes('whole')")
        self.page.evaluate("clearInterval(timer)")
        self.assertTrue(self.visible("#live"))
        self.assertIn("> here", self.text("#live"))
        self.assertEqual(self.page.evaluate("""() => {
          const o = document.getElementById('output');
          return [getComputedStyle(document.getElementById('live')).whiteSpace,
                  o.scrollWidth <= o.clientWidth,
                  !!document.getElementById('wrap')]; }"""), ["pre-wrap", True, False])
        self.assertFalse(self.visible("#card"))
        self.assertTrue(self.visible("#status"))
        self.assertEqual(self.page.evaluate("document.querySelectorAll('.msg').length"), 0)
        self.assertTrue(self.visible("#more"))
        self.assertIn("^C", self.labels("#more"))
        self.page.click("#more-toggle")
        self.assertFalse(self.visible("#more"))
        self.poll()
        self.assertFalse(self.visible("#more"))

    def test_lost_transcript_is_said_over_the_screen(self):
        self.page.go_back()
        self.history = {"available": False, "pending": False,
                        "lost": "Emacs lost this session's transcript."}
        self.output = dict(SESSION, output="whole screen here")
        self.page.wait_for_selector(".card")
        self.page.click(".card")
        self.page.wait_for_function("document.getElementById('live').textContent.includes('whole')")
        self.page.evaluate("clearInterval(timer)")
        self.assertTrue(self.visible("#live"))
        self.assertTrue(self.visible("#history-bar"))
        self.assertIn("lost this session's transcript", self.text("#history-note"))
        self.assertNotIn("fresh", self.page.evaluate("document.getElementById('session-view').className"))

if __name__ == "__main__":
    unittest.main()

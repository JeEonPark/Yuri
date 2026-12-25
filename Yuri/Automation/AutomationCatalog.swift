import Foundation

/// What Yuri offers Claude Code (and other MCP clients): the tools, their input schemas and
/// the guidance shown to the model. Shared by the bridge (`Yuri --mcp`, which answers
/// `initialize` and `tools/list` itself so Yuri needn't be running) and by Yuri's server.
enum AutomationCatalog {
    static let serverName = "claude-in-yuri"

    /// Where Yuri listens for the bridge. A Unix socket in Yuri's own folder: only this user
    /// can reach it, and nothing listens on the network.
    nonisolated static var socketPath: String {
        AppPaths.support.appending(path: "automation.sock").path
    }

    static let turnedOffMessage = "Claude is turned off in Yuri. Ask the user to turn it on in Yuri's Settings (⌘,) → Claude, then try again."

    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    static let instructions = """
        Yuri is the user's own web browser (WebKit, on this Mac). These tools let you see and \
        operate it while the user watches: the tab you work in gets an orange outline and a cursor \
        that shows where you act, and the user can press Stop at any time.

        - You see only tabs the user shared with you (the ✦ next to a tab in Yuri's sidebar) and \
        tabs you opened; other tabs are private. Start with tabs_context. Tools without tabId act \
        on the tab the user is looking at, if it's shared; the tab you act on is brought into view.
        - You may open as many tabs of your own as you need: tabs_create, or navigate without tabId \
        (which opens a new tab when the user's tab isn't shared with you). Your tabs are shared with \
        you automatically. For a new task, use your own tab rather than the user's page.
        - Yuri has profiles (e.g. Personal and Work): separate identities, each with its own \
        sign-ins, cookies, tabs and bookmarks. The same site can be signed in to different accounts, \
        or signed out, in each. Pick the profile the task belongs to and pass it to tabs_create \
        (work tools in the work profile, private things in the personal one), whatever profile the \
        user happens to be looking at. tabs_context lists the profiles and the sites kept in each. \
        A sign-in page where you expected the user's account often means the wrong profile: try the \
        other one before asking the user to sign in. If it's unclear whose account is meant and it \
        matters, ask.
        - Sites the user keeps (internal tools, attendance, dashboards) are in their bookmarks: call \
        bookmarks (with a query) and open the URL with tabs_create, in the profile it's listed under.
        - Look before you act: computer(action: "screenshot"), or read_page / find to get element \
        refs (ref_12). Prefer refs over coordinates when you have them. Coordinates are pixels of \
        the latest screenshot.
        - type inserts text into the focused field (click the field first). Use key for Enter, Tab, \
        Escape, arrows and shortcuts; this is macOS, so shortcuts use cmd (cmd+a, cmd+c).
        - Files on this Mac (file: addresses) are never open to you here, even in a shared tab.
        - These are the user's real, signed-in sessions. Ask before buying anything, sending \
        messages or email, posting, deleting data or accepting terms on their behalf.
        - While the user types a password, a card number or a code in a tab, every tool is refused in \
        that tab. It ends by itself: wait a little and make the same call again, or work in another \
        tab meanwhile. Leave passwords to the user: open the sign-in page, ask them to sign in, and \
        go on when it works again.
        - If a tool says the user pressed Stop, stop at once and wait for their next instruction.
        """

    private static let tabID: [String: Any] = [
        "type": "integer",
        "description": "Tab to act on, from tabs_context. Defaults to the tab the user is looking at.",
    ]

    private static func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return schema
    }

    private static func tool(_ name: String, _ description: String, _ inputSchema: [String: Any], readOnly: Bool = false) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": inputSchema,
            "annotations": ["readOnlyHint": readOnly, "openWorldHint": true],
        ]
    }

    static let tools: [[String: Any]] = [
        tool("tabs_context", """
            List the user's profiles (separate sign-ins, with the sites kept in each) and the tabs you \
            can use in them (those the user shared with you and those you opened): each tab's id, \
            title and URL, which profile and tab the user is looking at, and where you've been working. \
            Call this first.
            """, schema([:]), readOnly: true),

        tool("bookmarks", """
            The user's favorites and bookmarks, by profile and folder, with URLs: the sites they keep \
            (internal tools, attendance, dashboards…). Look here when the user names a site they use. \
            query keeps only those whose title, URL or folder has all its words.
            """, schema([
                "query": ["type": "string", "description": "Words to look for (any language), e.g. \"attendance\" or \"근태\"."],
            ]), readOnly: true),

        tool("tabs_create", """
            Open a new tab in a profile and show it. With url, loads it and waits for the page. Pass \
            the profile the task belongs to: sign-ins differ between profiles. Use your own tab for a new task so the user's page stays where it is.
            """, schema([
                "url": ["type": "string", "description": "Page to open (a URL, or words to search for)."],
                "profile": ["type": "string", "description": "Profile to open it in, by name (see tabs_context). Without it: the profile that keeps this site in its bookmarks, else the one you've been working in, else the one the user is looking at."],
            ])),

        tool("tabs_close", "Close a tab.", schema(["tabId": tabID], required: ["tabId"])),

        tool("navigate", """
            Load a URL in a tab and wait for the page, or go "back", "forward" or "reload".
            """, schema([
                "url": ["type": "string", "description": "A URL (https:// is added if missing), words to search for, or back / forward / reload."],
                "tabId": tabID,
            ], required: ["url"])),

        tool("computer", """
            See and use the page with the mouse and keyboard, like a person. Events are real (the \
            page can't tell them from the user's).
            - screenshot: an image of the visible page. Coordinates in other actions are pixels of this image.
            - left_click / right_click / double_click / triple_click / hover: at coordinate, or on ref (from read_page or find). modifiers: e.g. "cmd" or "shift".
            - type: insert text into the focused element ("\\n" presses Enter).
            - key: press keys, e.g. "Enter", "Tab", "Escape", "Backspace", "ArrowDown", "cmd+a", "shift+Tab". Several keys separated by spaces are pressed in turn.
            - scroll: scroll_direction up/down/left/right by scroll_amount (default 3) at coordinate (default: page center). Returns a screenshot.
            - scroll_to: scroll ref into view.
            - left_click_drag: drag from start_coordinate to coordinate.
            - zoom: a sharper image of region [x0, y0, x1, y1].
            - wait: wait duration seconds (at most 10).
            """, schema([
                "action": ["type": "string", "enum": [
                    "screenshot", "left_click", "right_click", "double_click", "triple_click", "hover",
                    "type", "key", "scroll", "scroll_to", "left_click_drag", "zoom", "wait",
                ]],
                "coordinate": ["type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2, "description": "[x, y] in screenshot pixels."],
                "start_coordinate": ["type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2, "description": "Drag start [x, y]."],
                "ref": ["type": "string", "description": "Element ref from read_page or find, e.g. ref_12. Used instead of coordinate."],
                "text": ["type": "string", "description": "Text for type; keys for key."],
                "modifiers": ["type": "string", "description": "Keys held during a click: cmd, shift, option, ctrl, joined with +."],
                "scroll_direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                "scroll_amount": ["type": "integer", "description": "Scroll steps (about 100 pixels each). Default 3."],
                "region": ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4, "description": "[x0, y0, x1, y1] for zoom."],
                "duration": ["type": "number", "description": "Seconds for wait."],
                "tabId": tabID,
            ], required: ["action"])),

        tool("read_page", """
            The page as an accessibility tree: roles, names, values and a ref for each element you \
            can act on, with its position in screenshot pixels (or "offscreen"). filter "interactive" \
            lists only things you can click or type in. ref_id shows one element's subtree.
            """, schema([
                "filter": ["type": "string", "enum": ["all", "interactive"], "description": "Default all."],
                "ref_id": ["type": "string", "description": "Only this element and what's inside it."],
                "depth": ["type": "integer", "description": "How deep to go. Default 30."],
                "max_chars": ["type": "integer", "description": "Longest answer. Default 30000."],
                "tabId": tabID,
            ]), readOnly: true),

        tool("find", """
            Find elements by what they are or say, e.g. "search box", "Sign in button", "price". \
            Returns the best matches with refs and positions. Uses the words in the query, so name \
            visible text, labels or roles.
            """, schema([
                "query": ["type": "string"],
                "tabId": tabID,
            ], required: ["query"]), readOnly: true),

        tool("form_input", """
            Set a form field by ref: text fields and text areas (text), selects (option text or \
            value), checkboxes and radio buttons (true/false). Fires the page's input and change events.
            """, schema([
                "ref": ["type": "string"],
                "value": ["description": "Text, option, or true/false.", "anyOf": [["type": "string"], ["type": "boolean"], ["type": "number"]]],
                "tabId": tabID,
            ], required: ["ref", "value"])),

        tool("get_page_text", """
            The page's text, main content first (article or main element when there is one). Best \
            for reading articles, results and documents.
            """, schema([
                "max_chars": ["type": "integer", "description": "Longest answer. Default 30000."],
                "tabId": tabID,
            ]), readOnly: true),

        tool("javascript_tool", """
            Run JavaScript in the page (its own context: page variables are visible) and return the \
            value of the last expression. await works. Don't use return at the top level.
            """, schema([
                "text": ["type": "string", "description": "The code."],
                "tabId": tabID,
            ], required: ["text"])),

        tool("read_console_messages", """
            Console messages and uncaught errors the page logged, oldest first.
            """, schema([
                "pattern": ["type": "string", "description": "Only messages matching this regular expression."],
                "limit": ["type": "integer", "description": "At most this many (the latest). Default 100."],
                "clear": ["type": "boolean", "description": "Forget the messages after reading."],
                "tabId": tabID,
            ]), readOnly: true),

        tool("read_network_requests", """
            Requests the page made since you started working in the tab: method, URL, type, status \
            and time.
            """, schema([
                "url_pattern": ["type": "string", "description": "Only URLs containing this text."],
                "limit": ["type": "integer", "description": "At most this many (the latest). Default 100."],
                "clear": ["type": "boolean", "description": "Forget the requests after reading."],
                "tabId": tabID,
            ]), readOnly: true),

        tool("resize_window", "Resize the window showing the tab (in points).", schema([
            "width": ["type": "integer"],
            "height": ["type": "integer"],
            "tabId": tabID,
        ], required: ["width", "height"])),

        tool("file_upload", """
            Choose files for a file input: clicks the element (ref or coordinate) and answers the \
            file chooser it opens with these files, without showing it.
            """, schema([
                "paths": ["type": "array", "items": ["type": "string"], "description": "Absolute paths of files on this Mac."],
                "ref": ["type": "string"],
                "coordinate": ["type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2],
                "tabId": tabID,
            ], required: ["paths"])),

        tool("handle_dialog", """
            Answer the page's alert, confirm or prompt dialog. Tools tell you when one is open.
            """, schema([
                "action": ["type": "string", "enum": ["accept", "dismiss"]],
                "text": ["type": "string", "description": "What to type into a prompt before accepting."],
                "tabId": tabID,
            ], required: ["action"])),
    ]
}

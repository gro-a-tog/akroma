//! What the demo account holds: its people, its rooms and the words in
//! them. Everything here is invented, and `example.org` is the domain
//! RFC 2606 keeps for examples.

const Room = @import("../Room.zig");
const Trust = @import("../Trust.zig");
const Pack = @import("../Pack.zig");

/// The one account the demo signs in.
pub const account = struct {
    pub const homeserver = "https://example.org";
    pub const server_name = "example.org";
    pub const user = "demo";
    pub const password = "demo";
    pub const user_id = "@demo:example.org";
    pub const display_name = "Demo User";
    pub const device_id = "DEMODEVICE";
};

/// The addresses of the files in the demo's media repository.
pub const media = struct {
    pub const cat = "mxc://example.org/cat";
    pub const black_cat = "mxc://example.org/black_cat";
    pub const gray_cat = "mxc://example.org/gray_cat";
    pub const ridge = "mxc://example.org/ridge";
    pub const ginger_sticker = "mxc://example.org/ginger_sticker";
    pub const white_sticker = "mxc://example.org/white_sticker";
    pub const brown_sticker = "mxc://example.org/brown_sticker";
    pub const blue_sticker = "mxc://example.org/blue_sticker";
    pub const midnight_sticker = "mxc://example.org/midnight_sticker";
};

/// The image packs of the room "Random", which the account uses in every
/// room: one of emoticons that go as stickers too, and one of stickers
/// alone.
pub const packs = [_]Pack{
    .{
        .place = .{ .room_id = "!random:example.org" },
        .name = "Cats",
        .images = &.{
            .{ .shortcode = "cat", .source = media.cat, .body = "a ginger cat" },
            .{ .shortcode = "cat_black", .source = media.black_cat, .body = "a black cat" },
            .{ .shortcode = "cat_gray", .source = media.gray_cat, .body = "a gray cat" },
        },
    },
    .{ .place = .{ .room_id = "!random:example.org", .state_key = "big" }, .name = "Big cats", .images = &big_cats },
};

pub const big_cats = [_]Pack.Image{
    bigCat("ginger", media.ginger_sticker, "a big ginger cat"),
    bigCat("white", media.white_sticker, "a big white cat"),
    bigCat("brown", media.brown_sticker, "a big brown cat"),
    bigCat("blue", media.blue_sticker, "a big blue cat"),
    bigCat("midnight", media.midnight_sticker, "a big cat at midnight"),
};

fn bigCat(shortcode: []const u8, source: []const u8, body: []const u8) Pack.Image {
    return .{ .shortcode = shortcode, .source = source, .body = body, .usages = .initOne(.sticker), .info = "{\"w\":160,\"h\":160,\"mimetype\":\"image/png\"}", .width = 160, .height = 160 };
}

pub const Person = struct {
    user_id: []const u8,
    name: []const u8,
    /// Whether the person has a picture of their own.
    has_picture: bool = false,
};

/// Everyone the demo account meets. The first is the account itself.
pub const people = [_]Person{
    .{ .user_id = account.user_id, .name = account.display_name },
    .{ .user_id = "@ines:example.org", .name = "Ines Duarte", .has_picture = true },
    .{ .user_id = "@kenji:example.org", .name = "佐藤 健二" },
    .{ .user_id = "@lin:example.org", .name = "林伟" },
    .{ .user_id = "@maya:example.org", .name = "Maya Okafor", .has_picture = true },
    .{ .user_id = "@tomas:example.org", .name = "Tomáš Novák" },
    .{ .user_id = "@aiko:example.org", .name = "森 愛子" },
    .{ .user_id = "@sam:example.org", .name = "Sam Rivera" },
    .{ .user_id = "@priya:example.org", .name = "Priya Nair", .has_picture = true },
    .{ .user_id = "@olli:example.org", .name = "Olli Virtanen" },
    .{ .user_id = "@noor:example.org", .name = "Noor Haddad" },
    .{ .user_id = "@ben:example.org", .name = "Ben Carter" },
};

/// A message of a room's recent past: who wrote it, by its place in
/// `people`, how many minutes before the sign-in, and what it says.
pub const Line = struct {
    who: u8,
    minutes_ago: u32,
    text: []const u8 = "",
    /// The HTML of its `formatted_body`, as Element writes the Markdown
    /// of `text`, or null for text that shows as it is.
    html: ?[]const u8 = null,
    /// A BCP 47 tag for the forms of Han.
    language: ?[]const u8 = null,
    /// A picture, by its place in the source's landscapes.
    picture: ?u8 = null,
    /// A sticker, whose words are the image's.
    sticker: ?Pack.Image = null,
    /// The line it replies to, counted back from this one.
    replies_back: ?u8 = null,
    is_edited: bool = false,
    reactions: []const Reacted = &.{},
    /// Why the device cannot read it, for an encrypted message it cannot.
    unreadable: ?Room.Content.Unreadable = null,
    /// How far the device that sent it is trusted, for an encrypted
    /// message, as the homeserver source reads it from matrix-sdk.
    sender_trust: ?Trust.SenderTrust = null,
};

pub const Reacted = struct { key: []const u8, who: []const u8 };

pub const RoomSpec = struct {
    id: []const u8,
    name: []const u8,
    topic: ?[]const u8 = null,
    is_direct: bool = false,
    is_encrypted: bool = false,
    /// The members, by their places in `people`. The account is always one.
    members: []const u8,
    /// Who of `members` may act, and how far: 100 or 50.
    admins: []const u8 = &.{},
    moderators: []const u8 = &.{},
    /// How many older messages paging back brings, before `lines`.
    history: u32 = 0,
    /// The language of what the history says, for its phrases.
    history_phrases: Phrases = .english,
    lines: []const Line = &.{},
    unread: u32 = 0,
    highlights: u32 = 0,
    /// The image packs of the room's state.
    packs: []const Pack = &.{},
    /// The member who invited the account, for an invite.
    inviter: ?u8 = null,
    /// A picture for the room, by its place in the source's landscapes.
    avatar: ?u8 = null,
};

pub const Phrases = enum { english, japanese, chinese };

/// What the people of the long histories say, in turn.
pub const phrases = struct {
    pub const english = [_][]const u8{
        "Morning! Did the nightly build pass?",
        "It did, after the second try.",
        "The first one ran out of disk halfway through linking the tests, which is the third time this week.",
        "Ok.",
        "I moved the caches to the big drive and set the guard to clean up after every landing.",
        "Nice. How long does a cold build take now?",
        "About two minutes for the tests, six for the benchmark in release mode.",
        "Lunch?",
        "Give me ten minutes, I am halfway through a list whose rows are all of different heights.",
        "Has anyone tried the new allocator interface on master yet?",
        "Yes, and the diff was mostly deletions, which is how you know it is right.",
        "🎉",
        "Reading https://ziglang.org/documentation/master/ again before I touch the build script.",
        "The word of the day is Donaudampfschifffahrtsgesellschaftskapitän, which a narrow window has to break somewhere.",
        "Who broke the formatter? Every comment now ends with two spaces.",
        "Not me, but I can bisect it after the meeting.",
        "Pushed a fix, let me know if it still happens 👍",
        "The release notes are in the shared folder, please read the section on build options.",
        "I'll be away tomorrow, the train strike again 🚆",
        "Can someone review the timeline patch? It is small, I promise.",
    };
    pub const japanese = [_][]const u8{
        "おはようございます！今日の勉強会は何時からですか？",
        "十九時からです。場所はいつもの会議室です。",
        "了解しました。資料を準備しておきます 📄",
        "新しいコンパイラで試したら、ビルドがかなり速くなりました。",
        "それはすごい！詳しく教えてください。",
        "東京は今日とても寒いですね ❄️",
    };
    pub const chinese = [_][]const u8{
        "大家好！今天的会议改到下午三点。",
        "收到，谢谢通知。",
        "我把文档更新了，请大家看一下 📚",
        "这个问题我昨天也遇到了，重启之后就好了。",
        "周末有人一起去爬山吗？⛰️",
        "我觉得这个设计很漂亮，颜色也很舒服。",
    };
};

/// The rooms of the account: groups, direct chats and invites. The first
/// holds a history long enough that paging back and the virtual list are
/// exercised.
pub const rooms = [_]RoomSpec{
    .{
        .id = "!zig:example.org",
        .name = "Zig Club",
        .topic = "Building things in Zig, on master. Be kind, share benchmarks.",
        .is_encrypted = true,
        .members = &.{ 0, 1, 2, 3, 4, 5, 7, 8, 9, 11 },
        .admins = &.{4},
        .moderators = &.{1},
        .history = 1500,
        .unread = 3,
        .highlights = 1,
        .lines = &.{
            .{ .who = 4, .minutes_ago = 1500, .text = "Yesterday's notes: the allocator rework landed, and the tests are green on every target." },
            .{ .who = 1, .minutes_ago = 1490, .text = "Thanks for writing these up!", .reactions = &.{.{ .key = "❤️", .who = "@maya:example.org" }} },
            .{ .who = 5, .minutes_ago = 95, .text = "Has anyone measured the new text cache? Mine draws a frame of the long chat in about a third of the time it took last week." },
            .{ .who = 2, .minutes_ago = 93, .text = "日本語のテキストも速くなりました。漢字の字形も正しいです 👍", .language = "ja" },
            .{ .who = 3, .minutes_ago = 92, .text = "中文也没问题，字形是简体的。", .language = "zh-Hans" },
            .{ .who = 8, .minutes_ago = 60, .text = "Here is the view from the office this morning.", .picture = 0 },
            .{ .who = 8, .minutes_ago = 60, .text = "Sorry, wrong room 😅", .reactions = &.{ .{ .key = "😂", .who = "@sam:example.org" }, .{ .key = "😂", .who = "@ines:example.org" }, .{ .key = "🌄", .who = "@kenji:example.org" } } },
            .{ .who = 0, .minutes_ago = 30, .text = "Beautiful, keep posting those!" },
            .{ .who = 7, .minutes_ago = 12, .text = "@demo, could you look at the timeline patch when you have a minute? https://example.org/patches/412", .is_edited = true },
            .{ .who = 9, .minutes_ago = 4, .text = "It keeps its place while older messages load above, which is the part I was worried about.", .replies_back = 1 },
            .{ .who = 1, .minutes_ago = 2, .text = "Merging after lunch unless someone objects." },
        },
    },
    .{
        .id = "!meniscus:example.org",
        .name = "Meniscus design",
        .topic = "Glass, paper, droplets and frost.",
        .members = &.{ 0, 1, 4, 8, 10 },
        .admins = &.{1},
        .avatar = 1,
        .unread = 1,
        .lines = &.{
            .{ .who = 1, .minutes_ago = 300, .text = "The attention rule decides the material: rarely looked at is glass, worked in is paper." },
            .{ .who = 10, .minutes_ago = 290, .text = "And the one thing to do is a droplet. One per view, two at most." },
            .{ .who = 4, .minutes_ago = 200, .text = "New wallpaper study for the glass tests.", .picture = 1 },
            .{ .who = 0, .minutes_ago = 190, .text = "Lovely. The frost reads well over it." },
            .{ .who = 8, .minutes_ago = 20, .text = "Should the dark theme keep the droplets light? The document says they likely do." },
        },
    },
    .{
        .id = "!tokyo:example.org",
        .name = "東京 Meetup",
        .topic = "毎月の勉強会 · monthly study group",
        .members = &.{ 0, 2, 6, 9 },
        .admins = &.{2},
        .history = 60,
        .history_phrases = .japanese,
        .unread = 2,
        .lines = &.{
            .{ .who = 6, .minutes_ago = 700, .text = "来月のテーマは「型安全なUI」です。", .language = "ja" },
            .{ .who = 2, .minutes_ago = 650, .text = "いいですね！発表したい人はいますか？", .language = "ja" },
            .{ .who = 9, .minutes_ago = 640, .text = "I can present in English if that is fine 🙋" },
            .{ .who = 6, .minutes_ago = 8, .text = "もちろんです。楽しみにしています！", .language = "ja" },
        },
    },
    .{
        .id = "!chinese:example.org",
        .name = "中文交流",
        .topic = "用中文聊天",
        .members = &.{ 0, 3, 5, 11 },
        .history = 40,
        .history_phrases = .chinese,
        .lines = &.{
            .{ .who = 3, .minutes_ago = 2000, .text = "欢迎大家！请先自我介绍一下。", .language = "zh-Hans" },
            .{ .who = 5, .minutes_ago = 1990, .text = "大家好，我是 Tomáš，正在学中文 😊", .language = "zh-Hans" },
            .{ .who = 3, .minutes_ago = 1985, .text = "你的中文很好！", .language = "zh-Hans", .replies_back = 1 },
        },
    },
    .{
        .id = "!ines:example.org",
        .name = "Ines Duarte",
        .is_direct = true,
        .is_encrypted = true,
        .members = &.{ 0, 1 },
        .unread = 2,
        .highlights = 2,
        // The demo account signed in on a new device, which read the
        // first three from the key backup.
        .lines = &.{
            .{ .who = 0, .minutes_ago = 400, .text = "Are we still on for Friday?", .sender_trust = .unknown_device },
            .{ .who = 1, .minutes_ago = 6, .text = "Yes! I booked the table for seven.", .sender_trust = .unknown_device },
            .{ .who = 1, .minutes_ago = 5, .text = "Bring the sketches if you have them ✏️", .sender_trust = .unknown_device },
        },
    },
    .{
        .id = "!kenji:example.org",
        .name = "佐藤 健二",
        .is_direct = true,
        .is_encrypted = true,
        .members = &.{ 0, 2 },
        .lines = &.{
            .{ .who = 2, .minutes_ago = 3000, .text = "資料ありがとうございました！", .language = "ja" },
            .{ .who = 0, .minutes_ago = 2990, .text = "どういたしまして 🙂" },
        },
    },
    .{
        .id = "!lin:example.org",
        .name = "林伟",
        .is_direct = true,
        .members = &.{ 0, 3 },
        .lines = &.{
            .{ .who = 3, .minutes_ago = 5000, .text = "明天见！", .language = "zh-Hans" },
        },
    },
    .{
        .id = "!party:example.org",
        .name = "Emoji party 🎉",
        .topic = "Only emoji. Mostly.",
        .members = &.{ 0, 4, 7, 8, 11 },
        .unread = 5,
        .lines = &.{
            .{ .who = 4, .minutes_ago = 50, .text = "🎉🎉🎉" },
            .{ .who = 7, .minutes_ago = 49, .text = "🥳 🎂 🍰 🎈" },
            .{ .who = 11, .minutes_ago = 48, .text = "👩‍💻👨‍💻 🧑🏽‍🚀 🏳️‍🌈 ❤️‍🔥" },
            .{ .who = 8, .minutes_ago = 47, .text = "🐙🦀🦎🐝", .reactions = &.{ .{ .key = "🐙", .who = "@maya:example.org" }, .{ .key = "🦎", .who = "@sam:example.org" } } },
        },
    },
    .{ .id = "!audio:example.org", .name = "Linux Audio", .topic = "PipeWire, JACK and friends", .members = &.{ 0, 5, 9, 11 }, .lines = &.{.{ .who = 9, .minutes_ago = 900, .text = "The new quantum setting fixed my crackles." }} },
    .{
        .id = "!wayland:example.org",
        .name = "Wayland dev",
        .members = &.{ 0, 1, 5, 9 },
        .unread = 12,
        // Its cat shares its shortcode with one of the account's.
        .packs = &.{.{ .place = .{ .room_id = "!wayland:example.org" }, .name = "Wayland dev", .images = &.{
            .{ .shortcode = "cat", .source = media.gray_cat, .body = "the compositor's cat" },
            .{ .shortcode = "mountains", .source = media.ridge },
        } }},
        // Messages formatted as Element sends them: the Markdown as the
        // body, and its HTML.
        .lines = &.{
            .{ .who = 9, .minutes_ago = 58, .text = "How do I see which globals a compositor offers?" },
            .{
                .who = 5,
                .minutes_ago = 55,
                .text = "Run this:\n```sh\nwayland-info | grep interface\nWAYLAND_DEBUG=1 ./client 2>&1 | grep -c bind\n```\nand look for `wp_linux_drm_syncobj_manager_v1`.",
                .html = "<p>Run this:</p>\n<pre><code class=\"language-sh\">wayland-info | grep interface\nWAYLAND_DEBUG=1 ./client 2&gt;&amp;1 | grep -c bind\n</code></pre>\n<p>and look for <code>wp_linux_drm_syncobj_manager_v1</code>.</p>\n",
            },
            .{
                .who = 1,
                .minutes_ago = 50,
                .text = "> a buffer with no acquire point is a protocol error\n\nSo the first frames have to come from the GPU.",
                .html = "<blockquote>\n<p>a buffer with no acquire point is a protocol error</p>\n</blockquote>\n<p>So the first frames have to come from the GPU.</p>\n",
            },
            .{
                .who = 9,
                .minutes_ago = 45,
                .text = "### What changed\n1. **Explicit sync** by default\n2. _Fractional scale_ on every output\n3. ~~The old blur~~ Background effects\n\nNotes on [the Wayland site](https://wayland.freedesktop.org/), and the release date is next week.",
                .html = "<h3>What changed</h3>\n<ol>\n<li><strong>Explicit sync</strong> by default</li>\n<li><em>Fractional scale</em> on every output</li>\n<li><del>The old blur</del> Background effects</li>\n</ol>\n<p>Notes on <a href=\"https://wayland.freedesktop.org/\">the Wayland site</a>, and the release date is <span data-mx-spoiler>next week</span>.</p>\n",
            },
            .{
                .who = 1,
                .minutes_ago = 42,
                .text = "CI: 142 passed, 1 failed, 2 skipped",
                .html = "CI: <span data-mx-color=\"#2ea043\">142 passed</span>, <span data-mx-color=\"#8b0000\">1 failed</span>, <span data-mx-bg-color=\"#ffd54f\">2 skipped</span>",
            },
            .{
                .who = 9,
                .minutes_ago = 41,
                .text = "One failed :cat_stare: but the blur looks right now:\nthe ridge at noon",
                .html = "One failed <img data-mx-emoticon src=\"" ++ media.cat ++ "\" alt=\":cat_stare:\" title=\":cat_stare:\" height=\"32\" /> but the blur looks right now:<br /><img src=\"" ++ media.ridge ++ "\" alt=\"the ridge at noon\" width=\"180\" height=\"120\" />",
            },
            .{
                .who = 5,
                .minutes_ago = 40,
                .text = ":cat_stare: :cat_stare: 🎉",
                .html = "<img data-mx-emoticon src=\"" ++ media.cat ++ "\" alt=\":cat_stare:\" title=\":cat_stare:\" height=\"32\" /> <img data-mx-emoticon src=\"" ++ media.cat ++ "\" alt=\":cat_stare:\" title=\":cat_stare:\" height=\"32\" /> 🎉",
            },
            .{ .who = 1, .minutes_ago = 40, .sticker = big_cats[0], .replies_back = 1 },
            .{ .who = 5, .minutes_ago = 39, .text = "Background effects landed in the staging protocols." },
        },
    },
    .{ .id = "!fonts:example.org", .name = "Fonts & Type", .topic = "Shaping, hinting, and the forms of Han", .members = &.{ 0, 2, 3, 6 }, .lines = &.{.{ .who = 6, .minutes_ago = 3000, .text = "直 looks different in Japanese and in Chinese, and both are right.", .language = "ja" }} },
    .{ .id = "!coffee:example.org", .name = "Coffee", .members = &.{ 0, 1, 7, 10 }, .lines = &.{.{ .who = 10, .minutes_ago = 120, .text = "Who finished the beans and left the bag? ☕" }} },
    .{ .id = "!hiking:example.org", .name = "Hiking", .members = &.{ 0, 4, 8 }, .avatar = 2, .lines = &.{.{ .who = 4, .minutes_ago = 4000, .text = "Ridge walk on Sunday, weather permitting.", .picture = 2 }} },
    .{ .id = "!games:example.org", .name = "Board games", .members = &.{ 0, 7, 11 }, .lines = &.{.{ .who = 11, .minutes_ago = 6000, .text = "Rematch next week?" }} },
    .{ .id = "!music:example.org", .name = "Music", .members = &.{ 0, 1, 9 }, .lines = &.{.{ .who = 1, .minutes_ago = 7000, .text = "This album has been on repeat all week." }} },
    .{ .id = "!release:example.org", .name = "Release planning", .topic = "What ships, and when", .is_encrypted = true, .members = &.{ 0, 4, 5, 8 }, .admins = &.{ 0, 4 }, .lines = &.{.{ .who = 4, .minutes_ago = 180, .text = "Freeze is on Thursday. Anything not reviewed by then waits for the next one." }} },
    .{
        .id = "!security:example.org",
        .name = "Security",
        .is_encrypted = true,
        .members = &.{ 0, 8, 10 },
        // One message for each reason that a device cannot read one. The
        // three that a key may still open come first, as one run.
        .lines = &.{
            .{ .who = 8, .minutes_ago = 2520, .unreadable = .before_device },
            .{ .who = 8, .minutes_ago = 2519, .unreadable = .missing_key },
            .{ .who = 8, .minutes_ago = 2518, .unreadable = .later_key },
            .{ .who = 10, .minutes_ago = 2515, .unreadable = .{ .withheld = .unverified } },
            .{ .who = 10, .minutes_ago = 2514, .unreadable = .{ .withheld = .blacklisted } },
            .{ .who = 8, .minutes_ago = 2509, .unreadable = .unknown_algorithm },
            .{ .who = 8, .minutes_ago = 2508, .unreadable = .bad },
            .{ .who = 10, .minutes_ago = 2500, .text = "Rotated the signing keys." },
        },
    },
    .{ .id = "!infra:example.org", .name = "Infrastructure", .members = &.{ 0, 5, 9 }, .lines = &.{.{ .who = 9, .minutes_ago = 330, .text = "The disk on the build machine is at 91%." }} },
    .{ .id = "!random:example.org", .name = "Random", .members = &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, .admins = &.{0}, .packs = &packs, .lines = &.{.{ .who = 7, .minutes_ago = 75, .text = "Anyone else's cat sit exactly on the keyboard during calls?" }} },
    .{ .id = "!announce:example.org", .name = "Announcements", .members = &.{ 0, 4 }, .admins = &.{4}, .lines = &.{.{ .who = 4, .minutes_ago = 10000, .text = "Welcome to the example.org community! Read the rules in the topic of each room." }} },
    .{ .id = "!help:example.org", .name = "Help desk", .members = &.{ 0, 1, 11 }, .lines = &.{.{ .who = 11, .minutes_ago = 1440, .text = "How do I export my keys?" }} },
    .{ .id = "!offtopic:example.org", .name = "Off-topic", .members = &.{ 0, 2, 7 }, .lines = &.{.{ .who = 2, .minutes_ago = 1600, .text = "The cherry blossoms are early this year 🌸" }} },
    .{ .id = "!translate:example.org", .name = "Translations", .members = &.{ 0, 2, 3, 6 }, .lines = &.{.{ .who = 3, .minutes_ago = 800, .text = "简体中文的翻译已经完成了。", .language = "zh-Hans" }} },
    .{ .id = "!a11y:example.org", .name = "Accessibility", .members = &.{ 0, 8, 10 }, .lines = &.{.{ .who = 8, .minutes_ago = 2200, .text = "Every control needs a name a screen reader can say." }} },
    .{ .id = "!bikes:example.org", .name = "Bikes", .members = &.{ 0, 5 }, .lines = &.{.{ .who = 5, .minutes_ago = 9000, .text = "New chain, new me." }} },
    .{ .id = "!garden:example.org", .name = "Garden", .members = &.{ 0, 1, 4 }, .lines = &.{.{ .who = 1, .minutes_ago = 8000, .text = "The tomatoes survived the frost 🍅" }} },
    .{ .id = "!books:example.org", .name = "Book club", .topic = "One book a month", .members = &.{ 0, 4, 8 }, .inviter = 4, .lines = &.{.{ .who = 4, .minutes_ago = 200, .text = "This month: a novel set on a river steamer." }} },
    .{ .id = "!photo:example.org", .name = "Photography", .members = &.{ 0, 1, 8 }, .inviter = 8, .avatar = 0, .lines = &.{.{ .who = 8, .minutes_ago = 400, .text = "Share your best shot of the week." }} },
};

import Foundation
import SwiftUI

/// What changed in Chatterbox, newest first, in plain words: Settings → What's New on the Mac
/// and the phone, and the note shown once after an update. Every shipped change adds a line
/// to today's day here (AGENTS.md, "Changelog"); a day already listed gets the new line on top.
enum Changelog {
    struct Day: Identifiable, Hashable {
        /// "2026-11-13": also what the "seen" marker remembers.
        let id: String
        let changes: [String]

        var date: Date? {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
            return f.date(from: id)
        }
        var title: String {
            guard let date else { return id }
            return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
        }
    }

    static let days: [Day] = [
        Day(id: "2026-12-22", changes: [
            "Typing in Agent Browser on the closed Duo keeps the page in view above the keyboard, showing the spot you last tapped. Slide the page to see the rest of it, and press Done when you're finished.",
            "Agent Browser's buttons stay clear of the Duo's camera, whichever way you hold it.",
            "On the Mac, the What's New note no longer stops Chatterbox from quitting, so an update can reopen the app even if you haven't pressed Done. The note comes back when it reopens.",
            "Taps in Agent Browser land where you aim, on iPhone, Duo and Mac: right after a page loads, on touch-only buttons, on sites that aren't made for phones, and when your finger rolls a little. Short scrolls go all the way, tapping just after switching tabs stays on the new tab, and a trackpad tap clicks what the pointer was on.",
            "A website's pop-up message no longer freezes Agent Browser: messages are closed for you, and OK/Cancel questions are answered Cancel.",
        ]),
        Day(id: "2026-12-21", changes: [
            "A Space made on one Mac now shows up on the other as soon as it syncs, without restarting Chatterbox, and New Space on your iPhone or Duo says it's synced instead of naming one Mac. Spaces called things like Notes, Plans or Work now get a folder that syncs (notes-space).",
            "You can now make a Space from your iPhone or Duo: tap + on a Hub's Spaces heading, long-press a Hub card and choose New Space…, or pick New Space… from the Space menu in New Chat. It makes the same folder, CONTEXT.md and guide the Mac's Add Space does, and Hubs with no Spaces yet now show the Spaces heading so you can add the first one.",
            "The Claude option in the iPhone New Chat widget (and its quick start) now opens a chat on Opus 5.6 instead of Opus 5.5.",
            "Work threads started from a session now start in bypass permissions mode (instead of inheriting Planning Sidechat's read-only permissions).",
            "Mac Activity now keeps showing your other Mac's most recent cached threads (dimmed to 30%) in All machines mode even when it has been offline for more than 12 hours.",
            "On iPhone and Duo, an offline Mac's cards and list rows now stay dimmed to 30% immediately on reopen instead of waiting for dead routes to time out, and each paired Mac refreshes on its own independent poll loop so an offline Mac never slows down an online one.",
        ]),
        Day(id: "2026-12-20", changes: [
            "Cards for an offline Mac now dim to 30% opacity across Mac, iPhone, and Duo so you can tell at a glance which threads belong to a machine that's off.",
        ]),
        Day(id: "2026-12-19", changes: [
            "Removed the Desk board and task columns across Mac, iPhone, and Duo, keeping Hub Agents (Archie, SKD, Playbot, Life Agent), their watchers, memory, and Work Threads in their own clean home.",
            "The Chatterbox tab, Projects list, and Feedback / Screenshot Sidechats on iPhone and Duo now find and route to whichever paired Mac owns the Chatterbox project (such as Mac Studio).",
        ]),
        Day(id: "2026-12-18", changes: [
            "Added Go to Desk to thread card menus on iPhone and Duo — tapping it jumps straight to that thread's card on the Desk and highlights it.",
            "Fixed iPhone and Duo scroll-down arrow quirks: tapping ↓ inside a long reply now jumps straight to the bottom (⤓) instead of upward, short-reply tail padding clears automatically on hide or drag, tapping while coasting stays hidden at the bottom, and reversing drag direction mid-swipe immediately flips between ↑ and ↓.",
            "Fixed Agent Browser not opening on iPhone and Duo from threads on your other Mac (such as Mac Studio agents while MacBook is active), and routed the Duo rail and ⋯ menu buttons to the open thread's Mac.",
            "Linked threads can now move their own Desk card to Waiting for response (and resume it) via `desk update --waiting` / `--resume` on both MacBook and Mac Studio.",
            "Scrolling up in a thread on iPhone and Duo now switches the floating scroll arrow to an up arrow, and each tap jumps to the previous response or prompt.",
            "The Mac toolbar machine picker now includes All machines (default) alongside MacBook and Mac Studio so both Macs share the same interface, Activity and Chats show threads from both Macs together, and Mac Studio now reliably receives MacBook threads.",
            "Fixed Desk cards linked to threads on your other Mac failing with “That session is gone.” when marked Done, reopened, or silenced.",
        ]),
        Day(id: "2026-12-17", changes: [
            "Scrolling to the top of a thread on iPhone and Duo now automatically loads the previous turn in place instead of showing a Load earlier messages button.",
            "Fixed iPhone and Duo tool rows centering or stacking too tightly, and made tapping the scroll-to-bottom arrow reliably reach the very bottom of every thread.",
            "Threads started by Hub Agents are now fully independent threads with no Work parent badge or automatic report-back.",
            "Starting or linking a task from the Desk no longer offers Hub Agent chats as an option.",
            "Mac Studio now hosts your single shared Desk and all Agents, with MacBook and iPhone/Duo viewing and managing them seamlessly without duplicates.",
            "Moved the Mac filter on iPhone and Duo to a compact filter button next to the search bar and removed the redundant Switch Mac menu item.",
            "Nested chats on iPhone and Duo cards now collapse into a compact pill by default and expand into a full-width two-column card.",
            "Activity cards on Mac and iPhone/Duo now show each Hub thread's Hub › Space below the title and a color-coded Desk status row when linked to an open Desk card.",
            "Lower Mac memory and GPU use in chats with many HTML previews or looping videos, smoother sidebar card grids, and faster Tools settings panels.",
            "Snappier typing in Mac Studio threads and pinned notes, lighter sidebar cards, and lower CPU use during delayed-send countdowns.",
            "Lower Mac memory use for project icons, thread thumbnails, and agent avatars, and smoother opening for image galleries, PDFs, issue boards, and interactive cards.",
            "Faster phone chat sync, archive search, and live Agent Browser streaming from your Mac, with less background disk and CPU activity.",
            "Lower long-running Mac background memory use, smoother simultaneous streaming across chats, and lighter background checks and Mac Studio connections.",
            "Smoother Duo Agent Browser cursor, scroll, and touch keyboard responsiveness, plus snappier draft typing and agent avatar uploads.",
            "Lower iPhone and Duo memory use for GIFs, HTML previews, PDF reviews, and rich push notifications.",
            "Smoother iPhone and Duo streaming, faster multi-Mac search and Hubs loading, and shared image memory across paired Macs.",
            "Faster chat switching in Activity, smoother live Agent Browser frames, and snappier Settings and model picker search.",
            "Snappier typing, shortcuts, and streaming auto-scroll in long Mac chats.",
            "Smoother streaming for long Markdown replies, code blocks, and interactive cards on Mac and iOS.",
            "Made iPhone and Duo Activity scrolling smoother, cut background polling and battery use with multiple paired Macs, and fixed agent avatar flicker.",
        ]),
        Day(id: "2026-12-16", changes: [
            "Fixed stalls when hovering in the model picker, opening the Agents sidebar, or streaming replies with the menu bar icon on.",
            "Made background sync, idle Codex cleanup, and two-Mac connections noticeably lighter on memory, disk writes, and battery.",
            "You can now give each connected computer a custom nickname alongside its icon in Settings (Mac and iOS).",
            "On iPhone and Duo, all paired Macs stay connected at the same time across Activity, Chats and search, with live status in Settings and opening threads without switching Macs.",
            "Chats keeps your cards or list when showing both Macs. Filter by computer or pick the icon for each Mac in Settings.",
            "Agent chats now load their name, scope, personality and standing instructions across Claude, Codex and Gemini. Edits take effect on your next message.",
            "On iPhone and Duo, sending a prompt jumps to the bottom and follows the reply as it arrives. Scroll up whenever you want to pause following.",
            "Chats now brings threads from both Macs together on Mac, iPhone and Duo. Each thread shows which computer runs it.",
            "When a thread updates CONTEXT.md, a small card in the chat shows which folder changed and, when available, how many lines changed.",
            "Work started by any agent now appears as an independent thread in its own location. Agent cards and Work lists stay clear.",
            "On iPhone and Duo, work assigned to a Space appears there and gets its own Activity card with the Space name.",
            "Clear Gemini’s 24 MB inline media budget right inside any thread on Mac, iPhone, and Duo—including project threads—without having to fork.",
            "Choose which Mac runs a new chat when you name it on Mac, iPhone or Duo. The thread opens on the Mac you chose.",
            "Outlook checks keep reading both Focused and Other when the browser tabs are in the background.",
            "Archie can watch Outlook on the Mac Studio while your MacBook sleeps. Other schedules stay on their current Mac.",
            "Outlook watchers have their own read-only tabs. Drafting sessions can reopen a saved draft and verify it before the Desk marks it Ready.",
            "Agent Browser suggests the Homebrew Node repair when a required library is missing.",
            "Archie checks Outlook Inbox and Sent Items every 20 minutes during active hours. New replies wait safely while the chat is busy.",
            "Email watchers flag replies from people, including outside senders and comments delivered through ClickUp and ReviewStudio.",
            "Hub agents can start work in a named Space and see where each work thread lives.",
            "Agents can follow Hub links through parent threads and explicitly reopen an archived thread for a follow-up.",
            "Pick a Claude, Codex, Gemini or Bedrock color in Appearance and it follows you across Macs, iPhone and Duo.",
            "Reach your Mac Studio from iPhone or Duo away from home, even when your MacBook is asleep. Connect once on home Wi-Fi to save the encrypted route.",
            "On iPhone and Duo, use Add Mac in Settings to pair another Mac. Switch from the connection menu and keep each Mac’s threads, drafts and queued messages separate.",
            "The Mac Studio menu now connects to the Studio’s production workspace. Chatterbox Dev continues to open the separate test workspace.",
            "Use This Mac in the MacBook toolbar to switch to Mac Studio, browse Hubs and Spaces, check tools and skills, and reply to Studio threads.",
        ]),
        Day(id: "2026-12-15", changes: [
            "In Chatterbox Dev on your MacBook, use the toolbar host menu to read and reply to Mac Studio threads. Each Mac keeps its own drafts.",
            "Fixed a crash when Chatterbox Dev opens the chat list on Duo after a fresh launch.",
            "On iPhone and Duo, choose Left, Right, or None for the Hide Keyboard button in Settings.",
            "Desk moves a draft to Waiting for response when you confirm you sent it or a source check verifies the send.",
            "Desk now flags saved communication drafts in Ready with their subject and moves them back to Working when you reply.",
            "Fixed a crash in Chatterbox Dev on iPhone and Duo when opening a thread or creating a new chat.",
            "On Mac, queued messages now show Edit, Send Next and Send Now in that order.",
            "On iPhone and Duo, Send Next is now a round arrow button beside Send Now in the queue.",
            "On iPhone and Duo, Recall & Edit and Send Now line up with the bottom of a message bubble during the send delay.",
            "On iPhone and Duo, tap +, name the chat and tap Create to start typing with your usual model. Hold + for more options or a new project.",
            "While a thread is working on iPhone or Duo, tap the down arrow once to reach the latest update and follow along as more arrives.",
            "On iPhone and Duo, the down arrow stays available as you approach the bottom of a chat. Near the end, one tap takes you straight to the last line.",
            "On iPhone and Duo, new messages and streaming replies stay in view at the bottom of a thread. Scroll up to read earlier messages and scroll back down to follow again.",
            "On Mac, the Chatterbox card stays at the bottom of every sidebar, with its Sidechats and work threads together.",
            "On Mac, closing the last Agent Browser window automatically returns it to headless mode.",
        ]),
        Day(id: "2026-12-14", changes: [
            "Gemini chats now show a 24 MB inline media meter on Mac, iPhone, and Duo, with a one-tap Fork button when the session is full.",
            "On Mac, moving a chat to a Space opens that Space and selects the moved chat.",
            "On Mac, iPhone and Duo, threads open at the bottom with the latest content just above the message box. On mobile, tap the down arrow to jump to the start of the reply and tap again to return to the bottom.",
            "Small tables fit the conversation on iPhone and Duo. Long labels wrap beside their values, and wider tables still scroll sideways.",
            "On iPhone and Duo, swipe right across a conversation to return to the thread list without reaching for the edge.",
            "Existing Agent chats now get instructions for applying a requested profile picture even after an earlier permission error.",
            "Ask an Agent in its own chat to use an image as its profile picture or undo its last picture change.",
            "Search and pin Agent Browser tabs on Mac, iPhone and Duo. Review clutter, reopen recently closed links or turn on automatic cleanup in Agent Browser settings.",
            "On iPhone and Duo, tap the down arrow to read the latest reply from its first line. Tap again within three seconds to jump to the bottom.",
        ]),
        Day(id: "2026-12-13", changes: [
            "On iPhone and Duo, the + attachment menu in chats and New Chat now includes Take Photo.",
            "In New Chat on iPhone and Duo, tap the compact model card to change settings. The provider icon now matches the circle in a thread, with smaller model and effort text and no dropdown arrow.",
            "On iPhone and Duo, New Chat now includes a + button to attach photos, files, sketches, or paste from the clipboard, shows effort in smaller text without the permissions label, and uses a model-colored up arrow to start or send.",
            "On iPhone and Duo, scrolling a thread now dismisses the keyboard immediately.",
            "On iPhone and Duo, scrolling down toward the end of a thread now shows a Scroll to bottom button so you can jump straight to the latest message.",
            "Sidechats now run in Planning mode across Claude, Codex, and Gemini: they can browse, research, run inspection commands, and save plans or mockups in their own folder freely while project files remain protected from edits.",
            "On iPhone and Duo, queued prompts set to Send Next now show the Send Next icon on the left instead of a vertical line.",
            "Protected the main Chatterbox thread from being archived or deleted on Mac, iPhone, and Duo (its Sidechats and work threads can still be archived or deleted as usual).",
            "On iPhone and Duo, write your first message in New Chat, choose a destination and model, then send. If project setup fails, your draft stays available.",
            "Answer or dismiss optional Codex questions on Mac and iPhone while work continues. If the turn ends, add your answer to a follow-up draft.",
            "Sidechats can save their own plans and other documents and message other sessions while the shared project stays read-only.",
            "Tap with three fingers on iPhone or Duo to add notes or draw on a screenshot, then name the new Chatterbox Sidechat before opening the draft.",
            "Finished threads on Mac, iPhone and Duo open with the first line of the final reply at the top. Scroll up to see the prompt and work steps.",
            "Activity, Hubs, Chats, Agents and Desk on iPhone and Duo now follow the icons you choose in Mac Settings → Appearance → View icons.",
            "On iPhone and Duo, queued prompts now show Delete on the left and Next and Send together on the right.",
            "On iPhone and Duo, chats open at the start of the latest message and keep only the two most recent turns on the device. Load earlier messages when needed.",
            "On iPhone and Duo, tap a local file link in a reply to preview, save or share it through your paired Mac. This also works in older chats.",
            "In Mac Settings, Model Providers now groups the connection settings for Claude Code, Codex, Gemini and Amazon Bedrock.",
            "Choose icons for Activity, Hubs, Chats, Agents and Desk in Mac Settings → Appearance → View icons.",
            "Removed Command Center from the Mac toolbar and Go menu, along with its ⌘5 shortcut.",
        ]),
        Day(id: "2026-12-12", changes: [
            "On iPhone and Duo, a subtle highlight marks queued prompts set to send automatically, even with their actions closed.",
            "On iPhone and Duo, tap the model icon beside the send and queue buttons to switch models. The timer now shows elapsed time without the Working label.",
            "On iPhone and Duo, queued prompts now have the same round Send arrow as the message box, on the left of the action row.",
            "GPT-6.3-Astra now uses an 872K context window by default, so it can keep more of a long conversation in view.",
            "Sidechats are now read-only across Claude, Codex, and Gemini so parallel Sidechats never conflict with a parent thread's files — inspect code, research, and write plans to send upstream.",
            "On iPhone and Duo, the Paste button on the Chatterbox main thread card opens the thread with your clipboard (image or text) pasted right into the message box.",
            "Fixed videos on iPhone and Duo getting stuck spinning when reopening a chat: cached videos now play directly without re-copying through memory and survive navigation transitions without getting cancelled.",
            "Smoother typing and searching on Mac and iPhone/Duo: cached attachment file sizes at import time, pre-indexed mobile Global Search so typing doesn't re-sort all sessions, and eliminated per-keystroke disk checks when filtering Mac Settings → Skills, MCP Servers, and Connectors.",
            "Codex now finds the skills enabled for each chat and shows them in the / menu, even when two chats share a folder.",
            "On iPhone and Duo, name a new sidechat before it opens. Cancel to leave your thread list unchanged.",
            "On iPhone and Duo, titles sit left and actions right. Search active and archived threads from any tab, the Desk, or a chat.",
            "Fixed an iPhone connection error that blocked the internet relay when you left home Wi-Fi.",
            "With the internet relay configured, paired phones can reach your Mac away from home. Check Last connection in Chatterbox Settings on your phone.",
            "The iPhone scanner now recognizes pairing codes from the regular Mac app and tells you if a code belongs to the other app.",
            "On iPhone, choose Pair securely in Settings and scan the QR code in Mac Settings → iPhone for encrypted connections on your local network.",
            "In Mac Settings, Skills, MCP Servers, and Connectors now keep switches beside their labels in a grid that fits the window. Expand a Hub to see its Spaces below the row.",
            "Switching tabs on iPhone and Duo brings you back to the thread list. Unsent drafts stay with their threads.",
            "Mac and iPhone keep prompt attachments at original quality. A size meter shows how much of the 55 MB per message you're using.",
            "In New Chat on iPhone and Duo, choose a Hub and then pick a Space or keep the chat in the Hub itself.",
            "On iPhone and Duo, the Guide and New Thread icons sit beside the selected Space’s thread count.",
            "In Hubs on iPhone and Duo, switch Spaces between compact pills and full cards. Your choice is remembered.",
            "Chatterbox and its related threads show up in Activity again on iPhone and Duo.",
            "Choose an effort level for each Quick Switch preset on Mac and iPhone, and save the same model at different levels.",
            "Tap the magnifying glass beside Chatterbox on iPhone or Duo to search active and archived sessions across the app.",
            "On iPhone and Duo, the Chatterbox tab gives the main thread and sidechats their own space, with shortcuts for feedback, usage and what’s new.",
            "In the Mac model picker, see how much usage each provider has left, save named shortcuts, search across providers and switch back to the previous model.",
            "The Mac model picker now uses the colors you choose in Settings → Appearance for Quick Switch, provider tabs, selected models and effort.",
        ]),
        Day(id: "2026-12-11", changes: [
            "Polished Mac sidebar toggles and the Desk status tooltip: added a List/Cards toggle to the collapsible sidebar Activity strip (and under Agents), switched all List/Cards/layout icon toggles from blue to inverted monochrome (white pill with dark icon in dark mode, black with white in light mode), and gave Desk status-change tooltip pills equal fixed widths centered inside the transition track.",
            "Redesigned the model picker on Mac and iPhone/Duo: added a 1-tap Quick Switch favorites strip (star or right-click/long-press any model card to pin up to 4 provider + model + effort combos), a compact colored provider rail, a 2-column model card grid with tier badges, a segmented effort bar replacing the slider, and a compact Fast mode and Permissions footer.",
            "Cleaned up the iPhone/Duo thread About panel: removed the Notes section and inline model picker, and added a Start Sidechat button (both in About → Actions → Start and the session ⋯ menu).",
            "Colored the primary Queue button in the composer with the session's provider accent color (e.g., purple for Gemini) whenever Queue is the default Return action, matching the composer border on Mac and iPhone/Duo.",
            "Kept action buttons, interactive cards, and Next Steps suggestions live when you queue a message: unsent queued prompts no longer disable the latest reply's buttons before you tap them (Mac and iPhone/Duo).",
            "Added selectable Queue animations on Mac (Settings → Behavior → Sending) and iPhone/Duo (Settings → Sending) with an interactive preview: choose between Ghost pill lift, Brief peek & tuck, Slot-in shimmer & checkmark, Ticket stub slide-aside, or None so prompts visibly enter the queue instead of vanishing.",
            "Introduced a canonical Skills Directory (~/Chatterbox/Skills/) and reorganized Settings → Connections into three resource-first tabs — Skills, MCP Servers, and Connectors: pick any skill, server, or connector from a flat repository on the left and toggle which Global, Playbook, Agent, Hub, Space, or Thread scopes get it on the right, with inline SKILL.md editing and automatic delivery across Claude, Codex, and Gemini. Also removed the resting Check Now button on Agent cards (Mac and iPhone/Duo) and replaced it with an opt-in Quick Skill button assignable via right-click or the ⋯ menu.",
            "Fixed the iPhone/Duo question card hiding Send Answers behind the keyboard: the card now subtracts live keyboard height, scrolls only the questions inside with interactive keyboard dismissal, and keeps Send Answers, Skip, and a hide-keyboard button pinned above the keyboard.",
            "Updated and cleaned up the Claude, Codex, and Gemini model lists across Mac, the background service, and iPhone/Duo: promoted GPT-6.2-Sol and GPT-6.2-Astra to the top of Codex with clean names, filtered leaked Gemini/image entries and duplicate Claude -high proxy entries out of Codex, tucked legacy Claude versions into \"More Claude models\" so the primary list shows Default, Opus 5.5, Fable 5.2, Sonnet 5.5, and Haiku 5.5, synced Gemini's built-in list to agy 1.5.29 (dropping retired 3.8 Flash and 4 Argon), and made Refresh Lists + hourly background checks refresh all providers live.",
            "Polished the Mac Chatterbox dock: moved unread blue dots, working spinners, and attention badges to the right side (keeping colored provider icons cleanly on the left for both Chatterbox and its sidechats) and made the + and collapse buttons reveal on hover.",
            "Reorganized the Desk on Mac and iPhone/Duo into five columns: To do → Working → Ready → Waiting for response → Done. Finished tasks (and finished replies with a drafted email/communication ready for you to review) now sit in Ready with an inline Draft ready pill when a message draft is waiting, while mid-work approvals and running tasks stay in Working.",
            "Fixed the \"Load earlier messages\" button glitching and flickering on Mac: background session refreshes no longer flip the button into \"Loading earlier messages…\" or disable it mid-chat, loading earlier turns while an agent is streaming no longer yanks the scroll view back down to the bottom, manual scrolling immediately cancels delayed scroll jumps, and mid-load refreshes can no longer wipe already-loaded earlier history or leave the button stuck.",
            "Added an animated status-change tooltip anchored directly below the Desk icon in the Mac top bar: whenever a Desk task moves between statuses, arrives, or gets updated while you're elsewhere in the app, a compact speech bubble drops down without stealing typing focus, morphs from the old status pill to the new one, briefly tints the Desk lamp, and opens the task when clicked (preview anytime via Help → Preview Desk Status Animation or ⇧⌥⌘K).",
            "Removed the \"Temporary\" label from sidechats in the Mac sidebar and Chatterbox dock, and added an inline Original message reference section to Email draft cards on Mac and iPhone/Duo (shown cleanly below your reply with sender/date and a collapse toggle, while keeping Copy, Open in Mail, and Edit focused strictly on your outgoing reply).",
            "Polished the Chatterbox dock, Activity sidebar, and queued message controls on Mac: selecting Chatterbox now highlights the entire dock header bar (including + and collapse), removed the idle green dot and Ready · main subtitle from the dock, added Hub › Space (or Chat) origin labels to every Activity row and card, and made the queued-prompt delete button white at rest and red on hover.",
            "Fixed severe Mac UI lag and hang reports in Activity caused by repeatedly scanning all sessions to filter out the docked Chatterbox project: Chatterbox and its family IDs are now indexed in O(1) via SessionIndex, and Activity computes its Working/Replies/Queued/Pinned/Recent buckets once per redraw instead of repeatedly.",
            "Fixed mobile Hub thread cards showing their Space name instead of each thread's actual title (now displays the real thread title with the Space name underneath and drops empty placeholder boxes), nested Agent work threads and sidechats directly inside their parent Agent's card on both iPhone/Duo and Mac, and gave Chatterbox its own dedicated bottom tab icon on iPhone and Duo (removing it from Activity so it never duplicates).",
            "Polished the Mac sidebar: hid Chatterbox from Activity and Working (since it stays docked at the bottom), restored colored Claude/Codex/Gemini provider icons in list rows, indented Chat Category rows past their category titles, fixed horizontal and vertical icon/indicator alignment across Activity rows, and added independent List/Cards toggles for Activity's Recent section and Hubs' Threads section.",
            "Added a live speech bubble beside single Hub Agents (showing their latest update, active work, or Hub pulse right next to their avatar) and fixed the hover layout shift on Chat Category card headers so they stay steady at their full height.",
            "Retired the Projects tab on Mac and iPhone now that Chatterbox is the only remaining project: on Mac, Chatterbox lives docked at the bottom of the left sidebar above Archived as a compact single line with a ^ button that expands upward into its full thread family card; on iPhone and Duo, Chatterbox lives cleanly under the Activity tab (leaving four streamlined bottom tabs: Agents, Activity, Hubs, Chats).",
            "Fixed the Tools section flickering in the right-hand thread sidebar and simplified it to show only active tools (hiding disabled servers and connectors—use Manage Tools… to inspect or re-enable anything off), wrapped each Chat Category into its own card (with clean list rows or 2-column chat cards nested inside), and moved the sidebar List/Cards toggle down into the Chats, Projects, and Activity thread headers so the top Search bar spans full width.",
            "Added a compact filter-pill view for Spaces inside the Hubs sidebar: Spaces now collapse into space-saving monochrome pills (with icon, name, thread count, and full right-click menu) alongside a one-click toggle to switch between compact pills and full cards, plus quick CONTEXT.md and + buttons when filtering by a Space.",
            "Trimmed Chatterbox's built-in system prompt by over half (saving ~780 tokens on every new session), moved the full A2UI component schema to an on-demand Capabilities/a2ui.md guide, removed the retired PC errands prompt/manual, and cut legacy resume catch-up notes by ~80%.",
            "Polished Hubs, thread menus, and the right-hand thread sidebar on Mac: pinned Hub threads now sit cleanly above Spaces; replaced Make Project with a Move to Space… dialog; added a Sidequest to… menu supporting Claude, Codex, and Gemini; cleaned up the right sidebar by showing Hub/Space under Where (with Move to Space…), removing Task, Presets, Notes, and Runs here, and fixing the Tools chip wrapping glitch.",
            "Eliminated lag when working inside large Hubs (like USA Archery) on Mac and in the background service: cached path normalization, added O(1) Hub and Space session indexing, stopped live streaming tokens from redrawing the entire Hubs sidebar, removed disk scans from thread context menus, and restored lazy row rendering for Spaces and Threads.",
            "Added collapsible Categories in the Mac Chats sidebar (create color-coded categories, drag chats into categories or reorder both categories and chats by dragging, and collapse sections to hide them) plus automatic per-chat folders under ~/Chatterbox/Chats/ created on each new chat's first message so generated files stay tidy without adding any prompt context.",
            "Added Hub Space Playbook assignments to Settings → Playbooks (grouped by Hub, with each Space's custom icon and one-click Playbook pills) plus a right-click Playbooks submenu on every Space card in Hubs.",
            "Brought Hubs to iPhone and iPhone Duo (replacing the Studios tab): browse your Hubs and By Playbook views, see Hub-scoped Agents and Spaces with their custom icons and Playbook badges, filter threads by Space, read or edit any Hub or Space CONTEXT.md guide right on your phone, and start new Hub or Space threads from the + button.",
            "Removed Studios from the Mac UI: dropped the Studios tab from the top toolbar, mapped Go → Hubs to ⌘3, updated Command Center, session context menus, Settings (Playbooks, Secrets, Instructions, New Sessions), Agents, and the Desk to focus cleanly on Hubs and Projects.",
            "Renamed Kits to Playbooks (Settings → Playbooks, Tools, and Secrets) and Smart Hubs to By Playbook in the Hubs sidebar.",
            "Improved the Add Space sheet inside Hubs: you can now create a brand-new Space (folder + CONTEXT.md) directly at the top, Spaces already owned by other Hubs no longer clutter the Projects list, the empty Studios section hides automatically, and the Hubs refresh button reloads Space names and icons live.",
            "Folder Spaces inside a vertical Hub now create native Hub threads instead of standalone Projects — keeping your Projects tab clear while preserving each Space's working folder, CONTEXT.md, Kits, Tools, Secrets, and Hub Agent visibility.",
            "Agents can now live at the root of a Hub: assign an Agent directly to a Hub (in Agent Settings or right from the Hub sidebar) so its memory lives in <hub>/agent/, its chat works from the Hub root, and it automatically covers every Space and Thread inside that Hub — with quick in-app Memory, instructions.md, and Agent Settings controls right in the Hub sidebar.",
            "Simplified Hubs to a clean Hub → Space → Thread hierarchy (removed the /work section and Subspaces toggle): customize any Space's icon (picture or SF Symbol) or display name without touching folders on disk, and give any Space or Hub thread its own folder and CONTEXT.md (editable right inside Chatterbox's Markdown modal) while still inheriting its parent Space and Hub guides.",
            "Added top-level Hubs on the Mac (brand Hubs like PlayCase and Smart Hubs like iPhone Apps & WordPress Sites): a 2-tiered monochrome sidebar matching Studios and Activity (Hubs rail + Agents circles, Space & Thread cards, per-Space CONTEXT.md, and Work folders) with the wide right view reserved for your open thread, an in-app Markdown editor modal for Hub, Space, and Kit guides, plus shared brand guides and Hub-scoped Tools, Secrets, and Desk tasks across Claude, Codex, and Gemini.",
            "Added Kits (Settings → Kits) so Studios and Projects can pull reusable guides (like WordPress, Oxygen, and iOS App) plus scoped Tools and Secrets on demand, and moved Chatterbox's built-in CLI guides onto disk to cut per-session prompt overhead.",
        ]),
        Day(id: "2026-12-10", changes: [
            "Agents can now request adding or removing a Studio or Project from their scopes right in chat (`desk scope add` / `remove`), showing a mandatory Allow/Deny approval card (no \"Allow for Session\") on Mac, phone, and the Desk — nothing changes until you tap Allow.",
            "Agents can now be assigned to multiple Studios and Projects at once (checkboxes in Agent Settings on Mac and phone, with a Primary pick for default folder and Desk placement); threads, Desk cards, watchers, tool inheritance, and Agent Desk filters all span every assigned scope.",
            "Agents can now watch their own assigned threads: an Assigned Threads watcher (under Agent Settings → Watchers) batches compact diffs from settled or archived threads in the Agent's scope, silently keeps its memory and Desk cards in sync without pinging you, and only asks you when an external follow-up or cross-thread handoff comes up.",
            "On open iPhone Duo and iPad, the Agents tab now shows the Desk right beside your Agents list (instead of an empty \"Choose a Session\" screen), and tapping the Desk button or any Agent's Desk bar filters and shows the Desk directly in the right pane.",
            "Brought iOS Activity into full parity with Mac Activity: added the Agents circle row at the top (with profile pictures, model-colored rings, and status badges), separated Working, New replies (with a one-tap Mark read button), Queued, Pinned, and cross-device Recent (12-hour window) sections, and added Pin/Unpin, Mark as Read, and Studio/reply search.",
            "Added a search bar inside the Desk's Start popover (Mac and phone) under \"Already in …\" so you can search across every open session in that Studio or project — not just the top 5 suggested matches.",
            "A stuck background host can no longer make every chat go blank: Chatterbox keeps answering the Mac app and the phone, and if the host takes nothing for 30 seconds, the replies running on it stop with a note saying so instead of everything freezing.",
            "Fixed every chat going blank after a batch of big screenshots was sent to a Gemini chat: pictures for Gemini are now shrunk to a small JPEG before sending, and a very large message no longer stalls the background service.",
            "Rebuilt Settings → Tools into a full all-segments confirmation browser (All Sessions, Agents, Studios, Projects, and Chats — including a shared All Standalone Chats baseline and per-chat overrides) with a live inheritance trail, effective MCP/skill counts, expanded per-skill toggles inside every Skill Library pack, and one-click Skill Library pack adding.",
            "Each Desk Agent (Archie, SKD, Playbot, etc.) can now have its own scoped MCP servers and skill folders layered over its Studio or project (Settings → Tools, the Agent editor, and the chat toolbar's Tools popover), narrower scopes can turn an inherited off tool back on for themselves, and Gemini now receives the same Chatterbox-scoped skill folders as Claude and Codex when switching models.",
            "Fixed Mac chat transcripts wiping the previous response off-screen when a new prompt is sent — the visible turn now stays anchored on screen above your new message.",
            "Smoother scrolling and streaming on Mac and phone: cached Mac agent profile pictures, relative date formatters, and hot message-scanning patterns.",
            "Added a Pinned section to the Mac Activity sidebar (between the active sections and Recent, deduplicated so pinned threads that are currently Working, New, or Queued stay in their active section instead of appearing twice).",
            "Cleaned up the Mac session context menu: removed \"Do on Shelby-PC…\" and added matching icons across every menu item (Pin/Unpin, Rename, Fork, Tags, Move to Studio, Show on the Desk, Make/Link Task, Archive, and Delete).",
            "Active subagents (from Claude, Codex, and Gemini) now appear as nested pills inside their parent session's card across Projects, Studios, Chats, Activity, and Pinned on both Mac and phone, matching sidequests and sidechats.",
            "Unified waiting-on-you indicators across all cards, rows, and Activity on Mac and phone: sessions with a pending question or approval now always replace the working spinner with a yellow (!), and Activity no longer splits out a separate \"Needs you\" section—it pushes waiting threads to the top of Working instead.",
            "Sharpened the Agent Browser on both Mac and phone: Mac now streams lossless PNG frames snapped to your pane's exact Retina pixel dimensions (following display changes), and phone raises resolution up to 3× in Mobile mode and 2× in Desktop mode with a 2560px cap, quality-90 streaming, and lossless PNG settle frames.",
            "Background automation and watcher reports in chat transcripts now appear in a subtle, collapsible report card with properly rendered left-aligned Markdown and live one-tap action buttons (while short status pings stay as quiet divider lines) on both Mac and phone.",
            "On Mac and phone, the prompt box now highlights only the primary submit button for the action Enter will trigger (queue blue while working, model color while idle or holding ⌘ on Mac, and queue blue when holding ⇧⌘ while idle), while the secondary button stays neutral and the prompt box border stays the provider color."
        ]),
        Day(id: "2026-12-09", changes: [
            "Nested subchats, worktrees, work threads, and sidequests are now shown inside every card across Chatterbox — including Activity, Recent, Pinned, and Studios on both Mac and phone (even when those child threads are idle).",
            "Added left and right padding to the Mac floating browser chat panel (messages, prompt box, and header) so text has breathing room from the edges.",
            "Matched the floating browser chat panel and Peek column backgrounds on Mac to your active pure-black theme so the messages area and header match the prompt box.",
            "Replaced the bright yellow outline on waiting cards with a quiet amber question-mark icon in the top-right status corner across Mac and phone.",
            "Changed the Mac chat header's stop/timer pill from red to white.",
            "Worktrees, work threads, sidequests, and sidechats now all nest consistently inside their parent card (with distinct icons for each kind) across Projects, Chats, and Activity on both Mac and phone.",
            "On iPhone Duo, moved the chat sidebar button out of the top header bar and into the side rail directly below the Back button (above ⋯), freeing up the chat header bar.",
            "Agent chat cards and rows (such as Archie and SKD in Activity and Recent) now show each agent's circular avatar beside its model icon on both Mac and phone, matching how projects show their project icon.",
            "On the phone, each queued prompt's number and ⋯ button now sit at the top, beside its first line, instead of in the middle of a long prompt.",
            "EasyCLIProxy is gone: Claude, Codex and Gemini always use your own sign-ins, and the Proxy settings page and per-chat Connection choice are removed. Usage (Settings → Usage, the toolbar's chart button, and Usage on the phone) is reworked into one compact block per agent showing the signed-in account and how much of each limit is left and when it resets, with Switch buttons for Claude and Gemini.",
            "The Mac Agents sidebar now shows what's going on below your agents: threads that need you, ones working, new replies, then your pinned threads, with the same cards as Activity.",
            "The Agents circles at the top of the Mac Activity sidebar now wrap with the sidebar's width: 3 per row when it's narrow, 4, then 5 when it's wide, each circle growing to fill its spot, starting from the top left.",
            "Settings → Gemini has a Switch Google Account button: it opens a Terminal window where you sign in to Google and paste the code Google gives you, and Gemini chats then use that account. Cancel, or don't finish, and Gemini keeps the account it had.",
            "The usage panel (Mac and phone) now lists your EasyCLIProxy Gemini accounts as a Gemini Rollover Pool, with how much Gemini and Claude model quota each has left and when it resets.",
            "Compacted Agent cards on both Mac and phone into a clean single-row layout with a colored scope subtitle under the name and an interactive status chip on the right (shows time since last check and runs Check now on click, switches to Checking… while running, or amber Needs you when waiting on you). On Mac, Memory, Automations, and Settings icons appear quietly on hover.",
            "Simplified the Desk on both Mac and phone into four columns (To do, Active, Waiting, Done) with unified single-box cards, removed Link and Sync buttons from To do cards (keeping just Start, with Link/Sync/Waiting tucked in the card menu), and excluded permanent Agents (like Archie and SKD) from showing up as Desk task cards.",
            "Hid the Open button on inline GIFs and media previews on Mac until you hover over them so it doesn't cover the image.",
            "Added per-Agent Watchers (configurable on each Agent on Mac and phone): Agents like Archie can watch Outlook Web or Gmail in Agent Browser (or Apple Mail) on your schedule and parameters, smart-filter out newsletters and automated alerts silently, and actively message you in chat with one-tap action buttons asking what you want to do.",
            "Logging into a website in Agent Browser now pops up a prompt to save (or update) the login in Chatterbox Secrets, pre-filled with the site name, username, variable name, current Studio or project scope, and optional auto-login link—on both Mac and phone.",
            "Renamed Assistants to Agents across Mac, phone, and under the hood (keeping all existing agents, memory folders, chats, and Desk cards intact), and updated Claude/Codex/Gemini pickers in Settings, Automations, Desk, and Work Threads to say Model or Provider so the terms stay clear.",
            "Hovering the Mac session header's Agent Browser icon now opens the live Picture-in-Picture preview; clicking anywhere on the preview expands it to full screen, and moving your mouse off hides it again.",
            "The Mac Agent Browser tab sidebar can now be resized by dragging its divider, snapped down to a compact icons-only rail (with site favicons/monograms, count badges on collapsed groups, and tooltips), or hidden completely—via the divider or the toolbar sidebar button (click to cycle Full → Icons → Hidden, right-click to jump to any mode).",
            "Fixed Mac turn-rail clicks and “Load earlier messages” so clicking a turn dot loads and scrolls cleanly to that user prompt without snapping back to the bottom, and “Load earlier messages” always loads back to the previous real user prompt (skipping automatic system messages and mid-turn fragments).",
            "Inline edits to Email draft and Draft cards are now passed directly to the agent on your next action or reply (across Claude, Codex, and Gemini), and any unsaved draft edit auto-saves if you tap an action button or hit Send.",
            "Images and videos pasted or attached into the phone/Duo prompt box now use desktop's compact horizontal attachment chip (small thumbnail, name, annotate pencil, and remove button).",
            "Refined Mac queued prompt rows: moved delete to a red trashcan on the far left, aligned the first line of prompt text with the icon center, swapped Edit and Send on the right, and matched the Send button color to the chat's model.",
            "Swapped the Send Next arrow to arrow.turn.down.right (no top hook) on Mac and phone, and refined Mac queued rows so action buttons always anchor top-right and attached images sit below the prompt in a compact, gracefully scaled horizontal row.",
            "Touch and hold any reply action button on phone or Mac (or right-click on Mac) to copy its prompt into the main message box for editing without sending.",
            "In the Mac Activity sidebar, Assistants now appear in their own section at the top as circular profile pictures (up to three per row) with a model-colored ring outline and live status badge.",
            "On the phone and Duo, replaced the queued-prompt action overlay with an inline labeled pill strip below the row (Next, Send, reorder, Delete); tap any queued prompt's text to edit it in the composer, or touch and hold a row to lift and drag-reorder it.",
        ]),
        Day(id: "2026-12-08", changes: [
            "Removed the redundant Desk summary card from the mobile Assistants list (the Desk button stays in the title bar) and matched the + icon to white.",
            "Docked the queued messages shelf (and mobile offline-waiting prompts) inside the same rounded container as the prompt box on both Mac and phone; expanding the queue grows as tall as its items need (dismissing the mobile keyboard) and scrolls only when it fills the screen.",
            "Removed the floating up and down scroll arrows from mobile chats.",
            "Simplified mobile Assistant cards to two clean rows: avatar, name, subtle scope subtitle (hidden when it matches the name), and a More menu (Memory, Check now, Edit) on top, with a single tappable tinted Desk bar underneath so labels never truncate.",
            "Every Assistant can now have a custom profile picture (set or remove it in Edit Assistant on Mac or phone), shown on Assistant cards, the Desk Assistant strip, and Assistant chat headers—starting with Archie for USA Archery Assistant.",
            "On the phone and Duo, sending a prompt while your Mac is unreachable now holds it safely on-device in a Waiting to connect card (with Edit, Remove, and Retry) and automatically adds it to the chat's Queue as soon as Chatterbox reconnects.",
            "Redesigned the message box (Mac and phone) into a full-width stacked card: your prompt spans the full width on top, with attach (+), status/model controls, and Send/Queue buttons tucked neatly into the bottom row inside the card.",
            "On the phone and Duo, Assistants is now the first tab (Assistants, Activity, Projects, Studios, Chats) and serves as the gateway to the Desk: tap the Desk summary card or top-bar Desk button for the full board, or tap Desk on any Assistant card to open the Desk filtered to that scope.",
            "Queued card (Mac and phone): a single queued prompt now shows directly with no header; when two or more are queued, Auto-resume sits on the far left of the header and clicking or tapping anywhere on the header bar expands or collapses it.",
            "Removed the On Shelby-PC button from the thread sidebar's Task & work actions on the Mac.",
            "Simplified Desk To do cards (Mac and phone): moved age onto the scope row, dropped the redundant Suggested banner, duplicate Assistant note line, and Not checked yet pill, combined Goal/Note into one expandable caption, and turned secondary actions into crisp icon buttons so Start never truncates.",
            "Kept the phone and Duo tab bar at five tabs (Desk, Activity, Projects, Studios, Chats—bringing Chats back out of More), with Assistants opening directly from the Desk's top-right button.",
            "On the mobile Desk toolbar, removed Agent Browser and replaced Automations with an Assistants view button.",
            "Aligned the mobile search bar with the left and right edges of the cards across Activity, Projects, Studios, Chats, and Assistants.",
            "Every Assistant card (Mac and phone) now has a Memory button to read and edit the Assistant's memory files (projects.md, instructions.md, index.md, reported.md, and notes).",
            "Removed the Usage button from the phone and Duo side rail / toolbar (Usage stays available in the ⋯ menu).",
            "Assistants now have their own top-level view on both Mac (⌘5, beside Chats in the toolbar) and phone (Assistants tab), and Assistant sessions stay out of Projects, Studios, and Chats.",
            "Desk Assistants now keep an updated projects.md memory file of current and past projects in their scope (with task IDs, linked threads, and sources) and delegate relevant incoming updates straight to the matching active thread via session messages.",
            "You can now dismiss individual cards from the Desk's Done column (click/tap × beside Reopen, or swipe left on iPhone) or clear the Done column at once (Clear / Clear Done) on both Mac and phone—removing them from the board while keeping their archived sessions intact.",
            "Simplified the Mac Agent Browser toolbar: the page now fits the window automatically (removed the fit-window toggle), and clicking the Headless / Chrome Window status pill toggles between headless and a visible Chrome window (removed the redundant pop-out icon).",
            "Switching Agent Browser from a visible Chrome window back to headless mode now keeps the same desktop Chrome User-Agent, preserves per-tab sessionStorage alongside session cookies, and stays on your current page so signed-in services don't kick you out.",
            "The Agent Browser's tab list, on the Mac and the phone, puts the chat you're in on top with its tabs open. Other chats' tabs stay closed, and tabs no chat uses and saved groups fold into one row at the bottom. The tab you're viewing is solid blue, and the group colors are gone.",
            "In Automations on the Mac, each automation has a trash icon to delete it straight from the list (it asks first), not only from inside Edit.",
            "Queued card (Mac and phone): the header has only the count, Auto-resume and Send All; Send Next, Send, Edit and Remove belong to each prompt (clear them all with a right-click or long-press on the count). Send Next's arrow now points forward and is white when off, and a prompt's images show as small thumbnails in their own column (Mac).",
            "On the phone, a question waiting on you takes as much of the screen as its questions need (it was capped at about half and could be cut off); past the full screen it scrolls.",
            "On the Desk (Mac and phone), a card linked to a session holds that session's own card (agent, title, time, spinner) in place of its Open button; click it to open the session (on an On hold card, it also takes the task off hold).",
            "On the phone, a queued card with one prompt no longer has ⋯ in its header; expand it and the ⋯ is beside the prompt, as with several.",
            "Shake to Screenshot is gone from the phone (and its switch in Settings); Feedback in the ⋯ menu still takes a screenshot to mark up.",
            "Every Desk card starts with its scope (the Studio or project it belongs to) as a tag above the title, each scope in its own color; the filter chips at the top match (Mac and phone).",
            "On the phone, Stop in a session's header is a plain white icon right beside the agent.",
            "The Agent Browser on the Mac shows pages sharp: it draws them at your screen's full resolution instead of stretching half-size frames.",
            "The Desk has no Needs you column (Mac and phone): approvals and questions waiting on you sit at the top of Working, whose count turns yellow while something does. On hold now comes before Review.",
            "On the Mac, session cards side by side are the same height: the shorter one stretches to match.",
            "On the Mac, session card titles wrap onto a second line instead of being cut off after one.",
            "The bottom-left “jump to start of reply” (↑) button on iPhone and iPad appears when you scroll a session and shrinks and fades away 2 seconds after you stop, like ↓ on the right.",
            "Expanded the queued messages card on iPhone and iPad to full width by removing its 24 pt leading inset.",
            "When an agent asks a question on Mac, iPhone, or iPad, the Question card now replaces the message input box until answered or skipped so you don't accidentally send a separate message without answering.",
            "Removed the minimized prompt preview row from the queued card on Mac, iPhone, and iPad so the collapsed tray is a single compact bar.",
            "Simplified queued prompt rows on iPhone and iPad to a single … button that overlays reorder, send, edit, and delete controls directly over that prompt.",
            "Tapping × to clear multiple queued messages now asks for confirmation first on Mac, iPhone, and iPad so an accidental tap won't wipe your queue.",
            "Matched expanded queued-row icon sizes (28 pt) to the header bar and aligned each row cleanly inline with a compact leading up/down reorder stepper and right-aligned action icons on Mac, iPhone, and iPad.",
            "Tightened the minimized queued card on Mac, iPhone, and iPad: shortened the header to “N queued”, moved the Auto, Send Next, and Send All icon buttons beside it, replaced Clear with an × icon, and gave the prompt preview up to two full lines below.",
        ]),
        Day(id: "2026-12-07", changes: [
            "Replaced the queued-tray header's Auto, Send Next, and Send All text buttons with compact circular icon buttons (repeat, return arrow, and double up-arrow) on Mac, iPhone, and iPad.",
            "Added Auto-Resume and drag/button reordering to queued prompts on Mac, iPhone, and iPad: toggle Auto to pick which queued messages automatically run one after another when each turn finishes, automatically pausing whenever a reply asks a question, shows action buttons, or needs your input.",
            "The session header's Agent Browser button on Mac is now white when tabs are active for that session (greyed out when none are active), and clicking it opens a live Picture-in-Picture preview in the top-right corner with an “Open to Full Screen” button centered on hover.",
            "Agent Browser now preserves session-only login cookies (like Dropbox and SSO sessions) when switching between visible Chrome and headless mode or restarting the browser.",
            "Simplified the Mac “Open preview” sheet by removing Sidebar, Full Screen, and New Chatterbox Window so it offers Agent Browser and your installed browsers directly.",
            "Removed the black gap under the message composer on iPhone Duo and iPad split layouts so the composer bar extends cleanly to the bottom edge of the screen.",
            "Swiping between images and PDF pages on iPhone and iPad now tracks your finger smoothly with the next and previous images sliding in from the side, edge rubber-banding, and full gallery swiping when opening images from a session's About / Images panel too.",
            "Added a Send Next button (return icon) beside the Queue/Send button in the composer while a session is turning on Mac, iPhone, and iPad.",
            "“Load earlier messages” on Mac now loads one full earlier prompt and response at a time instead of slicing mid-turn, and a new turn-dots rail along the left edge of the session view lets you hover past prompts and click any dot to load all turns back to that selection.",
            "Fixed local HTML previews (both inline in chat and beside the session on Mac) not loading root-relative stylesheets, scripts, or icons like `/style.css` and `/app.js`.",
            "Queued messages now start minimized by default—even when there's just one queued message—with a click/tap toggle to expand or minimize, and expanded queued cards scroll cleanly without exceeding half the screen height on Mac, iPhone, and iPad.",
            "Fixed iPhone and iPad session lists and Activity cards staying stuck as “working” until you open a session: returning to the app now refreshes immediately using iOS foreground events (even when Duo scene state lags), syncs newly delivered push tokens right away, avoids suppressing banners from background tabs, and trims blank lines from push previews.",
            "Stopping a session no longer sends a “reply finished” notification (on Mac or iPhone/iPad) or marks the session as an unread new reply.",
            "Sidequests (and work-thread reports) now gracefully wait for a main session's active turn to finish before sending their report through—overriding any queued messages and pausing queued auto-send so you can read the result and decide how to respond.",
            "Added an Activity tab to the Mac toolbar (⌘1, with a shortcut from the sidebar Activity header) showing Needs You, Working, New Replies, Queued, and Recent session cards in the left sidebar while keeping your current session open on the right.",
            "Replaced the Send Next, Send Now, Edit, and Remove buttons on queued messages with matching circular icon buttons (Return, Up Arrow, Pencil, and X) sized to match the composer's Send button on both Mac and iPhone/iPad.",
            "While a session is turning, the composer now shows the Queue icon on the right and queues your next prompt automatically (hold ⌘ or press ⌘↩ on Mac—or long-press on iPhone/iPad—to send immediately with the timer); when a session is idle, prompts send straight to the session even if queued messages are waiting.",
            "Added Desk Assistants on Mac and iPhone/iPad: create scoped Assistants (for a Studio, project, or General) with their own chat tucked inside the Desk, isolated memory folder, linked automations, contextual filter-bar controls, card provenance, and one-tap Mark Done suggestions (with one-click USAA Updates migration).",
            "Separated the New Chat (+) button on its own in the Mac window toolbar, moved the right-hand thread shelf toggle into the session header, removed the Issues button, and put a direct GitHub repo link inside the thread sidebar.",
            "Aligned the Mac composer's paperclip, mic, queue, and send icons cleanly with the text box centerline and the outer edges of the permissions and model bar below.",
            "When a session has queued messages, the composer now defaults to the Queue icon (Return queues directly; hold ⌘ or press ⌘↩ on Mac—or long-press on iPhone/iPad—to send immediately with the send-delay timer; press ⇧⌘↩ anytime on Mac to queue), and moved Stop Turn to the top right of the session header.",
            "Added a bottom-right globe shortcut icon on Mac session cards and rows that have Agent Browser tabs (matching the linked Studio icon), plus a top-right browser tabs icon button in every session window header.",
            "Moved Mac Agent Browser tabs and session-linked tab groups into a collapsible vertical sidebar on the left (with Session / All toggle, full readable group and tab titles, and a cleaner single-row address bar).",
            "Added session-linked Agent Browser tab groups on Mac and iPhone/iPad: tabs can be organized into collapsible colored groups linked to a chat session, filtered with a Session / All toggle, shared with that session's agent, and restored on demand after Chrome or your Mac restarts.",
            "Added a Queue button (clock icon, tinted with your Queued color; ⇧⌘↩ on Mac) right beside Send in the composer on Mac and iPhone/iPad so you can queue any message without sending it right away.",
            "Replaced the Recall & Edit and Send Now links under delayed-send messages with circular icon buttons to the right of the sending bubble (on both Mac and iPhone/iPad).",
            "Fixed the Mac Agent Browser's tab strip and toolbar (back, forward, reload, address bar, bookmarks, viewport fit, downloads, and pop-out Chrome) being painted over by the browser canvas on macOS.",
            "Added a floating Hide Keyboard button above the open keyboard (next to the scroll-down button when scrolled up) so you can see and dismiss the keyboard with one tap.",
            "Made the floating scroll-up (↑) and scroll-down (↓) buttons smaller (32pt circles with the same easy 44pt tap target) and wired them to also hide the keyboard.",
            "Images and GIFs now load automatically on iPhone and iPad without getting stuck on “Download” buttons: multi-image grids use a reliable static layout with exact aspect-ratio placeholders, fetch together in one batched request at Retina grid resolution, pre-warm on the Mac when a reply ends, prefetch in the background while you browse other chats, and pre-cache into the shared App Group cache with rich lock-screen notification previews when a push arrives.",
        ]),
        Day(id: "2026-12-06", changes: [
            "Unified shake-to-screenshot (Screenshot to Chatterbox) and long-press Mark Up onto the same review editor used for chat images, PDFs, and draft photos (dark canvas, individual right-panel Liquid Glass buttons, Pen with color-keyed notes, inline Comment pins, and Undo/Redo).",
            "Fixed animated GIFs (and other inline media/HTML previews) on iPhone/iPad getting stuck on “Couldn't load”: they no longer fail permanently when a view cancels mid-load or the Mac address switches to Tailscale, retry automatically, cache on disk, refresh when regenerated, and let you tap to retry.",
            "Separated each right-panel button in the iPhone/iPad image viewer (Notes, Previous/Next, Comment, and Pen) into its own individual Liquid Glass button.",
            "You can now define a combined Goal on any Desk task (right in the Desk ask box, when starting a new chat with Put on the Desk, via `desk track --goal` / `desk goal`, or by editing any open Desk card on Mac or phone); tasks added with a combined goal wait in To do for you instead of auto-starting on their own, and the goal shows across every column.",
            "Moved the Comment and Pen toggles in the iPhone/iPad image viewer out of the bottom bar and into the right-side toolbar panel so the bottom bar stays uncluttered.",
            "Asking an agent in an ongoing conversation to add the current work to the Desk now links that existing thread onto the Desk (`desk track`) instead of creating an unlinked task that auto-starts a duplicate thread.",
            "You can now tag any task on the Desk to a Studio or project right when adding it (or re-tag To do and On hold tasks, persisted across Mac and phone), and filter the whole Desk board by Studio/project tag with the new filter strip below the ask box.",
            "Aligned the linked Studio palette icon with the session title on Mac cards, and gave cards with a worktree/branch drift line proper bottom padding so it no longer touches the card border.",
            "Pixel art and small sprites on iPhone and iPad now render crisp with nearest-neighbor scaling (like CSS pixelated) in chats, galleries, and the image viewer (and when sending marked-up copies), and removed the floating instruction pill from the top of the image viewer.",
            "Agent Browser on the closed iPhone Duo now extends edge-to-edge across the right-side rail strip (removing the vertical black bar) and hides the status bar while open, keeping the top bar buttons clear of the top-right camera cutout.",
            "Idle sessions with queued messages no longer count as active/working or show a working spinner in Activity on iPhone and iPad—the rotating ring now only appears while the agent is actually working.",
            "Viewing images on iPhone and iPad now lets you swipe smoothly from image to image by default, with separate Comment and Pen toggles in the bottom bar to activate spot/area comments or colored freehand pen markup; when you draw markup, a corner pin appears that lets you add a comment for every unique color used so your markup carries full context when sent.",
            "Agent Browser on iPhone and iPad now uses the full width of the screen (tabs slide out from the Tabs button) and automatically tells headless Chrome you're viewing from mobile—matching your screen's proportions with mobile User-Agent and touch emulation so websites serve their mobile layout, with a one-tap Mobile/Desktop toggle in the top bar.",
            "Added a Send Next option for queued messages on both Mac and iPhone/iPad: tap Send Next while a turn is running to arm a queued prompt (or choose Send Next when submitting a new prompt) so it automatically starts right after the current turn finishes without interrupting it (tap Sending Next again to cancel).",
            "Queued messages and their card pills now use their own distinct color (defaulting to Teal) instead of the agent's color, and you can customize it under Settings → Appearance on both Mac and iPhone/iPad.",
            "Agent Browser on iPhone and iPad now shows the session's title with a drag handle above the URL bar (swipe down from the title to dismiss) and uses crisp white icons throughout.",
            "Submitting a new prompt when a session already has queued messages now asks whether to Do Now or Add to Queue (on both Mac and iPhone/iPad).",
            "Session cards and rows on iPhone/iPad and Mac now show a compact top-right clock + count pill when prompts are queued (agent-tinted while working, amber when finished and ready to send), and finished chats with queued prompts stay visible in Activity until handled.",
            "Tapping any web link on iPhone/iPad now offers Open in Agent Browser (and local Mac file/HTML links open straight in Agent Browser); on Mac, Agent Browser is now the top option in the link preview chooser.",
            "Fixed queued messages disappearing on Mac after a long turn (the background service now always sends every queued item alongside the transcript tail, and the queued tray stays pinned directly above the message box).",
            "Viewing an image from a multi-image series on iPhone and iPad now adds Previous and Next buttons so you can step through the series while zoomed in (keeping marks per image), and both Image Review and Mark Up now have Undo and Redo buttons for your marks.",
            "Activity counts on session cards and rows (Mac and iPhone/iPad) now show just the flame icon and number.",
            "Fixed What's New not opening on new installs (including multiple installs on the same day) by tracking the exact newest changelog entry seen and giving the sheet its own presentation host on Mac and iPhone/iPad.",
            "Replaced the Report a Problem button on iPhone and iPad top bars and the Duo rail with Usage, added Settings → ⋯ Menu Items to customize which shortcuts appear in the ⋯ menu, and added shake-to-screenshot so shaking your phone captures the current screen for Mark Up and drops it into the Chatterbox session.",
            "Queued messages now stay pinned at the bottom of the chat on Mac and iPhone/iPad (folding into a collapsible stack when there are two or more) and wait for you after a turn finishes instead of auto-sending, so you can Send, Send All, Edit, or Remove them.",
            "Fixed tab switching in mobile Agent Browser so in-flight frame polls no longer snap back to the old tab and background tabs render immediately on switch.",
            "Agent Browser on the phone has a visible left tab rail: expand for names and close buttons, switch tabs directly, or tap + for a new tab.",
            "Each Chatterbox session (Claude, Codex, and Gemini) now automatically gets its own dedicated Agent Browser tab while sharing persistent logins, and opening Agent Browser from a chat on Mac or iPhone/iPad jumps straight to that chat's tab.",
            "Fixed the sidebar header in portrait on an open iPhone Duo (and iPad) so the page title stays cleanly left-aligned with flat, evenly spaced New Chat, menu, and Feedback icons instead of colliding with a floating toolbar pill.",
        ]),
        Day(id: "2026-12-05", changes: [
            "Added a permanent Agent Browser globe icon right to the left of the provider icon in iOS chat headers, and responses can now include a reusable Open Agent Browser button (in ```actions blocks or chatterbox://browser links) that opens the browser directly on both Mac and iPhone/iPad.",
            "Matched the portrait Duo Agent Browser keyboard to the exact size, spacing, and 4-row ABC / 123 / #+= layout of the native iOS Duo keyboard, with a compact trackpad right below it.",
            "Agent Browser on the open Duo moves its address bar to the top and hides the clock and Wi-Fi while open, leaving more room for the page.",
            "Agent Browser in portrait on an open iPhone Duo now opens in laptop mode: the browser window fills the top half with a live pointer, and the bottom half becomes a full multi-touch Mac keyboard and glass trackpad (tap to click, 2-finger scroll and right-click, hold-to-drag, and Copy/Paste/AutoFill controls).",
            "The ↑ button in iPhone and iPad chats now jumps to the top of the response you are currently viewing and steps back through earlier turns one response at a time.",
            "Messages with multiple images on iPhone and iPad now display in a clean multi-column grid (2 columns for 2 or 4 images, up to 3 columns on wide screens) instead of stacking vertically.",
            "You can now view and control the Mac's persistent Agent Browser remotely from Chatterbox on iPhone and iPad (globe button on the Duo rail / Desk, or ⋯ → Agent Browser)—proxied securely over Wi-Fi and Tailscale with pinch-to-zoom, tap/scroll/paste/keyboard controls, tab switching, and zero idle overhead when closed.",
            "Added an embedded Agent Browser tab (globe button in the Mac toolbar or ⌥⌘B) to watch and control the persistent headless Chrome session right inside Chatterbox—with tabs, address bar, Saved Sites, Downloads, Fit-Window toggle, Floating Chat in the corner, and zero idle overhead when closed.",
            "Sidequests inside iOS Activity, Project, and Studio cards now show a smaller icon with the sidequest's title across the full card width, and adjacent cards in the same row stretch to match height.",
            "Moved the model icon and time since last turn right beside the project logo in the top header of session cards on Mac and iOS, making cards tighter and cleaner while keeping uniform row heights.",
            "Removed redundant \"New reply\" text from iOS Activity and Studio cards (the blue dot and bottom-right timestamp already show it) and kept card footers aligned with clean bottom padding.",
            "Projects on iPhone and iPad now show each project's logo or icon on cards and rows (matching the Mac), and automatic icon detection now finds more logo, app-icon, and favicon filenames.",
            "Made all session cards uniform in height across Projects, Pinned, Chats, and Studios (Mac and iOS): Studio sessions without images keep a subtle 16:9 stage with the Studio Project pill overlaid on top-left, and every non-Studio card shares an identical fixed-row height regardless of tags, links, or metadata.",
            "Redesigned Mac sidebar cards with a 28px project logo (or clean unboxed agent icon), tightened height with no dead space, hid idle grey status dots so active cards stand out, and aligned the Studio palette shortcut with the bottom-right timestamp.",
            "Removed descriptive preview text from all session cards on Mac and iOS, tightened card heights, and placed the time since last turn cleanly in the bottom right of every card.",
            "Projects linked to a Studio now appear first inside that Studio's sidebar and overview with a Studio Project badge, and opening one from inside the Studio keeps you in that Studio's sidebar.",
            "Fixed the very first delayed prompt in a brand-new Mac session not showing its countdown bubble until the timer expired.",
            "Account Usage on the Mac stacks accounts at full width, with usage windows side by side inside each card.",
            "You can now click and drag Studios in the Mac sidebar rail or Studios overview to set your own custom order (persisted across restarts and reflected on your iPhone too).",
            "Fixed delayed prompts on iOS failing with a CancellationError when the countdown finished.",
            "You can now edit Email draft and Draft cards right inside a session on Mac and iOS: click Edit to tweak the subject or body in place, Save (⌘↩ on Mac) to persist it in the chat across devices, and Copy Subject, Open in Mail, and Copy immediately use your edited text.",
            "Polished all four prompt-delay countdown animations on Mac and iOS: Trace border now builds inner opacity as it traces, Grow eases out to a 102% size and saturation bounce before settling, Loading bar uses a fluid wave fill with a completion glow, and Fade in softly rises into focus.",
        ]),
        Day(id: "2026-12-04", changes: [
            "Added selectable countdown animation styles for delayed prompts (Loading bar, Fade in 10%→100%, Trace border & fill, Grow to size, and Steady 50%) with a live preview in Settings on both Mac and iOS.",
            "Moved Working above New replies in the Mac sidebar Activity strip and menu bar panel so active sessions stay at the top instead of getting pushed below unread replies.",
            "Added an optional Delay sending prompts setting (Settings → Behavior on Mac, Settings → Sending on iOS) that holds each prompt in the session at 50% opacity for a configurable number of seconds so you can type a follow-up to combine with it, recall it to edit, or send it immediately.",
            "Fixed queued prompts (and returning sidequests) getting dropped after a background service restart: queued messages on Gemini and Codex now persist across restarts and run automatically as soon as the active turn finishes.",
            "You can now click (Mac) or tap (iOS) any pasted or attached image waiting in the message box to pin numbered notes or draw on it before sending, and you can now attach and send videos from Photos or Files on iOS.",
            "Reading a new reply on your phone now clears its unread New reply badge and Dock count on your Mac right away (and reading a reply on your Mac clears it on your phone too).",
            "Chatterbox starts in seconds after a restart, however many chats you have.",
            "Chatterbox's background Gemini usage check no longer opens a Google \"Choose an account\" sign-in tab in your browser every ten minutes when Antigravity can't read its saved login.",
        ]),
        Day(id: "2026-12-03", changes: [
            "Fixed images and PDFs bleeding between unrelated chats: turns no longer attach unmentioned files modified by other sessions in shared folders (such as sandbox chats, Studios, or Chatterbox's Attachments directory), and text-only turns skip local folder scans entirely.",
            "Selection buttons, choice chips, tabs, and action pills in replies and interactive A2UI cards now wrap cleanly onto new lines (and multi-line pills when needed) instead of truncating with `…`, so you always see the full text on both phone and Mac.",
            "You can now view, add, edit, scope, and remove Secrets & Accounts right from your phone (Settings → Secrets), with iOS Password Autofill support. Values save straight into your Mac's Keychain (write-only, never sent back to your phone) and are immediately available to background sessions and agent-browser.",
            "Agents now have a dedicated persistent browser (`agent-browser`, CLI and MCP) with its own saved Chrome profile on your Mac, automatic re-login from Chatterbox Secrets (including optional 2FA authenticator codes) without exposing passwords, and one-step visible handoff when a site asks for a CAPTCHA or SSO.",
            "Open work threads now appear as one-tap pills in a bar at the top of their front chat on both Mac and phone (showing their Working, Needs you, or Ready status), so you can jump straight into a work thread without opening the sidebar.",
            "Account Usage on Mac and phone now labels your active Primary Claude account (email and plan) directly, adds a master Enable EasyCLIProxy toggle (hiding rollover pool accounts when off and syncing cleanly between Mac, service, and phone), and adds a Switch Account button in Mac Settings → Claude Code & Codex that refreshes your login and restarts idle Claude sessions.",
            "Interactive A2UI cards now render reliably when a reply mixes multi-line and single-line JSON blocks, and recover from truncated `explicitList` typos inside `children` instead of falling back to raw JSON.",
        ]),
        Day(id: "2026-12-02", changes: [
            "Desk cards (Review, On hold, Needs you, and To do) now have a Sync button on both Mac and phone that asks an agent to check your email (including Sent Items) and ClickUp just for that task.",
            "Raised the output token limit for Amazon Ergo and other modern Bedrock models from 4,096 to 16,384 so long code edits don't cut off mid-file.",
            "Bedrock sessions now show the cloud icon in Bedrock's color across Activity cards, chat lists, Studio cards, and the Mac sidebar.",
            "Bedrock's model picker now hides Legacy and end-of-life models automatically, adds active on-demand models (like DeepSeek V3.2, Qwen3 Coder, Kimi K2.5, and Mistral Large 3), and gracefully strips unsupported image blocks so text-only Bedrock models like Amazon Ergo don't error when reading images.",
            "Bedrock now has its own customizable color under Settings → Appearance on both Mac and phone (defaulting to Amber), tinting Bedrock message bubbles, composer borders, and the header cloud icon.",
            "Amazon Bedrock is now a provider tab in the model picker on both Mac and phone, supporting Claude models natively and Amazon Nova, Llama, DeepSeek, and other Bedrock models through Chatterbox's local Bedrock bridge using your AWS CLI login.",
        ]),
        Day(id: "2026-12-01", changes: [
            "On the phone, the chat header's Session Settings button now shows just the model's logo instead of the full model and effort text, leaving more room for the chat title.",
            "Forking a Gemini chat now gives the fork its own separate Gemini session instead of sharing the original thread's memory, and previously shared threads are separated automatically.",
            "When the USAA automation checks ClickUp and Outlook (including Sent Items), it now checks every card in On hold and moves resolved ones back to Review or To do with their updated status.",
        ]),
        Day(id: "2026-11-30", changes: [
            "Gemini now has its own customizable color under Settings → Appearance on both Mac and phone, with its Cobalt swatch and a Gemini preview bubble on the Mac.",
        ]),
        Day(id: "2026-11-29", changes: [
            "Image-heavy sessions stay much smoother on Mac and phone: image caching and decoding run off the main thread, multi-image grids and sidebar previews decode at the size they actually draw, and off-screen phone images free memory until you scroll back.",
        ]),
        Day(id: "2026-11-25", changes: [
            "Interactive A2UI cards now recover from small JSON typos (like a dropped key or missing closing brace) instead of falling back to raw JSON on Mac and phone.",
            "Under a reply, \u{201C}Made this turn\u{201D} shows the pictures, videos, 3D models and PDFs the agent made while it worked, even when the reply only gave a link or didn't name them; web images, videos and PDFs a reply links are copied and shown too (Mac and phone).",
        ]),
        Day(id: "2026-11-24", changes: [
            "The always-on Desk checks USA Archery email in Outlook at 9, 12 and 3 on weekdays (Codex reads the Inbox, read-only), instead of reading Outlook's window all day; new requests land on the Desk as Suggested cards.",
            "Starting a Desk task (Mac and phone), its name is editable at the top of Start: the task and its new thread take the name you give it.",
            "An automation keeps one thread: each run (USAA Updates' checks included) continues the last run's thread instead of starting a new sidequest.",
            "On the phone's Desk, dragging up or down anywhere on a card scrolls the list; only a sideways swipe moves the card.",
            "Desk card notes are shorter: the Desk writes one sentence, and a card shows two lines (tap on the phone, or hover on the Mac, for the rest).",
            "What the always-on Desk finds now lands on the Desk as To do cards marked \u{201C}Suggested by the Desk\u{201D} (Mac and phone). They never start by themselves: Start approves one, delete it if it isn't needed.",
            "The always-on Desk keeps working when its reporting session (USAA Updates) is in a Studio; before, every new email failed. Outlook conversations are no longer counted twice.",
            "Account Usage in the Mac toolbar shows Gemini's 5-hour and weekly limits under Claude and Codex.",
            "In a Gemini chat on the Mac, the model button under the message box names the Gemini model and effort, not the Claude model the chat used before.",
            "Picking another agent's model while a reply runs now switches once the reply ends, with the model and effort you picked; before, the pick was lost.",
            "The Desk reads Outlook through Chatterbox Host, which already has Accessibility permission; if Outlook isn't on the Inbox, the Desk's note says what it's showing instead.",
        ]),
        Day(id: "2026-11-23", changes: [
            "The always-on Desk can read new USA Archery mail from Outlook (when it's open on the Inbox) if the account isn't in Apple Mail; it needs Chatterbox's background service allowed under Privacy & Security → Accessibility.",
            "A sidequest archives itself once its answer goes back to the session it came from (Mac and phone), instead of asking with Archive and Keep Open; send it a message to bring it back.",
            "On the phone, Session Settings in a Gemini chat now shows the effort levels for its model, so you can pick Low to Extra high as with Claude and Codex.",
            "A session counts as working whenever one of its sidequests, Sidechats or work threads is: its card and Activity row show the spinner at full brightness (Mac and phone).",
            "In the Mac sidebar's Activity, a sidequest that's still working shows a small spinner on its icon, as on the phone.",
            "On the Desk (Mac and phone), Complete is a green check at the right end of a Review card, and an On hold card has one Open button that takes it off hold and opens its session (Resume without opening is in its menu).",
        ]),
        Day(id: "2026-11-21", changes: [
            "Replies can now include native interactive A2UI cards—forms, pickers, tabs, progress bars, and native Swift Charts—that render directly on Mac and phone and send your choices back to the chat.",
            "A Gemini reply that gives its answer and then goes quiet (nothing running, nothing waiting on you) is closed after 3 minutes, so a message you sent meanwhile goes through instead of waiting as Queued.",
            "On the phone, background session-list refreshes skip re-downloading and redrawing when nothing has changed on the Mac, saving battery and data.",
            "Faster background service startup, smoother streaming replies with less disk churn, cached image thumbnails and session lists for the phone, and reliable Gemini reconnects if the background host answers slowly.",
            "In the phone's Activity, a sidequest that's still working shows a small spinner in its icon's top right corner, where the dot appears when it's done.",
            "The usage meter shows Gemini's 5-hour and weekly limits in Gemini chats on the Mac and in Usage on the phone, with the same 50/20/5% warnings as Claude and Codex.",
            "Gemini now shows interactive question cards on Mac and phone, and Settings → Tools discovers Gemini's MCP servers and skills and passes Chatterbox-added MCP servers into Gemini chats.",
            "On the phone's Chats, Projects and Studios cards, a session's sidequests, Sidechats and work threads are small icons inside its card (wrapping onto more lines as needed), so every card takes one column; tap an icon for its title and Open.",
            "In the phone's Activity, a session with sidequests takes one column like the other cards, its sidequests as small icons inside it.",
            "Stop always stops a Gemini reply: if Gemini doesn't answer within 10 seconds, Chatterbox ends the reply itself and restarts Gemini, keeping its conversation for your next message.",
            "Picking another agent's model while a reply runs no longer changes the current agent's model; the switch waits for the reply to end.",
        ]),
        Day(id: "2026-11-20", changes: [
            "On the phone's Desk, Check for updates sits beside the \u{201C}What needs doing?\u{201D} box, the update summary line is gone, and the top bar is more compact so more of the board fits on screen.",
            "On the phone's Desk, a card's Start, Link, Done and Remove stay on one line; in the open Duo's narrow columns, Link, Done and Remove become icons.",
            "Gemini is a third agent beside Claude and Codex, through Google's Antigravity CLI and your Google sign-in: pick it in the model picker (Mac and phone), File → New Gemini Chat, or Settings → Models. It edits files with your approval, resumes its sessions, and can take sidequests, work threads and automations.",
            "Open models on the PC are hidden from the model pickers for now; chats already on one keep it.",
            "On the closed phone, a session's sidebar slides in from the right instead of dropping from the top; tap the chat beside it or drag its left edge to close it.",
            "On an iPhone without the Duo's side rail, a session's name and model stay stacked in the middle of the bar, clear of the Back and menu buttons.",
            "On the phone, permissions in Session Settings and New Chat are one row of icons: the chosen one is highlighted, with its name and what it does shown with it.",
            "On the closed phone the model shows in the same colored pill as the open phone, and Session Settings titles Model inside its card like Effort.",
            "On the closed phone, a session's name sits on the left of its bar and the model on the right, and the sidebar button replaces the agent button (tap the model for Session Settings).",
            "An automation whose project chat was closed no longer retries every minute: it skips that run, says why in Automations, and tries again at its next time.",
            "The Desk's Check for updates works again after its routine was renamed: it remembers its ClickUp and Outlook routine whatever it's called.",
            "On the phone, an up arrow at the bottom left jumps to the start of the latest reply.",
            "On the phone, PDFs can show as spreads (two pages side by side, cover alone) from the book button at the top of the viewer.",
            "On the phone, the Mac's pressure warning is a small pill of its readings on its own row above search.",
            "On the open Duo, swipe right from the session sidebar's left edge to put it away.",
            "On the phone, Show on the Desk is a button beside Make Task (filled while on). On the open Duo, the session sidebar's button sits right of the model pill, and upright only one side panel opens at a time.",
            "On the phone, opening a session's sidebar puts the keyboard away.",
            "On the phone, a session's Notes show just your note (or Add a note), plus a link to its Studio's instructions.",
            "On the phone, a session's sidebar starts with Notes, then what it made, then Actions (its Desk task, Work Thread, Sidequest, Fork, and Rename, Restart, Pin, Archive and more), then Tools and Where. Swipe in from the right edge to open it.",
            "On the phone, a sidequest's bubble has Open, Archive and Delete as one row of icons.",
            "On the phone, tapping a picture in a chat opens it ready to comment: tap to add a note, with Draw, Save, Share and Copy in its bottom bar.",
            "Phone Feedback waits in the Chatterbox session's message box for you to send, instead of sending by itself.",
            "On the open Duo, list and cards buttons sit by the search field (on Activity, at the end of its active and new count). The phone's ••• menu has Usage again; Feedback has its own button.",
            "Phone feedback no longer attaches the image log.",
            "On the open Duo, the list's name sits at the left of its header, level with the session's name, and New Chat at the right.",
            "On the open Duo, search is a field at the top of the session list that scrolls away with it, instead of a button that opened off the edge of the screen.",
            "On the open Duo, a session's name sits at the left of its bar and the model is a pill at the right in the agent's color; tap the pill for Session Settings.",
            "On the phone, tapping the model line under a session's name (\u{201C}Opus 5.5 \u{00B7} High\u{201D}) opens Session Settings; the name still opens About. On the open Duo, the rail has a sidebar button that opens and closes the session's sidebar.",
            "On the open Duo, the side rail under the clock has buttons again: Back, ••• and Feedback in a session, ••• and Feedback otherwise. Its ••• has the session's items and the page's (Settings, Archived, layout), so there's no second ••• over the list.",
            "On the phone, marking up a picture or PDF puts each note in a bubble right where you tapped, and the picture keeps the whole screen; Review at the top lists every note and the overall note.",
            "On the phone, tapping a sidequest icon shows its short title and Open, not its whole instructions.",
            "A warning on your Mac and iPhone when Claude or Codex has 50%, 20% and then 5% of a usage limit left, with how fast you're using it and when it would run out.",
            "Usage limits now show your burn rate: how many percent an hour you're using and when it runs out at that pace (Mac: the context ring's popover; iPhone: Usage). Settings → Mobile notifications can turn the warnings off on the phone.",
        ]),
        Day(id: "2026-11-19", changes: [
            "On the phone, marking up a picture or PDF ends with Send, which sends your notes and the marked-up copies right away instead of leaving them in the message box.",
            "On the phone, when notes sit beside the picture (the open Duo, or a phone on its side), a button at the top hides the notes panel so the picture gets the whole width; placing a note brings it back.",
            "On the phone, pictures in a chat load when you come back to it, without scrolling or leaving and coming back again.",
            "On the Mac, double-click a session's name at the top of the chat to rename it; Return saves, Esc cancels.",
            "Settings → Diagnostics: a \u{201C}request timed out\u{201D} now says which session and what it was doing, and how long the background service really took.",
            "Mac sidebar: the Archive and Delete buttons on a temporary session no longer flicker when you move the pointer onto them.",
            "On the phone, a session's sidequests are a row of small icons at the top of the chat and under the session in a Studio, instead of a full row each; tap one for its task and Open.",
            "On the phone, Activity shows a session's sidequests and sidechats as small icons on its card; tap one for its title and Open.",
            "In the sidebar's Activity, a session's sidequests show as small icons beside its name instead of rows of their own; hover one to see its title, click to open it.",
            "On the Mac, a session's sidequests start as small bubbles in its corner; click one to open it.",
            "Mac sidebar: hover over a temporary session (a sidechat or sidequest) for Archive and Delete buttons at its right.",
            "Mac sidebar: Hide folds a session's sidechats and sidequests into one line (\"4 threads · 1 working\"); click it to open them again.",
            "Mac Activity: a new reply's dot is its model's color, and sidequests sit indented under the session that sent them.",
            "The Mac's session sidebar has Skills used: each skill the session has used (Claude's or Codex's), how many times, and when last.",
            "Closing Image Review with unsent notes (Esc or Cancel) asks before deleting them.",
            "Image Review on the Mac starts with numbered notes: click a spot (or drag an area) to add one. The pen is now a button above them, to switch on when you want to draw.",
            "The background service saves its state off its main thread, so it answers the app and phone promptly while replies stream.",
            "The Mac app uses much less CPU while replies stream: it's now an optimized build, and the sidebar no longer rescans every session's tags and the archive on each update.",
            "Desk card titles show in full, on as many lines as they need, instead of ending in an ellipsis.",
            "Link a thread on the Mac's Desk has a search box and shows at least five threads at a time.",
            "Desk columns on the Mac collapse to a narrow strip: empty ones by themselves, any column with the button in its header. Click a strip to open it.",
            "Review and On hold cards on the Desk are accordions: just the title and the buttons, until you tap the title to see the rest.",
            "Desk: \"Waiting for response\" when putting a card on hold (the Hold button on Review cards, and each card's menu). It sits in On hold with that label; long-press or right-click a held card to switch.",
            "Desk cards from ClickUp (or an email) show the task's status as a colored pill and a link that opens it there, on the Mac and the phone.",
        ]),
        Day(id: "2026-11-18", changes: [
            "Tapping Download on a phone image always starts it: it shows progress, the picture or an error, whatever else is going on.",
            "Images on the phone load the first time you open a session, without leaving and coming back.",
            "The \"This looks like … work\" banner is gone from chats on the Mac and the phone. Moving a session to a Studio is still in its menu.",
            "A session card on the Mac that's asking you something has a yellow border, instead of a bar down its side.",
            "Turning off Show Tag Pills on the Mac also hides the tags on session cards and sidebar rows.",
            "Activity on the phone puts a session's sidequests and Sidechats inside its card, as the other lists do.",
        ]),
        Day(id: "2026-11-17", changes: [
            "The Desk's Needs you shows only sessions on the Desk: ones with a task, their sidequests, and any you switch on with Show on the Desk (a session's Task menu on the Mac; its ⋯ menu or About on the phone).",
            "New Project on the phone: New Chat's \"Start in\" has New Project…, where you pick a Mac folder (or make a subfolder in it). From the Projects page, New starts there.",
            "Sidequests and automation runs on the phone are rows inside the card of the session that started them, like Sidechats and work threads.",
            "Touching the text of a Review or Needs you card on the phone no longer opens the session, so scrolling over it doesn't either. Use the card's Open button (permission and plan cards now have one).",
            "Review cards on the phone have smaller one-line buttons: Complete, Open and Hold.",
            "The Desk has the same desk-lamp icon on the Mac as on the phone.",
            "A pinned session on the Mac stays in its own list (its Studio, Projects or Chats) too, first and marked with a pin.",
        ]),
        Day(id: "2026-11-14", changes: [
            "Tapping Download on a phone image keeps the request running through visibility or address changes, and resumes it when you return to the app.",
            "Images on the phone have Download and Restart Download buttons, with a progress bar, percent and data transferred while they load.",
            "Projects on the phone show a solid rounded square with a star.",
            "A Studio's header on the phone has a New Session button for that Studio; its instructions moved to the ⋯ menu.",
        ]),
        Day(id: "2026-11-13", changes: [
            "New Chat from inside a Studio on the phone starts the session in that Studio.",
            "A finished sidequest no longer archives itself: its answer still goes back, and it asks \"Archive this sidequest?\" with Archive and Keep Open.",
            "Archived sessions on the phone: ⋯ → Archived lists them, newest first, with search; tap one to open it, or swipe to unarchive.",
            "An image still loading on the phone after a few seconds says so; tap it to start it over.",
            "Mark Up on the phone has a Comment mode: tap a spot to pin a numbered note. The picture goes with its pins, and the notes go in your message.",
            "What's New: this list, in Settings on the Mac and the phone, with a note after each update.",
            "Mark Up on the phone: pinch to zoom and pan with two fingers; a Pencil Only switch lets a finger move the page instead of drawing.",
            "Open Duo, portrait: the session list is a shelf over the chat (the button at the chat's top left, or swipe in from the left edge), so the chat gets the whole width.",
            "Open Duo: the chat's title and model show again, centered on its bar.",
            "Phone lists: the flame sits beside \"turns today\", sessions sit closer together, and search spans the column.",
            "Sessions can hand each other information: agents use `tell` to send another session a message or read its latest replies.",
            "Phone images load without backing out of the chat: a dead Mac address is skipped in seconds, loads restart on a working one, and old addresses are dropped.",
            "New Chat sits beside each list's title on the phone.",
            "The floating ⋯ pill is gone from the open Duo; a chat's actions are under About → Actions.",
        ]),
        Day(id: "2026-11-12", changes: [
            "Projects show an app symbol on the phone instead of a folder.",
            "The phone no longer freezes when scrolling up just after a chat opens.",
            "Secrets: saving a key asks for the background service's access right away, and agents are told when a saved key isn't readable yet.",
        ]),
        Day(id: "2026-11-11", changes: [
            "Each Studio has its own Tools: right-click a Studio → Tools…, or pick it in Settings → Tools.",
            "Make Project… on the Mac: right-click a loose chat to make it a project in a folder you choose.",
            "On hold on Review cards (Mac and phone), for when you're waiting on a response.",
        ]),
        Day(id: "2026-11-10", changes: [
            "Project issue boards for PlayCase Arcade games, on the Mac and the phone; agents file issues with `issue add`.",
            "The Mac's Session activity popover is gone from the toolbar.",
            "Images on the Mac zoom in when you view them.",
            "Fable 5.2 is in the model list.",
        ]),
        Day(id: "2026-11-09", changes: [
            "The phone's ⋯ menu is slimmer; Notifications, Appearance and Unpair are together in Settings.",
            "The Mac counts as overloaded only when CPU or memory stays over 95%.",
            "Desk tasks carry a Yes/No confidence, and Yes tasks start by themselves.",
        ]),
    ]

    /// Token identifying the newest entry already seen: "<day-id>\n<newest-change-text>".
    /// Older installs stored only "<day-id>" (e.g. "2026-12-06"); `since(_:)` handles both.
    static var latest: String {
        guard let first = days.first else { return "" }
        guard let top = first.changes.first else { return first.id }
        return "\(first.id)\n\(top)"
    }

    /// Unseen entries since `seen`, up to `limit` days.
    /// Tracks exact entries within a day so multiple installs on the same day each show their new lines.
    static func since(_ seen: String?, in days: [Day] = Self.days, limit: Int = 3) -> [Day] {
        guard let seen, !seen.isEmpty else {
            return Array(days.prefix(1))
        }
        let parts = seen.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let seenDate = String(parts[0])
        let seenTopLine = parts.count > 1 ? String(parts[1]) : nil

        var result: [Day] = []
        for day in days {
            if day.id > seenDate {
                result.append(day)
            } else if day.id == seenDate {
                if let seenTopLine {
                    if let idx = day.changes.firstIndex(of: seenTopLine) {
                        if idx > 0 {
                            result.append(Day(id: day.id, changes: Array(day.changes.prefix(idx))))
                        }
                    } else if !day.changes.isEmpty {
                        result.append(day)
                    }
                } else if day.id == days.first?.id, !day.changes.isEmpty {
                    // Legacy date-only marker matching today's day: show today once to migrate
                    // to per-entry tracking without missing same-day updates.
                    result.append(day)
                }
                break
            } else {
                break
            }
            if result.count >= limit { break }
        }
        return Array(result.prefix(limit))
    }

    /// The preference that remembers the newest entry already shown.
    static let seenKey = "changelogSeen"
}

/// The list, day by day: Settings → What's New.
struct ChangelogList: View {
    var days: [Changelog.Day] = Changelog.days
    var body: some View {
        List {
            ForEach(days) { day in
                Section(day.title) {
                    ForEach(day.changes, id: \.self) { change in
                        Text(LocalizedStringKey(change)).font(.callout).padding(.vertical, 2)
                    }
                }
            }
        }
        .accessibilityIdentifier("changelog")
    }
}

/// Shown once after an update brings new lines: what changed since the last one seen, with
/// the way to the full list. Closing it marks them seen.
struct WhatsNewNote: View {
    let days: [Changelog.Day]
    var seeAll: (() -> Void)? = nil
    let close: () -> Void
    @State private var showingAll = false

    private var displayedDays: [Changelog.Day] {
        showingAll ? Changelog.days : days
    }

    private var hasMore: Bool {
        !showingAll && displayedDays != Changelog.days
    }

    var body: some View {
        NavigationStack {
            ChangelogList(days: displayedDays)
                .navigationTitle("What's New")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) }
                    if let seeAll {
                        ToolbarItem(placement: .cancellationAction) { Button("See All", action: seeAll) }
                    } else if hasMore {
                        ToolbarItem(placement: .cancellationAction) { Button("See All") { showingAll = true } }
                    }
                }
        }
        #if os(macOS)
        .frame(width: 520, height: 460)
        .quitsWithNote()
        #endif
    }
}

#if os(macOS)
private extension View {
    /// Lets the app quit with the note still up. macOS refuses to quit under a sheet, so a note
    /// nobody had closed kept an update from reopening the app. Quitting doesn't mark it seen: it's
    /// back, with the update's own lines, when the app reopens.
    @ViewBuilder func quitsWithNote() -> some View {
        if #available(macOS 15.4, *) { presentationPreventsAppTermination(false) } else { self }
    }
}
#endif

extension View {
    /// The What's New note, once per update with new lines (the newest day on the first launch
    /// that has the list).
    func whatsNewNote(seeAll: (() -> Void)? = nil) -> some View { modifier(WhatsNewOnUpdate(seeAll: seeAll)) }
}

private struct WhatsNewOnUpdate: ViewModifier {
    var seeAll: (() -> Void)?
    @AppStorage(Changelog.seenKey, store: AppPreferences.defaults) private var seen = ""
    @State private var showing: [Changelog.Day]?
    @State private var checkedThisLaunch = false

    func body(content: Content) -> some View {
        content
            .background {
                // Dedicated presentation host so sibling .sheet / .fullScreenCover modifiers
                // on the root view (Mac ContentView, iOS ChatterboxTabs) never collide with it.
                Color.clear
                    .sheet(isPresented: Binding(get: { showing != nil }, set: { if !$0 { done() } })) {
                        WhatsNewNote(days: showing ?? [], seeAll: seeAll.map { action in { done(); action() } }, close: done)
                    }
            }
            .task {
                guard !checkedThisLaunch else { return }
                // Not in tests: a sheet over the app would hide what they tap. That's the phone's
                // UI tests, and the Mac's test harnesses, which run the app's views in a plain
                // executable (no .app bundle, with fresh preferences that never saw the note).
                if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_HOST"] != nil
                    || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                    || Bundle.main.bundleURL.pathExtension != "app" { return }
                // Wait briefly so the window / TabView finishes mounting before presenting.
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                checkedThisLaunch = true
                let new = Changelog.since(seen)
                if !new.isEmpty { showing = new }
            }
    }

    private func done() { seen = Changelog.latest; showing = nil }
}

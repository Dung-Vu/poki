# Poki Glossary

Poki is an iPhone assistant that operates the phone on its owner's behalf, paired with desktop tools that install it and let external agents control the device. This glossary defines each product concept once so code, documentation, issues, and agents use consistent terminology. The _vi UI_ line gives the Vietnamese name the app interface uses for that term.

## Products

**Poki**:
The personal assistant that operates the owner's iPhone, and the name of the overall product suite.
_Related_: Poki app, Poki MCP
_Avoid_: the bot, the robot
_vi UI_: Poki

**Poki app**:
The iPhone app where the owner chats with Poki and where Poki completes tasks across other apps without needing a computer.
_Related_: Poki Runner, Conversation
_Avoid_: iOS app, client, phone agent
_vi UI_: Ứng dụng Poki

**Poki Runner**:
An optional separate helper app that can carry out Poki's control of other apps. By default the Poki app does this itself.
_Related_: Automation session, Poki app
_Avoid_: runner app, test runner, automation helper
_vi UI_: Poki Runner

**Poki Setup**:
The Mac and Windows application that installs the Poki app on an iPhone and renews its Apple signature.
_Related_: Pairing, Renewal
_Avoid_: installer, setup app, desktop app
_vi UI_: Poki Setup

**Poki MCP**:
The local computer service that lets MCP clients, such as coding agents, view and control a connected iPhone or simulator.
_Related_: External agent, Device lease
_Avoid_: daemon, MCP server, bridge
_vi UI_: Poki MCP

**Poki Agent**:
The standalone terminal agent on a computer that can also respond through messaging channels.
_Related_: Messaging channel, Poki MCP
_Avoid_: CLI agent, terminal Poki
_vi UI_: Poki Agent

## Working on the iPhone

**Task**:
A single unit of work that the owner or an agent asks Poki to complete, such as ordering lunch or replying to a message.
_Related_: Step, Conversation
_Avoid_: job, request, command, to-do
_vi UI_: tác vụ

**Step**:
A single action Poki performs within a task, such as tapping a button, entering text, or opening an app.
_Related_: Task, Approval
_Avoid_: move, operation
_vi UI_: bước

**Conversation**:
A message thread between the owner and Poki, including all tasks executed within that thread.
_Related_: Task
_Avoid_: session, chat thread
_vi UI_: cuộc trò chuyện

**Sensitive step**:
A step that makes a payment, deletes data, sends a message, places a call, enters a password, or interacts with Wallet.
_Related_: Approval, Handoff
_Avoid_: dangerous action, risky step
_vi UI_: bước nhạy cảm

**Approval**:
The owner's explicit decision to allow or block a sensitive step before Poki performs it.
_Related_: Sensitive step, Auto-classifier, Operator approval
_Avoid_: confirmation, permission, consent
_vi UI_: phê duyệt

**Auto-classifier**:
An optional setting that lets the owner's chat model handle approvals on their behalf at a Permissive, Balanced, Strict or Ask All level.
_Related_: Approval, Activity log
_Avoid_: approval mode, auto-approve, AI approver
_vi UI_: tự động phân loại (Thoáng, Cân bằng, Chặt chẽ, Hỏi tất cả)

**Takeover**:
When the owner reclaims control of the iPhone from Poki during an active task. The owner can hand back control when ready for Poki to continue.
_Related_: Hand back, Handoff
_Avoid_: interrupt, pause
_vi UI_: tự điều khiển

**Handoff**:
When Poki stops at a step only the owner should do, such as paying, and gives the iPhone to the owner until they hand it back.
_Related_: Hand back, Sensitive step, Takeover
_Avoid_: takeover, escalation
_vi UI_: giao lại cho bạn

**Hand back**:
Returning control of the iPhone to Poki after a takeover or handoff so the task continues from where it paused.
_Related_: Takeover, Handoff
_Avoid_: resume, give back
_vi UI_: trả lại cho Poki

**Automation session**:
The active period during which Poki controls the iPhone to interact with other apps, indicated by a system banner in iOS.
_Related_: Poki Runner, Step
_Avoid_: session, test session
_vi UI_: phiên tự động hóa

**App capsule**:
An inline badge displaying an app's icon and name whenever Poki mentions that app in text.
_Related_: Conversation
_Avoid_: pill, chip, app tag
_vi UI_: nhãn ứng dụng

**Result card**:
A structured native card in a conversation that presents task outcomes, such as flight options, rather than plain text.
_Related_: Task, Suggestion card
_Avoid_: rich reply, widget
_vi UI_: thẻ kết quả

**Suggestion card**:
A proactive card Poki displays when a habit is due. It offers the usual action, a few alternatives, and a text field so the owner can start the task with one tap.
_Related_: Habit, Result card
_Avoid_: choice card, nudge, popup
_vi UI_: thẻ gợi ý

## Memory

**Memory library**:
Everything Poki keeps about its owner on the iPhone, in four kinds: memories, skills, habits and to-dos. Every agent operating the phone shares this library.
_Related_: Memory, Skill, Habit, To-do, Memory page
_Avoid_: memory store, brain, knowledge base
_vi UI_: kho ghi nhớ

**Memory**:
A single detail Poki remembers about the owner's preferences or personal context, such as dietary restrictions or a home address. Each memory is either global or tagged with a specific app.
_Related_: Global memory, App memory, Memory library
_Avoid_: note, fact, preference entry
_vi UI_: ghi nhớ

**Global memory**:
A memory without an app tag that Poki applies across all tasks. Global memories appear under About You on the Memory page.
_Related_: App memory, Rule, Your people
_Avoid_: always-on memory, core memory, permanent memory
_vi UI_: ghi nhớ chung

**App memory**:
A memory tagged with a specific app that Poki applies only when working inside that app.
_Related_: App tag, Global memory
_Avoid_: app note, app preference
_vi UI_: ghi nhớ theo ứng dụng

**App tag**:
The specific app associated with a memory, skill, or habit.
_Related_: App memory, Skill
_Avoid_: app label, category
_vi UI_: thẻ ứng dụng

**Rule**:
A locked global or app memory created by the owner that instructs Poki to always or never perform a specific behavior.
_Related_: Locked, Global memory
_Avoid_: policy, setting
_vi UI_: quy tắc

**Skill**:
A reusable procedure for one task in one app, saved after Poki completes that task, so Poki can repeat it in one go next time.
_Related_: App tag, Habit, Agent skill
_Avoid_: routine, flow, workflow, playbook, macro
_vi UI_: kỹ năng

**Agent skill**:
A packaged instruction set that teaches an external coding agent how to install or operate Poki. It belongs to the external agent rather than the on-device Memory library.
_Related_: Skill, External agent
_Avoid_: Poki skill, skill (on its own, when Skill could be meant)
_vi UI_: kỹ năng của agent

**Habit**:
A recurring action the owner takes around the same time in a specific app, linked to the supporting skill, relevant memories, and the reason Poki identified it.
_Related_: Skill, Suggestion card, Reason, Behavior log
_Avoid_: routine, pattern, schedule
_vi UI_: thói quen

**To-do**:
Something the owner has agreed to do, phrased as one sentence from the owner's side with a due time and the app it came from, which Poki reminds the owner about when it is due. To-dos are their own kind in the Memory library.
_Related_: Memory library, Your people, Task
_Avoid_: task, reminder, commitment
_vi UI_: việc cần làm

**Your people**:
Global memories about the people the owner refers to by name or relationship, such as "Mom", each linked to a contact with an address, a birthday, and the app the owner usually uses to reach them. They appear under About You on the Memory page.
_Related_: Global memory, To-do
_Avoid_: contacts, relationships, social graph
_vi UI_: người thân quen

**Source**:
How a memory or habit was created or updated, whether stated directly by the owner, learned during a conversation, discovered in a Dream, or edited manually.
_Related_: Reason, Locked
_Avoid_: origin, provenance
_vi UI_: nguồn

**Reason**:
The supporting evidence Poki displays for a habit or learned memory to show why Poki inferred it.
_Related_: Habit, Source
_Avoid_: basis, justification, explanation
_vi UI_: lý do

**Locked**:
The state of any item added or edited by the owner, allowing Poki to read the item while preventing automatic edits or merges.
_Related_: Rule, Source
_Avoid_: pinned, protected, frozen
_vi UI_: đã khóa

**Recent updates**:
A view on the Memory page listing the latest items Poki learned or modified, accessible by tapping "Memory updated" in a conversation.
_Related_: Memory page, Dream
_Avoid_: changelog, history, activity
_vi UI_: cập nhật gần đây

**Memory page**:
The dedicated screen in the Poki app where the owner views, edits, and deletes saved context, organized with About You at the top followed by individual apps.
_Related_: Memory library, Recent updates
_Avoid_: notes page, memory list
_vi UI_: trang Ghi nhớ

**Dream**:
An automated maintenance pass that runs overnight while the iPhone charges, analyzing the behavior log and recent tasks to add, update, or remove memories, habits, and skills. This name is not translated in any language.
_Related_: Behavior log, Habit, Recent updates
_Avoid_: Nightly review, consolidation, background review, sync
_vi UI_: Dream

**Screen history**:
The owner's private record on the iPhone of what was on screen and when, kept behind its own PIN.
_Related_: Screen observation, Behavior log
_Avoid_: activity log, screen recording, timeline
_vi UI_: lịch sử màn hình

**Screen observation**:
The background feature where Poki observes on-screen activity while the owner uses other apps, automatically ignoring excluded apps.
_Related_: Screen history, Excluded apps
_Avoid_: monitoring, surveillance, tracking
_vi UI_: quan sát màn hình

**Excluded apps**:
Apps omitted from screen observation to protect sensitive information, such as password managers, banking apps, and payment tools.
_Related_: Screen observation
_Avoid_: blocklist, private apps
_vi UI_: ứng dụng bị loại trừ

**Behavior log**:
A concise daily summary distilled from screen history that captures when the owner used an app and what they did inside it.
_Related_: Screen history, Dream, Habit
_Avoid_: activity log, usage log
_vi UI_: nhật ký hành vi

**Activity log**:
The chronological record of actions taken by agents on the iPhone and how each approval was resolved.
_Related_: Approval, Step
_Avoid_: behavior log, screen history, audit log
_vi UI_: nhật ký hoạt động

## Agents and connections

**External agent**:
An agent running outside the Poki app, such as a desktop coding agent, that controls the iPhone through Poki.
_Related_: Connector, Guest, Poki MCP
_Avoid_: outside agent, client, third-party agent
_vi UI_: agent bên ngoài

**Guest**:
An external agent while it is operating the iPhone, shown to the owner so they can stop it at any time.
_Related_: External agent, Takeover
_Avoid_: visitor, remote user
_vi UI_: khách

**Connector**:
The unique connection address an external agent uses to reach the iPhone through the owner's relay.
_Related_: Relay, External agent
_Avoid_: endpoint, MCP URL, integration
_vi UI_: trình kết nối

**Relay**:
A forwarding service on the internet, deployed by the owner, that routes requests from external agents to the iPhone when the phone is away from the computer.
_Related_: Connector, External agent
_Avoid_: proxy, tunnel, cloud server
_vi UI_: dịch vụ chuyển tiếp

**Local connection**:
The connection built into the Poki app that routes traffic back to the same iPhone, so Poki can reach the phone's developer services without another app.
_Related_: Loopback, External connection
_Avoid_: VPN, tunnel, built-in VPN
_vi UI_: kết nối cục bộ

**External connection**:
A compatible VPN or proxy app the owner already uses, set up to provide the loopback in place of the local connection.
_Related_: Loopback, Local connection
_Avoid_: third-party VPN, external VPN
_vi UI_: kết nối bên ngoài

**Loopback**:
The route back to the iPhone itself, provided by the local connection or an external connection. Poki requires an active loopback to tap and type.
_Related_: Local connection, External connection, Pairing
_Avoid_: localhost, VPN
_vi UI_: Loopback

**Voice bridge**:
A lightweight Mac utility that issues short-lived credentials for live voice sessions so the iPhone never stores persistent voice API keys.
_Related_: Poki app
_Avoid_: voice server, voice relay
_vi UI_: cầu nối giọng nói

**Messaging channel**:
An external chat platform, such as iMessage or Telegram, that the owner uses to communicate with Poki Agent.
_Related_: Poki Agent
_Avoid_: channel (on its own), gateway, provider
_vi UI_: kênh nhắn tin

**Device lease**:
Exclusive control of an iPhone or simulator granted to a single MCP session so multiple agents do not conflict.
_Related_: Poki MCP, External agent
_Avoid_: lock, reservation, claim
_vi UI_: none (Poki MCP only, English)

**Operator approval**:
Explicit confirmation given by the user at the computer before Poki MCP performs sensitive host or device actions, such as installing apps, opening links, or reading the clipboard.
_Related_: Approval, Poki MCP
_Avoid_: approval (on its own), permission
_vi UI_: none (Poki MCP only, English)

## Installing and updating

**Pairing**:
The trust that lets Poki, Poki Setup or Poki MCP reach the iPhone's developer services. It is made from a computer over USB, or on the iPhone itself on recent iOS versions.
_Related_: Poki Setup, Loopback
_Avoid_: linking, binding
_vi UI_: ghép nối

**Signing**:
The Apple code signature that authorizes the Poki app to run on an iPhone. Signatures created with a free Apple Account expire after seven days.
_Related_: Renewal, Poki Setup
_Avoid_: certificate, provisioning
_vi UI_: ký

**Renewal**:
Re-applying the Apple code signature to an installed Poki app before the current signature expires, from Poki Setup or from the Poki app itself.
_Related_: Signing, Poki Setup
_Avoid_: refresh, re-sign, reinstall
_vi UI_: gia hạn

**Release channel**:
The line of builds a Poki installation follows for updates, such as Beta.
_Related_: Poki Setup
_Avoid_: channel (on its own), track, ring
_vi UI_: kênh cập nhật

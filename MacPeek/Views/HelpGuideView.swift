import SwiftUI

struct HelpGuideView: View {
    let showsDismissButton: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredSections: [(category: HelpCategory, topics: [HelpTopic])] {
        let query = trimmedQuery.lowercased()
        return HelpCategory.allCases.compactMap { category in
            let topics = HelpCatalog.topics.filter { topic in
                guard topic.category == category else { return false }
                guard !query.isEmpty else { return true }
                return topic.matches(query: query)
            }
            return topics.isEmpty ? nil : (category, topics)
        }
    }

    var body: some View {
        Group {
            if showsDismissButton {
                NavigationStack {
                    guideList
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { dismiss() }
                            }
                        }
                }
            } else {
                guideList
            }
        }
    }

    private var guideList: some View {
        List {
            if filteredSections.isEmpty {
                ContentUnavailableView.search(text: trimmedQuery)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(filteredSections, id: \.category) { section in
                    Section(section.category.title) {
                        ForEach(section.topics) { topic in
                            NavigationLink {
                                HelpTopicDetailView(topic: topic)
                            } label: {
                                HelpTopicRow(topic: topic)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Help & Guide")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search features, gestures, tools…"
        )
        .autocorrectionDisabled()
    }
}

private struct HelpTopicRow: View {
    let topic: HelpTopic

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: topic.systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(topic.tint)
                .frame(width: 28, height: 28)
                .background(topic.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(topic.title)
                    .font(.subheadline.weight(.semibold))
                Text(topic.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct HelpTopicDetailView: View {
    let topic: HelpTopic

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: topic.systemImage)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(topic.tint)
                        .frame(width: 48, height: 48)
                        .background(topic.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(topic.title)
                            .font(.headline)
                        Text(topic.category.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                Text(topic.summary)
                    .font(.subheadline)
            }

            Section("Where to Find It") {
                Label(topic.location, systemImage: "mappin.and.ellipse")
                    .font(.subheadline)
            }

            Section("How to Use It") {
                ForEach(Array(topic.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(index + 1)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(topic.tint, in: Circle())
                            .padding(.top, 1)

                        Text(step)
                            .font(.subheadline)
                    }
                    .padding(.vertical, 2)
                }
            }

            if let tip = topic.tip {
                Section("Good to Know") {
                    Label(tip, systemImage: "lightbulb")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if topic.includesWebsiteLink {
                Section {
                    Link(destination: StreamConstants.websiteURL) {
                        Label("Visit macpeek.enigmare.xyz", systemImage: "arrow.up.right.square")
                    }
                }
            }
        }
        .navigationTitle(topic.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private enum HelpCategory: String, CaseIterable, Identifiable {
    case setup
    case screen
    case files
    case audio
    case tools
    case security
    case troubleshooting

    var id: String { rawValue }

    var title: String {
        switch self {
        case .setup: return "Getting Started & Setup"
        case .screen: return "Screen & Gestures"
        case .files: return "Files & Search"
        case .audio: return "Audio"
        case .tools: return "Mac Tools"
        case .security: return "Security & Unlock"
        case .troubleshooting: return "Troubleshooting"
        }
    }
}

private struct HelpTopic: Identifiable {
    let id: String
    let category: HelpCategory
    let title: String
    let summary: String
    let location: String
    let steps: [String]
    let tip: String?
    let systemImage: String
    let tint: Color
    let keywords: [String]
    let includesWebsiteLink: Bool

    init(
        id: String,
        category: HelpCategory,
        title: String,
        summary: String,
        location: String,
        steps: [String],
        tip: String? = nil,
        systemImage: String,
        tint: Color,
        keywords: [String] = [],
        includesWebsiteLink: Bool = false
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.summary = summary
        self.location = location
        self.steps = steps
        self.tip = tip
        self.systemImage = systemImage
        self.tint = tint
        self.keywords = keywords
        self.includesWebsiteLink = includesWebsiteLink
    }

    func matches(query: String) -> Bool {
        if title.lowercased().contains(query) { return true }
        if summary.lowercased().contains(query) { return true }
        if location.lowercased().contains(query) { return true }
        if category.title.lowercased().contains(query) { return true }
        if steps.contains(where: { $0.lowercased().contains(query) }) { return true }
        if let tip, tip.lowercased().contains(query) { return true }
        return keywords.contains(where: { $0.lowercased().contains(query) })
    }
}

private enum HelpCatalog {
    static let topics: [HelpTopic] = [
        // MARK: Getting Started & Setup
        HelpTopic(
            id: "install-host",
            category: .setup,
            title: "Install MacPeek Host",
            summary: "Put the companion menu-bar app on your Mac so MacPeek can connect to it.",
            location: "On your Mac → Applications folder",
            steps: [
                "Download MacPeek Host from macpeek.enigmare.xyz.",
                "Move MacPeekHost.app into your Mac's Applications folder and open it.",
                "Look for the MacPeek icon in your Mac's menu bar at the top right."
            ],
            tip: "MacPeek Host starts listening right away whenever it opens or your Mac restarts.",
            systemImage: "macbook.and.iphone",
            tint: .blue,
            keywords: ["install", "download", "host", "mac", "setup", "menu bar", "start"],
            includesWebsiteLink: true
        ),
        HelpTopic(
            id: "mac-permissions",
            category: .setup,
            title: "Grant Mac Permissions",
            summary: "Two macOS permissions let you see your screen and move the cursor.",
            location: "Mac → System Settings → Privacy & Security",
            steps: [
                "Enable Screen Recording for MacPeek Host so your Mac screen streams smoothly.",
                "Enable Accessibility for MacPeek Host so trackpad movement, clicks, scrolling, and typing work.",
                "If macOS asks you to restart MacPeek Host after toggling a permission, click Quit & Reopen."
            ],
            tip: "If the screen connects but clicks don't move anything, Accessibility is usually the missing permission.",
            systemImage: "hand.raised",
            tint: .orange,
            keywords: ["permission", "screen recording", "accessibility", "privacy", "click not working", "blank"]
        ),
        HelpTopic(
            id: "pair-qr",
            category: .setup,
            title: "Pair Your iPhone Once",
            summary: "Link your iPhone and Mac securely with a quick QR code scan.",
            location: "Home screen → Scan QR button at top right",
            steps: [
                "Click MacPeek Host in your Mac's menu bar and choose Pair New Device.",
                "In MacPeek on your iPhone, tap the Scan QR button.",
                "Point your camera at the QR code on your Mac screen.",
                "After pairing, your Mac appears on the home list and reconnects automatically next time."
            ],
            tip: "Pairing saves a private 256-bit key in your Keychain, so you only need to scan once.",
            systemImage: "qrcode.viewfinder",
            tint: .indigo,
            keywords: ["pair", "qr", "connect", "pin", "link", "first time", "setup"]
        ),
        HelpTopic(
            id: "tailscale",
            category: .setup,
            title: "Use MacPeek Away from Home",
            summary: "Connect over mobile data or another Wi-Fi network without router setup.",
            location: "Home screen → + button (add manually)",
            steps: [
                "Install Tailscale on both your Mac and iPhone, and sign into the same account.",
                "Turn Tailscale on for both devices.",
                "Tap + in MacPeek and enter your Mac's Tailscale IP (100.x.y.z) with port 5910."
            ],
            tip: "You only need one card: pair on home Wi-Fi once, then add your Mac's Tailscale IP in Edit → Host. At home MacPeek uses fast Local Wi-Fi; outside it automatically switches to Tailscale (and remembers your pairing key even if a connection times out).",
            systemImage: "network",
            tint: .teal,
            keywords: ["remote", "internet", "away", "travel", "outside", "cellular", "tailscale", "vpn", "ip", "5910", "auto switch", "lte"]
        ),
        HelpTopic(
            id: "host-menu-bar",
            category: .setup,
            title: "Launch at Login & Mac Menu Bar",
            summary: "Keep MacPeek Host ready automatically every time you turn on your Mac.",
            location: "Mac menu bar → MacPeek icon",
            steps: [
                "Click the MacPeek icon in your Mac's menu bar.",
                "Turn on Launch at Login so MacPeek Host starts automatically after a reboot (if macOS asks, approve it in System Settings → General → Login Items).",
                "From the same menu you can also toggle Keep Mac Awake, toggle Allow Remote Terminal, tap Refresh Status, or Quit MacPeek Host."
            ],
            tip: "If a remote Terminal session is currently open, an orange 'Terminal session active' dot appears right under Allow Remote Terminal.",
            systemImage: "menubar.rectangle",
            tint: .indigo,
            keywords: ["launch at login", "startup", "auto start", "menu bar", "refresh status", "quit host", "login items", "mac host"]
        ),
        HelpTopic(
            id: "manage-saved-macs",
            category: .setup,
            title: "Edit, Wake & Remove Saved Macs",
            summary: "Update a saved Mac's name or address, wake it up, or unlink devices you no longer use.",
            location: "Home screen → Swipe left on a saved Mac card",
            steps: [
                "Swipe left on any saved Mac on the home screen to see Edit, Wake, and Remove.",
                "Tap Edit to rename it or update its IP address or port.",
                "Tap Remove to delete it from your iPhone.",
                "To revoke a phone on your Mac's side, click MacPeek Host in the menu bar → Paired Devices → Revoke."
            ],
            tip: "Revoking a phone immediately stops it from reconnecting until you scan a fresh QR code.",
            systemImage: "slider.horizontal.3",
            tint: .gray,
            keywords: ["edit", "rename", "remove", "delete", "unpair", "revoke", "saved mac", "swipe", "ip", "forget"]
        ),

        // MARK: Screen & Gestures
        HelpTopic(
            id: "trackpad-mode",
            category: .screen,
            title: "Trackpad Mode",
            summary: "Control your Mac like a real laptop trackpad with clicks, dragging, and scrolling.",
            location: "Default view when connected to your Mac",
            steps: [
                "Slide one finger on the trackpad to move your Mac's cursor.",
                "Tap the trackpad (or press Left) to click, and press Right for a right-click.",
                "Hold Left and drag on the trackpad to highlight text or move windows.",
                "Slide two fingers up or down on the trackpad to scroll, or tap with two fingers to right-click.",
                "Pinch on the Mac display to zoom in, and drag with one finger to pan around the zoomed view."
            ],
            tip: "In Landscape, you can pick whether the trackpad sits on the right or left inside Settings → Display → Orientation. To reverse scroll direction across the trackpad, display, and floating wheel, toggle Settings → Controls → Natural Scrolling.",
            systemImage: "rectangle.bottomhalf.inset.filled",
            tint: .blue,
            keywords: ["trackpad", "mouse", "cursor", "click", "right click", "drag", "scroll", "natural scroll", "reverse scroll", "direction", "zoom", "pinch"]
        ),
        HelpTopic(
            id: "touch-mode",
            category: .screen,
            title: "Full-Screen Touch Mode & Scroll Wheel",
            summary: "Hide the trackpad completely and steer the cursor right on the full-screen display.",
            location: "Session Settings → Display → Full-Screen Touch Mode",
            steps: [
                "Turn on Full-Screen Touch Mode to expand your Mac display across the whole screen.",
                "Slide one finger anywhere on the display to steer the Mac cursor smoothly.",
                "Tap with one finger to left-click immediately, double-tap within a moment to double-click, press and hold (~0.35 s) then drag to select text or move windows, and tap with two fingers to right-click.",
                "Drag with two fingers to scroll, or pinch with two fingers to zoom in and out.",
                "Use the floating pill on the right edge: drag the animated scroll wheel up or down, tap the keyboard icon to type, or tap the trackpad icon to switch back."
            ],
            tip: "When you turn your phone sideways in Touch Mode, the top bar hides automatically so you get an even bigger view. Tap the small down arrow at the top right to bring it back anytime.",
            systemImage: "hand.point.up.left",
            tint: .purple,
            keywords: ["touch", "full screen", "fullscreen", "landscape", "scroll wheel", "wheel", "pill", "floating", "gesture", "hide trackpad", "select text", "highlight", "drag"]
        ),
        HelpTopic(
            id: "stream-quality",
            category: .screen,
            title: "Stream Quality & Lag Control",
            summary: "Balance sharpness and responsiveness — automatically lighter over Tailscale and mobile data.",
            location: "Session Settings → Display → Stream Quality",
            steps: [
                "Leave Stream Quality on Auto for the best balance: full 60 fps on home Wi-Fi and a lighter, responsive 30 fps stream over Tailscale.",
                "Pick High for maximum sharpness (1920px • 60 fps • 12 Mbps), Balanced for smooth remote use (1280px • 30 fps • 3 Mbps), or Data Saver for weak mobile connections (960px • 24 fps • 1.2 Mbps).",
                "Changes apply live without disconnecting — MacPeek automatically drops stale frames when your network slows down so latency stays low."
            ],
            tip: "If you ever see lag on mobile data or hotel Wi-Fi, switch to Balanced or Data Saver right inside Session Settings.",
            systemImage: "speedometer",
            tint: .orange,
            keywords: ["quality", "lag", "slow", "delay", "fps", "bitrate", "resolution", "data saver", "balanced", "high", "auto", "tailscale", "bandwidth"]
        ),
        HelpTopic(
            id: "cursor-settings",
            category: .screen,
            title: "Cursor Size, Speed & Color",
            summary: "Make the pointer bigger, faster, or easier to spot on your iPhone without touching your Mac's settings.",
            location: "Session Settings → Display → Cursor",
            steps: [
                "Open Session Settings (gear icon) → Display → Cursor.",
                "Pick a Size: Normal (real Mac cursor), Large (1.5×), or Extra Large (2.2×).",
                "Adjust the Speed slider (0.5× to 2.0×) — works in both Trackpad Mode and Full-Screen Touch Mode.",
                "Choose a Color (Classic Black, High-Contrast White, Neon Yellow, Bright Cyan, or Electric Violet) and Extra High-Contrast Outline, checking the live dark/light Preview at the top.",
                "Tap Save in the top-right corner to apply your changes, or tap Back to discard tweaks."
            ],
            tip: "When using Large or Extra Large, MacPeek hides the real captured Mac cursor so you never see two pointers, and restores it automatically on Normal or disconnect.",
            systemImage: "cursorarrow",
            tint: .yellow,
            keywords: ["cursor", "pointer", "arrow", "mouse", "size", "large", "big", "speed", "sensitivity", "slow", "fast", "color", "contrast", "yellow", "cyan", "violet", "outline"]
        ),
        HelpTopic(
            id: "screenshot-gesture",
            category: .screen,
            title: "Take a Mac Screenshot",
            summary: "Grab a clean screenshot of your Mac screen without opening Settings.",
            location: "Live Mac display (3-finger swipe down)",
            steps: [
                "Place exactly three fingers directly on the live Mac display.",
                "Swipe down to capture the screen — you'll see a brief camera flash.",
                "Preview the screenshot right away: tap ✓ to save or share it, or ✕ to discard it."
            ],
            tip: "This gesture only works on the Mac display itself (never on the trackpad) and strictly requires three fingers so normal 1-, 2-, or 4-finger touches won't trigger it by accident.",
            systemImage: "camera.viewfinder",
            tint: .pink,
            keywords: ["screenshot", "screen shot", "capture", "snap", "photo", "picture", "three finger", "3 finger", "swipe down"]
        ),
        HelpTopic(
            id: "orientation-lock",
            category: .screen,
            title: "Auto-Orientation & Rotation Lock",
            summary: "Let MacPeek rotate naturally with your phone, or lock it to Portrait or Landscape.",
            location: "Session Settings → Display → Orientation",
            steps: [
                "Open Session Settings (gear icon) → Display → Orientation.",
                "Choose Auto to follow how you hold your phone, or lock it to Portrait or Landscape.",
                "If you use Landscape with the trackpad, pick which side it sits on.",
                "Tap Save to apply immediately without interrupting your screen."
            ],
            tip: "If the screen ever feels slightly zoomed in after rotating, tap Settings → Display → Fit Screen. You can also tap Hide Top Bar there in either Trackpad Mode or Touch Mode, and pull it back with the small ⌄ arrow at the top right.",
            systemImage: "rotate.right",
            tint: .cyan,
            keywords: ["rotate", "rotation", "orientation", "portrait", "landscape", "auto", "lock", "sideways", "fit screen", "trackpad side", "hide top bar", "top bar", "full screen"]
        ),
        HelpTopic(
            id: "keyboard-shortcuts",
            category: .screen,
            title: "Keyboard & Modifier Key Bar",
            summary: "Type straight into your Mac and press shortcuts like Command+C, ⌘Tab, or Escape.",
            location: "Keyboard button on the trackpad or floating pill, plus Settings → Controls",
            steps: [
                "Tap the keyboard button to bring up your iPhone keyboard — the Modifier Key Bar (⌘, ⌥, ⌃, ⇧, Esc, Tab, arrows, ⌫, ↩) opens automatically right above it.",
                "Press Return to finish and tuck both away, or tap anywhere on the display.",
                "Turn on Settings → Controls → Modifier Key Bar (or the Key Bar tile in Quick Controls) if you want to pin it open without the keyboard.",
                "The bar also includes one-tap shortcuts for ⌘Tab, ⌘Space, ⌘W, ⌘R, and Paste from your iPhone clipboard."
            ],
            tip: "Modifier keys stay armed for your next key tap and clear automatically afterward.",
            systemImage: "keyboard",
            tint: .gray,
            keywords: ["keyboard", "type", "typing", "command", "ctrl", "option", "shift", "esc", "tab", "shortcut", "paste", "clipboard", "cmd+tab", "spotlight", "close tab", "refresh"]
        ),

        // MARK: Files & Search
        HelpTopic(
            id: "upload-files",
            category: .files,
            title: "Upload Files, Photos & Videos",
            summary: "Send items from your iPhone straight into any folder inside your Mac home directory.",
            location: "Session Settings → Files → Upload",
            steps: [
                "Open Session Settings (gear icon) → Files → Upload.",
                "Choose the destination folder on your Mac (Downloads is the default).",
                "Pick photos, videos, or any file from your iPhone — transfer starts right away.",
                "Watch the progress pill at the top of the screen, or tap ✕ on it to cancel."
            ],
            tip: "Photos and files keep their real names and are verified automatically so nothing arrives corrupted.",
            systemImage: "arrow.up.doc",
            tint: .blue,
            keywords: ["upload", "send", "photo", "video", "image", "pdf", "file", "transfer", "iphone to mac"]
        ),
        HelpTopic(
            id: "download-files",
            category: .files,
            title: "Download Files from Your Mac",
            summary: "Browse your Mac folders in real time and save files right to your iPhone.",
            location: "Session Settings → Files → Download",
            steps: [
                "Open Session Settings (gear icon) → Files → Download.",
                "Browse folders inside your Mac home directory (Desktop, Documents, Downloads, and more).",
                "Tap any file you want to bring over and confirm the download prompt.",
                "Once finished, save it to Files, Photos, or share it with another app."
            ],
            tip: "You can tap ✕ on the top progress pill anytime to cancel a large download.",
            systemImage: "arrow.down.doc",
            tint: .green,
            keywords: ["download", "save", "browse", "explorer", "mac to iphone", "file", "transfer", "folder"]
        ),
        HelpTopic(
            id: "peek-preview",
            category: .files,
            title: "Long-Press to Peek Preview",
            summary: "Quickly inspect images, videos, or documents without losing your place in the folder.",
            location: "Session Settings → Files → Download",
            steps: [
                "Press and hold on any file in the folder browser.",
                "A floating preview opens right in the middle of the screen.",
                "Lift your finger — the preview stays up so you can take a good look.",
                "Tap anywhere outside the preview to close it and stay right where you were."
            ],
            tip: "Remember the shortcut: long-press to peek, normal tap to download.",
            systemImage: "eye",
            tint: .purple,
            keywords: ["preview", "peek", "long press", "hold", "look", "view", "image", "thumbnail", "quick look"]
        ),
        HelpTopic(
            id: "new-folder",
            category: .files,
            title: "Create a New Folder",
            summary: "Organize uploads and downloads directly on your Mac without touching Finder.",
            location: "Inside Upload destination picker or Download browser",
            steps: [
                "Navigate to the folder where you want to add a subfolder.",
                "Tap the New Folder button in the toolbar.",
                "Type a name and confirm — it appears immediately on your Mac."
            ],
            tip: "For safety, file browsing stays strictly inside your Mac home folder and skips hidden system folders like .ssh or Library.",
            systemImage: "folder.badge.plus",
            tint: .orange,
            keywords: ["new folder", "create folder", "mkdir", "organize", "directory"]
        ),
        HelpTopic(
            id: "spotlight-search",
            category: .files,
            title: "Search Files & Jump to Folders",
            summary: "Find any file or folder in your Mac home directory in seconds using Spotlight.",
            location: "Session Settings → Files → Download → Search bar",
            steps: [
                "Open the Download browser and type a name into the search bar at the top.",
                "Matching Folders and Files show up right away.",
                "Tap a folder to open it, or tap Show Folder (or swipe on a file) to jump straight to where that file lives."
            ],
            tip: "Search only looks inside your personal home folder so system junk stays out of your results.",
            systemImage: "magnifyingglass",
            tint: .teal,
            keywords: ["search", "find", "spotlight", "locate", "show folder", "where is", "file", "folder"]
        ),
        HelpTopic(
            id: "manage-files",
            category: .files,
            title: "Rename, Duplicate & Delete Files",
            summary: "Organize files and folders right from your iPhone in both folder browsing and search results.",
            location: "Session Settings → Files → Download → ⋯ menu",
            steps: [
                "Open the Download browser and navigate to a folder or search for an item.",
                "Tap the ⋯ button on the right edge of any file or folder row.",
                "Pick Rename to give it a new name, Duplicate to create a Finder-style copy, or Move to Trash to remove it safely."
            ],
            tip: "Move to Trash sends items to your Mac's recoverable Trash — nothing is permanently deleted, and hidden system folders stay protected.",
            systemImage: "ellipsis.circle",
            tint: .red,
            keywords: ["rename", "duplicate", "copy", "delete", "trash", "remove", "manage", "organize", "menu", "file", "folder"]
        ),

        // MARK: Audio
        HelpTopic(
            id: "mac-audio",
            category: .audio,
            title: "Stream Mac Audio to Your iPhone",
            summary: "Listen to whatever is playing on your Mac straight through your iPhone or AirPods.",
            location: "Speaker button in the top bar, or Session Settings → Audio",
            steps: [
                "Tap the speaker icon at the top right while connected to start listening.",
                "Tap it again anytime to stop streaming audio.",
                "If you switch to another app on your iPhone, your Mac unmutes right away — and when you come back, MacPeek resumes audio automatically."
            ],
            tip: "Great for watching a video or checking a call on your Mac from across the room.",
            systemImage: "speaker.wave.2.fill",
            tint: .indigo,
            keywords: ["audio", "sound", "listen", "speaker", "volume", "music", "video", "airpods", "headphones"]
        ),
        HelpTopic(
            id: "mute-mac-speakers",
            category: .audio,
            title: "Mute Mac Speakers While Listening",
            summary: "Keep sound private on your iPhone instead of playing out loud on your Mac.",
            location: "Session Settings → Audio → Mute Mac Speakers",
            steps: [
                "Open Session Settings → Audio.",
                "Turn on Mute Mac Speakers if you only want audio on your iPhone.",
                "Turn it off if you want sound playing on both devices."
            ],
            tip: "Even if MacPeek closes unexpectedly, your Mac automatically restores its speakers.",
            systemImage: "speaker.slash.fill",
            tint: .gray,
            keywords: ["mute", "quiet", "silent", "speakers", "private", "audio", "both devices"]
        ),

        // MARK: Mac Tools
        HelpTopic(
            id: "apps-switcher",
            category: .tools,
            title: "Mac Apps Switcher & Launcher",
            summary: "See what's open, jump right to an app, launch anything installed, or quit frozen apps.",
            location: "Grid icon in the top bar (next to speaker), or Settings → Tools → Apps",
            steps: [
                "Tap the 4-square grid icon in the top bar to open Apps.",
                "Use the collapsible Open and All Apps sections — or type in the search bar — to find an app quickly.",
                "Tap any app to switch to it or launch it; the sheet closes automatically so you see it right away.",
                "Tap ⋯ (or swipe left) on a running app to Quit or Force Quit it."
            ],
            tip: "App icons load smoothly in the background and stay cached so opening the list feels snappy.",
            systemImage: "square.grid.2x2",
            tint: .blue,
            keywords: ["apps", "switch", "open", "launch", "quit", "force quit", "close app", "dock", "finder"]
        ),
        HelpTopic(
            id: "native-terminal",
            category: .tools,
            title: "Native Terminal",
            summary: "Run real commands on your Mac in a clean, Face ID–protected shell.",
            location: "Session Settings → Tools → Terminal",
            steps: [
                "Open Session Settings → Tools → Terminal and confirm with Face ID.",
                "Type commands in the input field and tap Send, or use quick keys like Ctrl+C, Ctrl+D, Tab, Esc, arrows, and Clear.",
                "Tap the Copy button at the top right to copy output, or open the ⋯ menu to Restart Shell, Clear Output, or make text larger or smaller.",
                "Leaving MacPeek clears the terminal and re-locks it automatically."
            ],
            tip: "You can turn off Remote Terminal directly from the MacPeek Host menu bar on your Mac whenever you want — and while a shell is open, your Mac shows an orange 'Terminal session active' indicator.",
            systemImage: "terminal",
            tint: .green,
            keywords: ["terminal", "shell", "command", "cli", "zsh", "bash", "code", "ssh", "ctrl+c", "face id", "copy", "font size", "larger text", "restart shell"]
        ),
        HelpTopic(
            id: "system-monitor",
            category: .tools,
            title: "System Monitor",
            summary: "Check your Mac's live CPU, memory, free storage, battery, and heaviest apps.",
            location: "Session Settings → Tools → System",
            steps: [
                "Open Session Settings → Tools → System.",
                "Check the overview card for live CPU usage, memory, remaining storage, and battery status.",
                "Review apps sorted by memory — helper processes are grouped under the main app name so it's easy to read.",
                "Toggle Show Background Processes if you want to inspect system helpers too, or swipe to Force Quit a stuck app."
            ],
            tip: "MacPeek prevents accidentally force-quitting itself or protected system processes. Tap the Storage row to inspect your biggest folders and safely free space.",
            systemImage: "gauge.with.dots.needle.33percent",
            tint: .orange,
            keywords: ["system", "monitor", "cpu", "ram", "memory", "storage", "disk", "battery", "charging", "slow", "freeze", "force quit"]
        ),
        HelpTopic(
            id: "clipboard-history",
            category: .tools,
            title: "24-Hour Clipboard History",
            summary: "Look back at text, links, and images you copied over the last 24 hours without losing older copies.",
            location: "Session Settings → Tools → Clipboard (or add Clipboard to Quick Controls)",
            steps: [
                "MacPeek Host quietly watches your Mac clipboard every 2 seconds in the background — even when you haven't opened MacPeek.",
                "Open Clipboard to filter by All, Text, Links, or Images, or search right from the top bar.",
                "Tap any card to copy it straight back; tap Show more on long text to expand in place, or View all / long-press for full view and Delete.",
                "Use the top-right ⋯ menu to Refresh or Clear All History."
            ],
            tip: "Everything expires automatically after 24 hours, stays locally on your Mac (never synced to iCloud), and skips password-manager copies marked concealed.",
            systemImage: "doc.on.clipboard",
            tint: .cyan,
            keywords: ["clipboard", "history", "paste", "copy", "copied", "vault", "24 hours", "links", "images", "clear", "previous"]
        ),
        HelpTopic(
            id: "quick-controls",
            category: .tools,
            title: "Quick Controls Overlay",
            summary: "Float a customizable frosted-glass grid of shortcuts, volume, media, and settings toggles over your Mac screen.",
            location: "Controls button (top bar, next to Apps) • Customize in Settings → Tools → Mac Controls",
            steps: [
                "Tap the slider icon in the top bar while connected to float Quick Controls over the live Mac display.",
                "Adjust Mac volume, mute, play/pause, put your Mac to sleep (confirmed — wakes via home Wi-Fi or directly at your Mac), lock your Mac, keep awake, take a screenshot, or jump straight to Upload, Download, Apps, Terminal, Clipboard, System, Storage, and display toggles.",
                "Tap Edit in the overlay header (or go to Settings → Tools → Mac Controls) to add, remove, or drag-reorder any of the 24 available tiles.",
                "Tap anywhere outside the card to close it."
            ],
            tip: "Live toggles like Touch Mode, Mac Audio, Key Bar, Mute, and Keep Awake highlight directly in the grid when active.",
            systemImage: "slider.horizontal.3",
            tint: .indigo,
            keywords: ["quick controls", "control center", "overlay", "volume", "mute", "media", "play", "pause", "lock", "sleep mac", "sleep", "shortcuts", "customize", "reorder"]
        ),
        HelpTopic(
            id: "storage-breakdown",
            category: .tools,
            title: "Storage Breakdown & Safe Trash",
            summary: "Spot which folders and build caches are eating disk space on your Mac and move items safely to Trash.",
            location: "Session Settings → Tools → System → Storage (or add Storage to Quick Controls)",
            steps: [
                "Open System Monitor and tap the Storage row to scan your largest Home folders, Xcode DerivedData, and a read-only App Caches summary.",
                "Sizes marked with ~ are fast partial estimates so scans finish in seconds even on huge developer folders.",
                "Swipe left on any trashable item and confirm Move to Trash."
            ],
            tip: "Nothing is ever permanently deleted — items stay recoverable in your Mac's Trash until you empty it.",
            systemImage: "internaldrive",
            tint: .teal,
            keywords: ["storage", "disk", "space", "full", "low storage", "cleanup", "free space", "trash", "deriveddata", "caches", "folders", "large files"]
        ),
        HelpTopic(
            id: "keep-mac-awake",
            category: .tools,
            title: "Keep Mac Awake",
            summary: "Stop your Mac from falling asleep during downloads, builds, or long tasks.",
            location: "Session Settings → Tools → Keep Mac Awake",
            steps: [
                "Open Session Settings → Tools → Keep Mac Awake.",
                "Pick a timer: 30 minutes, 1 hour, 2 hours, or Until I Turn Off.",
                "Choose Off anytime (or wait for the timer to expire) to let your Mac sleep normally again."
            ],
            tip: "MacPeek Host stays in sync with your choice, can also toggle Keep Mac Awake directly from your Mac's menu bar, and automatically releases the hold if the app quits.",
            systemImage: "cup.and.saucer",
            tint: .brown,
            keywords: ["awake", "caffeinate", "sleep", "prevent sleep", "timer", "screen off", "stay on", "download"]
        ),

        // MARK: Security & Unlock
        HelpTopic(
            id: "face-id-unlock",
            category: .security,
            title: "Face ID Mac Unlock",
            summary: "Unlock a locked Mac screen from your iPhone using Face ID — no typing required.",
            location: "Session Settings → Security → Face ID Unlock",
            steps: [
                "While viewing your Mac, open Session Settings → Security → Face ID Unlock.",
                "Type your Mac login password and tap Save in the top-right corner, then verify with Face ID.",
                "Next time your Mac is locked, an Unlock with Face ID button appears right on the screen.",
                "To remove it anytime, open Face ID Unlock and tap Remove Saved Password."
            ],
            tip: "Your password stays strictly in this iPhone's Keychain (never synced to iCloud or sent to any server) and requires live Face ID to view, update, or remove.",
            systemImage: "faceid",
            tint: .green,
            keywords: ["face id", "faceid", "unlock", "password", "lock screen", "login", "keychain", "remove password"]
        ),
        HelpTopic(
            id: "app-lock-privacy",
            category: .security,
            title: "App Lock & Private Connection",
            summary: "Everything stays between your iPhone and Mac with end-to-end encryption.",
            location: "Built in automatically (locks whenever you leave MacPeek)",
            steps: [
                "Every connection between your iPhone and Mac is encrypted directly on your network — no cloud servers sit in the middle.",
                "MacPeek locks automatically when you leave the app and unlocks with Face ID or your passcode.",
                "Sensitive actions like Terminal and Face ID Unlock ask for live Face ID right before opening."
            ],
            tip: "Because pairing uses a device-specific key, you can revoke an old or untrusted phone anytime from MacPeek Host → Paired Devices → Revoke on your Mac.",
            systemImage: "lock.shield",
            tint: .teal,
            keywords: ["security", "privacy", "encrypted", "lock", "app lock", "passcode", "safe", "cloud", "revoke"]
        ),
        HelpTopic(
            id: "single-phone-lock",
            category: .security,
            title: "One Phone at a Time",
            summary: "Only one active phone can control your Mac at a time.",
            location: "Managed automatically by MacPeek Host",
            steps: [
                "If a second device tries to connect while you're already in a session, MacPeek Host blocks it.",
                "Disconnect from your current phone first before connecting from another paired device.",
                "If you ever re-pair the same iPhone, MacPeek recognizes it automatically so duplicates don't pile up."
            ],
            tip: "This keeps someone else on the same Wi-Fi from interrupting your session.",
            systemImage: "iphone.and.arrow.right.inward",
            tint: .indigo,
            keywords: ["single phone", "second phone", "already connected", "busy", "blocked", "duplicate", "device"]
        ),

        // MARK: Troubleshooting
        HelpTopic(
            id: "loading-black-screen",
            category: .troubleshooting,
            title: "Display Shows Loading or Blank Screen",
            summary: "What to check if the Mac screen pauses on 'Loading display…' or looks black.",
            location: "Quick checks on Mac & iPhone",
            steps: [
                "Give it a second after connecting or rotating — MacPeek waits for the first crisp frame before fading out 'Loading display…'.",
                "Make sure your Mac's lid is open and Screen Recording is enabled for MacPeek Host.",
                "If your Mac just woke from sleep, wait a moment for the display to light up, or reconnect from the home list."
            ],
            tip: "If the top bar is hidden and you want to check settings or reconnect, tap the small ⌄ chevron at the top-right corner.",
            systemImage: "rectangle.on.rectangle.slash",
            tint: .orange,
            keywords: ["black", "blank", "loading", "stuck", "dark", "cut off", "no video", "not showing", "screen"]
        ),
        HelpTopic(
            id: "terminal-disabled",
            category: .troubleshooting,
            title: "Terminal Shows 'Disabled'",
            summary: "Re-enable Remote Terminal directly from your Mac if it's turned off.",
            location: "Mac menu bar → MacPeek Host → Allow Remote Terminal",
            steps: [
                "Click the MacPeek icon in your Mac's menu bar.",
                "Turn on Allow Remote Terminal.",
                "Return to MacPeek on your iPhone and tap Try Again."
            ],
            tip: "When a Terminal session IS allowed and running, MacPeek Host displays an orange 'Terminal session active' dot under Allow Remote Terminal so you always know when a shell is open.",
            systemImage: "terminal.fill",
            tint: .orange,
            keywords: ["terminal disabled", "disabled", "allow remote terminal", "cannot open terminal", "blocked", "shell"]
        ),
        HelpTopic(
            id: "mac-asleep-wol",
            category: .troubleshooting,
            title: "Mac Is Asleep or Offline",
            summary: "Wake a sleeping Mac over Wi-Fi and reconnect cleanly.",
            location: "Home screen → Tap your saved Mac card",
            steps: [
                "Make sure Wake for Network Access is enabled in your Mac's Energy / Battery settings.",
                "When your Mac shows offline on the home screen, tap Wake on the saved card.",
                "Wait a few seconds for the Mac to wake up and appear online, then tap to connect."
            ],
            tip: "MacPeek Host also wakes a sleeping display automatically if your Mac is already awake with the lid open.",
            systemImage: "power.circle",
            tint: .cyan,
            keywords: ["offline", "sleep", "asleep", "wake", "wake on lan", "wol", "unreachable", "won't connect"]
        ),
        HelpTopic(
            id: "cant-find-mac",
            category: .troubleshooting,
            title: "Can't Find My Mac on Wi-Fi",
            summary: "Fast checks when your Mac doesn't show up on the MacPeek home screen.",
            location: "Home screen → Rescan button (top left)",
            steps: [
                "Check that both your iPhone and Mac are on the same Wi-Fi network (not a guest network).",
                "Make sure MacPeek Host is open in your Mac's menu bar.",
                "Tap the circular refresh button at the top left of MacPeek to rescan Wi-Fi.",
                "On iPhone, check Settings → MacPeek → Local Network is turned on."
            ],
            tip: "If your Wi-Fi blocks local discovery, tap + and connect directly using your Mac's IP address or Tailscale IP.",
            systemImage: "wifi.exclamationmark",
            tint: .red,
            keywords: ["wifi", "wi-fi", "not found", "missing", "discover", "bonjour", "local network", "scan", "rescan", "refresh"]
        )
    ]
}

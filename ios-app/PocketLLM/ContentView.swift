import SwiftUI

struct ContentView: View {
    @EnvironmentObject var speech: PhononTTSEngine
    @Binding var selectedTab: Int

    init(selectedTab: Binding<Int> = .constant(0)) {
        _selectedTab = selectedTab
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            ChatView()
                .tag(0)
                .tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
            ModelsView()
                .tag(1)
                .tabItem { Label("Models", systemImage: "square.stack.3d.down.right") }
            KimiAgentView(onOpenChat: { selectedTab = 0 })
                .tag(2)
                .tabItem { Label("Agent", systemImage: "gauge.with.dots.needle.67percent") }
            SettingsView()
                .tag(3)
                .tabItem { Label("Settings", systemImage: "gearshape") }
            ImageGenView()
                .tag(4)
                .tabItem { Label("Images", systemImage: "photo") }
            AudioStudioView()
                .tag(7)
                .tabItem { Label("Audio", systemImage: "waveform") }
            GalleryView()
                .tag(5)
                .tabItem { Label("Gallery", systemImage: "photo.on.rectangle.angled") }
            LogView()
                .tag(6)
                .tabItem { Label("Logs", systemImage: "doc.text.magnifyingglass") }
        }
        // Load the speech model once, at launch: the first load compiles the
        // Core ML bundle (~10 s) and every later load is ~0.6 s, so doing it here
        // means the first reply that speaks is not the one that pays for it. It
        // also logs why speech is unavailable when it is, instead of leaving the
        // Settings row on "system voice" with no explanation.
        .task { await speech.prepare() }
    }
}

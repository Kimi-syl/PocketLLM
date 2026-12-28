import SwiftUI

@main
struct PocketLLMApp: App {
    /// One library instance for the whole app, so a download started in the
    /// Models tab is immediately visible to the Chat tab's model menu.
    @StateObject private var store = ModelStore.shared
    @StateObject private var settings = AppSettings.shared
    /// Also a singleton: the image tab writes into it from `SdEngine`, which has
    /// no environment of its own.
    @StateObject private var gallery = GalleryStore.shared
    /// One TTS engine for the whole app: the Phonon model takes ~0.6 s to load
    /// and ~10 s to compile the first time, so it must not be re-created per view.
    /// It falls back to the system voice when the Phonon package is absent.
    @StateObject private var speech = PhononTTSEngine.shared
    @StateObject private var localServer = LocalOpenAIServer.shared
    @State private var selectedTab = 0

    init() {
        AgentBackgroundCoordinator.shared.registerBackgroundTasks()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(selectedTab: $selectedTab)
                .environmentObject(store)
                .environmentObject(settings)
                .environmentObject(gallery)
                .environmentObject(speech)
                .environmentObject(localServer)
                .onOpenURL { url in
                    // Deep links from Live Activities:
                    //   pocketllm://agent?session=<id>
                    //   pocketllm://models
                    //   pocketllm://chat
                    //   pocketllm://audio
                    guard url.scheme == "pocketllm", let host = url.host else { return }
                    switch host {
                    case "agent":
                        selectedTab = 2
                        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                           let sid = comps.queryItems?.first(where: { $0.name == "session" })?.value,
                           !sid.isEmpty, sid != "pending" {
                            KimiAgentEngine.shared.openDeepLink(sessionId: sid)
                        }
                    case "models":
                        selectedTab = 1
                    case "chat":
                        selectedTab = 0
                    case "audio":
                        selectedTab = 7
                    default:
                        break
                    }
                }
        }
    }
}

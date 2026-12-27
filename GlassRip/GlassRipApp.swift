import AVFoundation
import SwiftUI

@main
struct GlassRipApp: App {
    init() {
        // .playback keeps audio playing with the silent switch on and in the background.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        LosslessPolicy.start()
        OpusSupport.warmUp()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

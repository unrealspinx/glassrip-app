import SwiftUI

/// The page of an album or playlist: its cover from edge to edge at the top, the cover's colours flowing on behind
/// everything below it, and text in black or white to suit them.
struct CoverPage<Content: View>: View {
    let model: AppModel
    let still: MeltingStill?
    var motion: URL?
    /// The search field's prompt, its text, and whether it is shown.
    let prompt: String
    @Binding var search: String
    @Binding var searching: Bool
    @ViewBuilder let content: () -> Content
    @State private var pageID = UUID()
    @State private var isShown = false
    #if DEBUG
    @State private var position = ScrollPosition(edge: .top)
    #endif

    /// Black text on a white cover.
    private var scheme: ColorScheme { still?.isLight == true ? .light : .dark }

    var body: some View {
        ZStack(alignment: .top) {
            MeltingEnd(still: still).ignoresSafeArea()  // the cover's colours go on to the end of the page
            ScrollView {
                VStack(spacing: 14) { content() }
                    .padding(.bottom, 30)
                    .foregroundStyle(.ink)
                    .background(alignment: .top) { MeltingArt(still: still, video: motion, fall: 0.95, drop: MeltingArt.statusBar) }
            }
            #if DEBUG
            .scrollPosition($position)
            .task {  // as a finger would: to the end, once everything is laid out
                guard UserDefaults.standard.bool(forKey: "previewScrollEnd") else { return }
                try? await Task.sleep(for: .seconds(2.5))
                withAnimation { position.scrollTo(edge: .bottom) }
            }
            // As a page pulled down looks: what lies above the cover.
            .contentMargins(.top, UserDefaults.standard.bool(forKey: "previewPulled") ? 220 : 0, for: .scrollContent)
            #endif
            .ignoresSafeArea(edges: .top)  // the cover starts at the very top, behind the status bar
            .scrollEdgeEffectHidden(true, for: .top)  // and nothing blurs it while scrolling
        }
        .safeAreaInset(edge: .top) { if searching { PageSearchField(prompt: prompt, text: $search, isShown: $searching) } }
        .environment(\.colorScheme, scheme)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(scheme, for: .navigationBar)
        .onAppear {
            isShown = true
            markLight()
        }
        .onDisappear {
            isShown = false
            markLight()
        }
        .onChange(of: scheme) { markLight() }
        .safeAreaInset(edge: .bottom) { PageToast(model: model) }
    }

    private func markLight() {
        if isShown && scheme == .light { model.lightPages.insert(pageID) } else { model.lightPages.remove(pageID) }
    }
}

/// Shown after the toolbar's search button is tapped; Cancel hides it and clears the text.
private struct PageSearchField: View {
    let prompt: String
    @Binding var text: String
    @Binding var isShown: Bool
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(prompt, text: $text)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                if !text.isEmpty {
                    Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear")
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .glassEffect(.regular, in: .capsule)
            Button("Cancel") {
                text = ""
                focused = false
                withAnimation(.smooth) { isShown = false }
            }
            .foregroundStyle(.ink)
            .frame(minHeight: 44)
        }
        .padding(.horizontal)
        .padding(.bottom, 6)
        .onAppear { focused = true }
    }
}

/// "105 songs, 5 hours 12 minutes".
func songsAndLength(_ count: Int, _ seconds: Double) -> String {
    var parts = [plural(count, "song")]
    let minutes = Int((seconds / 60).rounded())
    if minutes >= 60 {
        parts.append(plural(minutes / 60, "hour") + (minutes % 60 > 0 ? " " + plural(minutes % 60, "minute") : ""))
    } else if minutes > 0 {
        parts.append(plural(minutes, "minute"))
    }
    return parts.joined(separator: ", ")
}

func plural(_ count: Int, _ word: String) -> String {
    "\(count) \(word)\(count == 1 ? "" : "s")"
}

// Compiled together with GlassRip/TrackID.swift by the build workflow:
//   xcrun swiftc GlassRip/TrackID.swift Tests/TrackIDTests/main.swift -o trackid-tests && ./trackid-tests Tests/TrackIDTests/cases.json
// cases.json is shared with server/tests/test_streaming.py, so the app and the server agree on keys.
import Foundation

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

let path = CommandLine.arguments.dropFirst().first ?? "Tests/TrackIDTests/cases.json"
let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[Any]] ?? []
check(cases.count > 10, "cases loaded from \(path)")
for item in cases {
    let link = item[0] as? String ?? ""
    let expected = item[1] as? String
    let key = TrackID.key(for: link)
    check(key == expected, "\(link) -> \(key ?? "nil"), expected \(expected ?? "nil")")
    if let key { check(TrackID.isValid(key), "\(key) is valid") }
}

for bad in ["../etc", "yt-abc/../../x", "yt-", "sp-short", "url-ABCDEF0123456789abcdef01", "js-", "js-../../x", "js-abc/defg", "yt-dQw4w9WgXcQ/x", ""] {
    check(!TrackID.isValid(bad), "\(bad) is refused")
}
check(TrackID.isValid("url-0123456789abcdef01234567"), "hash keys are valid")

check(TrackID.isValid("js-3IoDK8qI") && TrackID.isValid("js-_aB-12cd"), "JioSaavn keys are valid")
check(TrackID.jioSaavnToken("https://www.jiosaavn.com/song/glass-harbor/OgwhbhtDRwM?x=1") == "OgwhbhtDRwM", "JioSaavn link token")
check(TrackID.jioSaavnToken("https://evil.example/song/a/OgwhbhtDRwM") == nil, "token only from JioSaavn")
check(TrackID.looksLikeLink("jiosaavn.com/song/a/b"), "JioSaavn link without scheme")

let list = "PLabcDEF_123-xyz"
check(TrackID.playlistID(in: "https://music.youtube.com/playlist?list=\(list)&si=abc") == list, "playlist link")
check(TrackID.playlistID(in: "https://music.youtube.com/browse/VL\(list)") == list, "playlist's browse link")
check(TrackID.playlistID(in: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=\(list)") == list, "a song in a playlist")
check(TrackID.key(for: "https://music.youtube.com/playlist?list=\(list)") == nil, "a playlist isn't a song")
check(TrackID.playlistID(in: "https://music.youtube.com/watch?v=dQw4w9WgXcQ") == nil, "a song alone")
check(TrackID.playlistID(in: "https://evil.example/playlist?list=\(list)") == nil, "playlists only from YouTube")
check(TrackID.playlistID(in: "https://music.youtube.com/playlist?list=../../x") == nil, "a bad playlist ID")

check(TrackID.looksLikeLink("https://youtu.be/dQw4w9WgXcQ"), "https link")
check(TrackID.looksLikeLink("music.youtube.com/watch?v=dQw4w9WgXcQ"), "link without scheme")
check(!TrackID.looksLikeLink("daft punk one more time"), "search text")
check(TrackID.normalizedLink(" youtu.be/x ") == "https://youtu.be/x", "adds https")

if failures > 0 {
    print("\(failures) TrackID test(s) failed")
    exit(1)
}
print("TrackID tests passed")

import Foundation

var failed = 0
func check(_ passed: Bool, _ name: String) {
    if !passed { failed += 1; print("FAIL: \(name)") }
}

let list = SongList.songs(in: "\u{FEFF}Paper Cranes - Ink\r\nPaper Cranes - Ink - Live\n\n  The Sample Band – Rétro Night .\nno dash here\nPaper Cranes - Ink\n - \nA-ha - Take-off\n")
check(list.map(\.title) == ["Ink", "Ink - Live", "Rétro Night .", "Take-off"], "titles: \(list.map(\.title))")
check(list.map { $0.artists[0] } == ["Paper Cranes", "Paper Cranes", "The Sample Band", "A-ha"], "artists")
check(SongList.song(in: "Paper Cranes - ?????")?.title == "?????", "a title of signs")
check(SongList.song(in: "紙の鳥 - 夜の紙")?.artists == ["紙の鳥"], "another script")
check(SongList.text(from: Data("Café - Noir".utf8)) == "Café - Noir", "UTF-8")
check(SongList.text(from: Data([0x43, 0x61, 0x66, 0xE9])) == "Café", "an older encoding")
check(SongList.text(from: "A - B".data(using: .utf16)!) == "A - B", "UTF-16")
check(SongList.name(ofFile: "My Spotify Library.txt") == "My Spotify Library", "file name")
check(SongList.name(ofFile: "road_trip (2).txt") == "road trip", "file downloaded twice")
check(SongList.name(ofFile: ".txt") == "Imported Playlist" || SongList.name(ofFile: ".txt") == ".txt", "no name")
print(failed == 0 ? "Song list checks passed" : "\(failed) song list check(s) failed")
exit(failed == 0 ? 0 : 1)
